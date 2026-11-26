"""Postgres: schema, ingest, search.

One table. Each row is one passage ("part") of one item: an exchange
(the person's message plus Claude's reply), a doc section or a memory file. An
item is identified by (source, ref); a long item has several parts.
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
CREATE TABLE IF NOT EXISTS senders (
  name     text PRIMARY KEY,
  last_ok  timestamptz NOT NULL
);
"""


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

    async def replace_item(self, item: Item, parts: list[str], hashes: list[str]) -> bool:
        """Stores an item's parts, unless the same text is already there.

        Returns True when rows were written (and need embeddings). Replacing
        the whole item, rather than upserting parts, means an item that got
        shorter doesn't keep stale tail parts.
        """
        async with self.pool.connection() as conn:
            cur = await conn.execute(
                "SELECT hash FROM chunks WHERE source = %s AND ref = %s ORDER BY part",
                (item.source, item.ref),
            )
            if [r[0] for r in await cur.fetchall()] == hashes:
                return False
            async with conn.transaction():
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
        """Parts waiting for an embedding: conversations, then memory, then
        repo docs, newest first within each."""
        async with self.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                """SELECT id, title, text FROM chunks WHERE embedding IS NULL
                   ORDER BY CASE source WHEN 'conversation' THEN 0 WHEN 'memory' THEN 1 ELSE 2 END,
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

    async def add_repo(self, path: str) -> bool:
        async with self.pool.connection() as conn:
            cur = await conn.execute("INSERT INTO repos (path) VALUES (%s) ON CONFLICT DO NOTHING", (path,))
            return cur.rowcount == 1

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
