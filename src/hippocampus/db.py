"""Postgres: schema, ingest, search.

The searchable store is one table, chunks. Each row is one passage
("part") of one item: an exchange (the person's message plus Claude's
reply), a doc section, a memory file or a project plan. An item is
identified by (source, ref); a long item has several parts. Plans also
have their own tables, for saving and showing them whole.
"""
import logging
from dataclasses import dataclass
from datetime import datetime

from pgvector.psycopg import register_vector_async
from psycopg.rows import dict_row
from psycopg_pool import AsyncConnectionPool

_log = logging.getLogger("hippocampus.db")

DIMS = 768

SCHEMA = f"""
CREATE EXTENSION IF NOT EXISTS vector;
CREATE TABLE IF NOT EXISTS chunks (
  id          bigserial PRIMARY KEY,
  source      text NOT NULL,          -- conversation | doc | memory
  ref         text NOT NULL,          -- exchange uuid, or repo:path#heading
  part        int  NOT NULL DEFAULT 0,
  hash        text NOT NULL,          -- sha256 of the stored text
  version     text,                   -- commit for docs
  session_id  text,
  started_in  text,                   -- conversation's folder, or the repo
  at          timestamptz,
  title       text,
  text        text NOT NULL,
  tsv         tsvector GENERATED ALWAYS AS
                (to_tsvector('english', coalesce(title, '') || ' ' || text)) STORED,
  embedding   vector({DIMS}),
  model       text,
  UNIQUE (source, ref, part)
);
CREATE INDEX IF NOT EXISTS chunks_embedding ON chunks USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS chunks_tsv ON chunks USING gin (tsv);
CREATE INDEX IF NOT EXISTS chunks_session ON chunks (session_id, at);
CREATE INDEX IF NOT EXISTS chunks_missing ON chunks (id) WHERE embedding IS NULL;
-- When the collector last finished a run with no failures.
-- Repos to index, by their path on the computer.
CREATE TABLE IF NOT EXISTS repos (
  path      text PRIMARY KEY,
  added_at  timestamptz NOT NULL DEFAULT now()
);
-- The name its doc sections are stored under (owner/repo), kept so a repo
-- whose folder is no longer read still knows which sections are its own.
ALTER TABLE repos ADD COLUMN IF NOT EXISTS name text;
CREATE TABLE IF NOT EXISTS senders (
  name     text PRIMARY KEY,
  last_ok  timestamptz NOT NULL
);
-- Project plans (docs/plans.md). One active plan per name; finished ones
-- are kept, and also stored in chunks (source 'plan') so search finds them.
CREATE TABLE IF NOT EXISTS plans (
  id          bigserial PRIMARY KEY,
  name        text NOT NULL,
  title       text NOT NULL,
  body        text NOT NULL,
  status      text NOT NULL DEFAULT 'active',   -- active | done
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  closed_at   timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS plans_active ON plans (name) WHERE status = 'active';
-- Folders whose sessions are probably about the plan: hints, not its boundary.
CREATE TABLE IF NOT EXISTS plan_folders (
  plan_id  bigint NOT NULL REFERENCES plans ON DELETE CASCADE,
  path     text NOT NULL,
  PRIMARY KEY (plan_id, path)
);
-- Which plan a session is working on; shown to it again after a summary.
CREATE TABLE IF NOT EXISTS plan_sessions (
  session_id  text PRIMARY KEY,
  plan_id     bigint NOT NULL REFERENCES plans ON DELETE CASCADE,
  since       timestamptz NOT NULL DEFAULT now()
);
-- Every earlier body, so a bad rewrite can be undone.
CREATE TABLE IF NOT EXISTS plan_versions (
  plan_id   bigint NOT NULL REFERENCES plans ON DELETE CASCADE,
  saved_at  timestamptz NOT NULL DEFAULT now(),
  body      text NOT NULL
);
CREATE INDEX IF NOT EXISTS plan_versions_plan ON plan_versions (plan_id, saved_at);
-- Conversations the person asked to forget (./forget). Their exchanges
-- and archived transcript are deleted, and ingest and archive skip them
-- from then on, since the transcript may still be in ~/.claude/projects.
CREATE TABLE IF NOT EXISTS forgotten (
  session_id    text PRIMARY KEY,
  forgotten_at  timestamptz NOT NULL DEFAULT now()
);
"""

PLAN_COLS = "id, name, title, body, status, created_at, updated_at, closed_at"


@dataclass
class Item:
    source: str
    ref: str
    text: str
    title: str | None = None
    version: str | None = None
    session_id: str | None = None
    started_in: str | None = None
    at: datetime | None = None


class DB:
    def __init__(self, conninfo: str):
        self.pool = AsyncConnectionPool(
            conninfo, open=False, min_size=1, max_size=5,
            kwargs={"autocommit": True}, configure=self._configure,
        )

    @staticmethod
    async def _configure(conn):
        await register_vector_async(conn)

    async def open(self) -> None:
        # The extension has to exist before connections register the vector
        # type, so the schema goes through a plain connection first.
        import psycopg
        async with await psycopg.AsyncConnection.connect(self.pool.conninfo, autocommit=True) as c:
            await c.execute(SCHEMA)
        await self.pool.open(wait=True)

    async def replace_item(self, item: Item, parts: list[str], hashes: list[str]) -> bool | None:
        """Stores an item's parts, unless the same text is already there.

        Returns True when rows were written (and need embeddings), False
        when the text was unchanged, and None when the item belongs to a
        forgotten conversation. Replacing the whole item, rather than
        upserting parts, means an item that got shorter doesn't keep stale
        tail parts.
        """
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "SELECT hash FROM chunks WHERE source = %s AND ref = %s ORDER BY part",
                (item.source, item.ref),
            )
            if [r[0] for r in await cur.fetchall()] == hashes:
                return False
            async with conn.transaction():
                if item.session_id:
                    # The same lock as forget(), so an exchange can't be
                    # written just after its conversation is forgotten.
                    await conn.execute("SELECT pg_advisory_xact_lock(hashtext(%s))", (item.session_id,))
                    cur = await conn.execute("SELECT 1 FROM forgotten WHERE session_id = %s",
                                             (item.session_id,))
                    if await cur.fetchone():
                        return None
                await conn.execute(
                    "DELETE FROM chunks WHERE source = %s AND ref = %s", (item.source, item.ref)
                )
                for i, (text, h) in enumerate(zip(parts, hashes)):
                    await conn.execute(
                        """INSERT INTO chunks (source, ref, part, hash, version, session_id,
                                               started_in, at, title, text)
                           VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                        (item.source, item.ref, i, h, item.version, item.session_id,
                         item.started_in, item.at, item.title, text),
                    )
            return True

    async def delete_refs(self, source: str, refs: list[str]) -> int:
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "DELETE FROM chunks WHERE source = %s AND ref = ANY(%s)", (source, refs)
            )
            return cur.rowcount

    async def prune(self, source: str, prefix: str, keep: list[str]) -> int:
        """Deletes every item of source whose ref starts with prefix and isn't in keep."""
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                """DELETE FROM chunks WHERE source = %s AND starts_with(ref, %s)
                   AND NOT (ref = ANY(%s))""",
                (source, prefix, keep),
            )
            return cur.rowcount

    async def missing_embeddings(self, limit: int) -> list[dict]:
        """Parts waiting for an embedding: conversations, then memory and plans, then
        repo docs, newest first within each."""
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                """SELECT id, title, text FROM chunks WHERE embedding IS NULL
                   ORDER BY CASE source WHEN 'conversation' THEN 0 WHEN 'memory' THEN 1
                                        WHEN 'plan' THEN 1 ELSE 2 END,
                            at DESC NULLS LAST, id
                   LIMIT %s""",
                (limit,),
            )
            return await cur.fetchall()

    async def set_embeddings(self, rows: list[tuple[int, list[float]]], model: str) -> None:
        async with self.pool.connection() as conn:
            async with conn.transaction():
                for id_, vec in rows:
                    await conn.execute(
                        "UPDATE chunks SET embedding = %s::vector, model = %s WHERE id = %s",
                        (vec, model, id_),
                    )

    async def search(self, qvec: list[float] | None, qtext: str, filters: dict, limit: int) -> list[dict]:
        """Vector search and full-text search, merged by reciprocal rank fusion.

        Each list contributes 1 / (60 + rank) for every passage it found, so
        a passage that only one method finds still comes back. qvec is None
        when Ollama is down; then it's full-text only.
        """
        where, params = ["TRUE"], {}
        if filters.get("source"):
            where.append("source = %(source)s"); params["source"] = filters["source"]
        if filters.get("started_in"):
            where.append("started_in ILIKE %(started_in)s"); params["started_in"] = f"%{filters['started_in']}%"
        if filters.get("since"):
            where.append("at >= %(since)s"); params["since"] = filters["since"]
        if filters.get("until"):
            where.append("at < %(until)s"); params["until"] = filters["until"]
        w = " AND ".join(where)
        params.update({"qtext": qtext, "pool": max(limit * 5, 50), "limit": limit})

        vec_cte = "SELECT NULL::bigint AS id, NULL::bigint AS r WHERE FALSE"
        if qvec is not None:
            params["qvec"] = qvec
            vec_cte = f"""
              SELECT id, row_number() OVER (ORDER BY embedding <=> %(qvec)s::vector) AS r
              FROM chunks WHERE embedding IS NOT NULL AND {w}
              ORDER BY embedding <=> %(qvec)s::vector LIMIT %(pool)s"""
        sql = f"""
          WITH v AS ({vec_cte}),
          -- Word search: a passage scores the sum of the weights of the
          -- query words it contains, each word weighted by how rare it is
          -- (inverse document frequency). Requiring every word misses
          -- passages that use different words; ts_rank alone ranks a
          -- common word ("lot") as high as a rare one ("Ulrich").
          terms AS (
            SELECT quote_literal(l)::tsquery AS tq
            FROM unnest(tsvector_to_array(to_tsvector('english', %(qtext)s))) l),
          n AS (SELECT count(*)::float AS n FROM chunks),
          weights AS (
            SELECT tq, greatest(0.1, ln((n.n + 1) /
                     ((SELECT count(*) FROM chunks c WHERE c.tsv @@ terms.tq) + 0.5))) AS idf
            FROM terms, n),
          t AS (
            SELECT id, row_number() OVER (ORDER BY sum(weights.idf) DESC) AS r
            FROM chunks JOIN weights ON chunks.tsv @@ weights.tq
            WHERE {w}
            GROUP BY id
            ORDER BY sum(weights.idf) DESC LIMIT %(pool)s),
          fused AS (
            SELECT id, sum(1.0 / (60 + r)) AS score
            FROM (SELECT * FROM v UNION ALL SELECT * FROM t) both_lists
            GROUP BY id)
          -- One result per item: its best-scoring part.
          SELECT * FROM (
            SELECT DISTINCT ON (c.source, c.ref)
                   c.source, c.ref, c.part, c.title, c.session_id, c.started_in, c.at,
                   c.version, c.text, f.score
            FROM fused f JOIN chunks c USING (id)
            ORDER BY c.source, c.ref, f.score DESC) best
          ORDER BY score DESC LIMIT %(limit)s"""
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            # Look further through the HNSW graph than the default 40, so
            # filters don't leave the vector list short.
            await conn.execute("SET hnsw.ef_search = 200")
            await cur.execute(sql, params)
            return await cur.fetchall()

    async def exchanges(self, session_id: str, around: str | None, before: int, after: int) -> list[dict]:
        """A session's exchanges in order, optionally centred on one ref."""
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                """SELECT ref, min(at) AS at, min(started_in) AS started_in,
                          string_agg(text, E'\\n' ORDER BY part) AS text
                   FROM chunks WHERE source = 'conversation' AND session_id = %s
                   GROUP BY ref ORDER BY min(at), ref""",
                (session_id,),
            )
            rows = await cur.fetchall()
        idx = next((i for i, r in enumerate(rows) if r["ref"] == around), None) if around else None
        if idx is None:
            return rows[: before + after + 1]
        return rows[max(0, idx - before): idx + after + 1]

    async def heartbeat(self, sender: str) -> None:
        async with self.pool.connection() as conn:
            await conn.execute(
                """INSERT INTO senders (name, last_ok) VALUES (%s, now())
                   ON CONFLICT (name) DO UPDATE SET last_ok = excluded.last_ok""",
                (sender,),
            )

    async def senders(self) -> dict:
        async with self.pool.connection() as conn:
            cur = await conn.execute("SELECT name, last_ok FROM senders")
            return {name: at for name, at in await cur.fetchall()}

    async def repos(self) -> list[str]:
        async with self.pool.connection() as conn:
            cur = await conn.execute("SELECT path FROM repos ORDER BY path")
            return [r[0] for r in await cur.fetchall()]

    async def add_repo(self, path: str, name: str | None) -> bool:
        async with self.pool.connection() as conn:
            cur = await conn.execute("INSERT INTO repos (path, name) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                                     (path, name))
            return cur.rowcount == 1

    async def repo_names(self) -> dict[str, str | None]:
        """path -> the name stored for it (None for repos added before names were kept)."""
        async with self.pool.connection() as conn:
            cur = await conn.execute("SELECT path, name FROM repos ORDER BY path")
            return {p: n for p, n in await cur.fetchall()}

    async def set_repo_name(self, path: str, name: str) -> None:
        async with self.pool.connection() as conn:
            await conn.execute("UPDATE repos SET name = %s WHERE path = %s", (name, path))

    async def remove_repo(self, path: str) -> bool:
        async with self.pool.connection() as conn:
            cur = await conn.execute("DELETE FROM repos WHERE path = %s", (path,))
            return cur.rowcount == 1

    async def doc_counts(self) -> dict:
        """Doc sections per repo name (the part of the ref before ':')."""
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "SELECT split_part(ref, ':', 1), count(DISTINCT ref) FROM chunks WHERE source = 'doc' GROUP BY 1")
            return {name: n for name, n in await cur.fetchall()}

    async def drop_docs_except(self, keep_names: list[str]) -> int:
        """Deletes the doc sections of every repo not named in keep_names."""
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "DELETE FROM chunks WHERE source = 'doc' AND NOT (split_part(ref, ':', 1) = ANY(%s))",
                (keep_names,))
            return cur.rowcount

    async def relabel_model(self, old: str, new: str) -> None:
        async with self.pool.connection() as conn:
            await conn.execute("UPDATE chunks SET model = %s WHERE model = %s AND embedding IS NOT NULL", (new, old))

    async def clear_other_builds(self, build: str) -> int:
        """Drops embeddings made with any build but this one, so they're made again."""
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "UPDATE chunks SET embedding = NULL, model = NULL WHERE embedding IS NOT NULL AND model IS DISTINCT FROM %s",
                (build,))
            return cur.rowcount

    async def stored_models(self) -> dict:
        """Embedded parts per model build ("name@digest")."""
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "SELECT model, count(*) FROM chunks WHERE embedding IS NOT NULL GROUP BY model")
            return {m: n for m, n in await cur.fetchall()}

    async def memory_folders(self) -> dict:
        """Memory files stored per memory folder (started_in is the folder's name)."""
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "SELECT started_in, count(DISTINCT ref) FROM chunks WHERE source = 'memory' GROUP BY started_in")
            return {name: n for name, n in await cur.fetchall()}

    async def stats(self) -> dict:
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                """SELECT source, count(DISTINCT ref) AS items, count(*) AS parts,
                          count(*) FILTER (WHERE embedding IS NULL) AS unembedded,
                          max(at) AS newest
                   FROM chunks GROUP BY source ORDER BY source"""
            )
            return {r["source"]: {k: v for k, v in r.items() if k != "source"} for r in await cur.fetchall()}

    # ------------------------------------------------------------ plans

    async def _with_folders(self, conn, rows: list[dict]) -> list[dict]:
        if not rows:
            return rows
        cur = await conn.execute(
            "SELECT plan_id, path FROM plan_folders WHERE plan_id = ANY(%s) ORDER BY path",
            ([r["id"] for r in rows],))
        folders: dict[int, list[str]] = {}
        for pid, path in await cur.fetchall():
            folders.setdefault(pid, []).append(path)
        for r in rows:
            r["folders"] = folders.get(r["id"], [])
        return rows

    async def plan(self, name: str) -> dict | None:
        """The active plan with this name, or else its most recently finished one."""
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                f"""SELECT {PLAN_COLS} FROM plans WHERE name = %s
                    ORDER BY status = 'active' DESC, closed_at DESC NULLS LAST LIMIT 1""", (name,))
            row = await cur.fetchone()
            return (await self._with_folders(conn, [row]))[0] if row else None

    async def plan_by_id(self, plan_id: int) -> dict | None:
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(f"SELECT {PLAN_COLS} FROM plans WHERE id = %s", (plan_id,))
            row = await cur.fetchone()
            return (await self._with_folders(conn, [row]))[0] if row else None

    async def plans(self, finished: int = 10) -> list[dict]:
        """Active plans, newest first, then the most recently finished ones."""
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                f"""(SELECT {PLAN_COLS} FROM plans WHERE status = 'active' ORDER BY updated_at DESC)
                    UNION ALL
                    (SELECT {PLAN_COLS} FROM plans WHERE status = 'done' ORDER BY closed_at DESC LIMIT %s)""",
                (finished,))
            return await self._with_folders(conn, await cur.fetchall())

    async def edit_plan(self, name: str, change, session_id: str | None):
        """Changes the active plan called name with change(body), which
        returns (new body, None) or (None, why not), under the plan's row
        lock, so edits from several sessions queue instead of overwriting
        each other. Returns (plan, None) when saved, (None, None) when the
        body didn't change, or (None, why not)."""
        async with self.pool.connection() as conn:
            async with conn.transaction():
                cur = conn.cursor(row_factory=dict_row)
                await cur.execute(
                    f"SELECT {PLAN_COLS} FROM plans WHERE name = %s AND status = 'active' FOR UPDATE", (name,))
                old = await cur.fetchone()
                if old is None:
                    return None, f"there's no active plan called {name}; plan_list shows the plans"
                body, err = change(old["body"])
                if err:
                    return None, err
                if body == old["body"]:
                    return None, None
                await conn.execute("INSERT INTO plan_versions (plan_id, body) VALUES (%s, %s)",
                                   (old["id"], old["body"]))
                await cur.execute(
                    f"UPDATE plans SET body = %s, updated_at = now() WHERE id = %s RETURNING {PLAN_COLS}",
                    (body, old["id"]))
                row = await cur.fetchone()
                if session_id:
                    await self._attach(conn, session_id, row["id"])
                return (await self._with_folders(conn, [row]))[0], None

    async def save_plan(self, name: str, title: str | None, body: str,
                        folders: list[str] | None, session_id: str | None) -> tuple[dict, bool]:
        """Creates the active plan called name, or replaces its body (keeping
        the old one in plan_versions). Returns the plan and whether it's new."""
        async with self.pool.connection() as conn:
            async with conn.transaction():
                cur = conn.cursor(row_factory=dict_row)
                await cur.execute(
                    f"SELECT {PLAN_COLS} FROM plans WHERE name = %s AND status = 'active' FOR UPDATE", (name,))
                old = await cur.fetchone()
                if old:
                    if old["body"] != body:
                        await conn.execute("INSERT INTO plan_versions (plan_id, body) VALUES (%s, %s)",
                                           (old["id"], old["body"]))
                    await cur.execute(
                        f"""UPDATE plans SET title = %s, body = %s, updated_at = now()
                            WHERE id = %s RETURNING {PLAN_COLS}""",
                        (title or old["title"], body, old["id"]))
                else:
                    await cur.execute(
                        f"INSERT INTO plans (name, title, body) VALUES (%s, %s, %s) RETURNING {PLAN_COLS}",
                        (name, title, body))
                row = await cur.fetchone()
                if folders is not None:
                    await conn.execute("DELETE FROM plan_folders WHERE plan_id = %s", (row["id"],))
                    for f in folders:
                        await conn.execute(
                            "INSERT INTO plan_folders (plan_id, path) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                            (row["id"], f))
                if session_id:
                    await self._attach(conn, session_id, row["id"])
                return (await self._with_folders(conn, [row]))[0], old is None

    @staticmethod
    async def _attach(conn, session_id: str, plan_id: int) -> None:
        await conn.execute(
            """INSERT INTO plan_sessions (session_id, plan_id) VALUES (%s, %s)
               ON CONFLICT (session_id) DO UPDATE SET plan_id = excluded.plan_id, since = now()""",
            (session_id, plan_id))

    async def attach_plan(self, session_id: str, plan_id: int) -> None:
        async with self.pool.connection() as conn:
            await self._attach(conn, session_id, plan_id)

    async def session_plan(self, session_id: str) -> dict | None:
        """The active plan this session is attached to, if any."""
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                f"""SELECT {', '.join('p.' + c.strip() for c in PLAN_COLS.split(','))}
                    FROM plan_sessions s JOIN plans p ON p.id = s.plan_id
                    WHERE s.session_id = %s AND p.status = 'active'""", (session_id,))
            row = await cur.fetchone()
            return (await self._with_folders(conn, [row]))[0] if row else None

    async def close_plan(self, plan_id: int, body: str) -> dict:
        async with self.pool.connection() as conn:
            async with conn.transaction():
                await conn.execute(
                    "INSERT INTO plan_versions (plan_id, body) SELECT id, body FROM plans WHERE id = %s",
                    (plan_id,))
                cur = conn.cursor(row_factory=dict_row)
                await cur.execute(
                    f"""UPDATE plans SET body = %s, status = 'done', updated_at = now(), closed_at = now()
                        WHERE id = %s RETURNING {PLAN_COLS}""", (body, plan_id))
                row = await cur.fetchone()
                await conn.execute("DELETE FROM plan_sessions WHERE plan_id = %s", (plan_id,))
                return (await self._with_folders(conn, [row]))[0]

    async def delete_plans(self, name: str) -> int:
        """Deletes every plan with this name, its history and its search entries."""
        async with self.pool.connection() as conn:
            async with conn.transaction():
                cur = await conn.execute("DELETE FROM plans WHERE name = %s", (name,))
                await conn.execute("DELETE FROM chunks WHERE source = 'plan' AND starts_with(ref, %s)",
                                   (name + "#",))
                return cur.rowcount

    # ------------------------------------------------------------ forgetting

    async def forget(self, session_id: str) -> int:
        """Records the conversation as forgotten and deletes its exchanges.
        Returns the number of exchanges deleted."""
        async with self.pool.connection() as conn:
            async with conn.transaction():
                await conn.execute("SELECT pg_advisory_xact_lock(hashtext(%s))", (session_id,))
                await conn.execute("INSERT INTO forgotten (session_id) VALUES (%s) ON CONFLICT DO NOTHING",
                                   (session_id,))
                cur = await conn.execute(
                    "SELECT count(DISTINCT ref) FROM chunks WHERE source = 'conversation' AND session_id = %s",
                    (session_id,))
                n = (await cur.fetchone())[0]
                await conn.execute("DELETE FROM chunks WHERE source = 'conversation' AND session_id = %s",
                                   (session_id,))
                return n

    async def is_forgotten(self, session_id: str) -> bool:
        async with self.pool.connection() as conn:
            cur = await conn.execute("SELECT 1 FROM forgotten WHERE session_id = %s", (session_id,))
            return await cur.fetchone() is not None

    async def forgotten(self) -> list[tuple[str, datetime]]:
        async with self.pool.connection() as conn:
            cur = await conn.execute("SELECT session_id, forgotten_at FROM forgotten ORDER BY forgotten_at")
            return await cur.fetchall()
