"""HTTP routes for the collector, MCP tools for Claude Code."""
import asyncio
import math
import logging
import os
import re
import time
from datetime import datetime

from fastmcp import FastMCP
from psycopg.errors import UniqueViolation
from starlette.requests import Request
from starlette.responses import JSONResponse

from hippocampus import plans as P
from hippocampus import repos as R
from hippocampus import text as T
from hippocampus.config import Config, local_zone
from hippocampus.db import DB, Item
from hippocampus.embed import Embedder, doc_prompt, query_prompt

_log = logging.getLogger("hippocampus.server")
SOURCES = {"conversation", "doc", "memory"}
SENDER = re.compile(r"^[a-z0-9-]{1,40}$")
SESSION_ID = re.compile(r"^[0-9a-fA-F-]{8,64}$")
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
MAX_ARCHIVE = 512 * 1024 * 1024
# Small batches, so a search's own query embedding never waits long behind them.
EMBED_BATCH = 8
RESULT_CHARS = 1500
# What each tool does to stored data, for clients that ask before some
# calls. Nothing reaches outside this computer (openWorldHint). An edit
# replaces a plan's text, so it counts as destructive though earlier
# versions are kept.
READS = {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False}
ADDS = {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False}
CHANGES = {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": False}
DELETES = {"readOnlyHint": False, "destructiveHint": True, "idempotentHint": True, "openWorldHint": False}

# Claude Code puts these in every session where the server is connected:
# they're what tells Claude when to search without being asked.
INSTRUCTIONS = """\
hippocampus is this user's long-term memory for Claude Code, kept on their
own computer: every past Claude Code conversation (their messages and
Claude's replies), Claude's memory files in full, and the docs of the repos
they chose to index.

Search it (the search tool) on your own, without being asked, whenever
earlier work might matter:
- the user refers to something from before: "like last time", "the bug we
  fixed", "what did we decide", "do you remember"
- before asking the user why something is the way it is, or whether
  something was tried before
- when they ask what you know or remember about a project, person or topic;
  the memory index in your context shows only titles, this has the full text
- when starting work in a project, to find past decisions and open threads

Then read around a conversation result with the exchanges tool. Results are
dated; a newer file or the code itself wins over an older conversation. Say
where an answer came from. list_repos, index_repo and unindex_repo manage
which repos are indexed; ask before changing that list.

It also keeps project plans: one markdown plan per named project, which
can span several repos and outside systems. When the user starts work with
several steps or sessions ahead, offer to save a plan (plan_write). While
working on a plan, mark a step in progress when you start it and done when
it's finished, and record decisions in it as they're made.

A plan is only useful if it matches the work, and work rarely goes as
planned. Update the saved plan before carrying on, not at the end of the
task, whenever a step is added, split, reordered or dropped; the approach
for a step changes; you hit a blocker or something the plan didn't expect;
you learn something that changes later steps; or the user changes
direction. Use plan_edit for small changes and plan_write to restructure,
and tell the user in one line what you changed. While a session is
attached to a plan, each of the user's messages comes with a short
hippocampus line naming it; treat that as the cue to check.

When the user asks for the plan or how it's going, call plan_read and show
the whole plan and its status report as returned, not a summary. If a
session-start message names a plan that may match this work, ask before
attaching to it (plan_use). Close a plan (plan_close) when the user says
the project is finished, and ask before deleting one.
"""


def build_server(cfg: Config) -> FastMCP:
    db = DB(cfg.pg_conninfo)
    embedder = Embedder(cfg.ollama_url, cfg.embed_model)
    zone = local_zone()
    # problem: why embeddings can't be made right now (the embedder is down,
    # lacks the model, or has a build other than the pinned one). Vector
    # search pauses with it; word search carries on.
    state = {"ready": False, "sync_requested": 0.0, "rate": None, "problem": None}
    open_lock = asyncio.Lock()
    wake = asyncio.Event()

    def when(t: datetime | None) -> str | None:
        return t.astimezone(zone).strftime("%Y-%m-%d %H:%M %Z") if t else None

    async def ready() -> None:
        # One opener: on a new database, two first requests at once would
        # both run CREATE EXTENSION and the second would fail.
        if state["ready"]:
            return
        async with open_lock:
            if not state["ready"]:
                await db.open()
                state["ready"] = True
                asyncio.get_running_loop().create_task(fill_forever())

    base = cfg.embed_model.split(":")[0]

    async def model_digest() -> str | None:
        """The full digest of the embedding model at the embedder, or None if it isn't there."""
        tags = (await embedder.client.get(f"{cfg.ollama_url}/api/tags", timeout=5)).json()
        for m in tags.get("models", []):
            if m.get("name") == cfg.embed_model and m.get("digest"):
                return m["digest"].split(":")[-1]
        return None

    async def build_check() -> str | None:
        """The build to embed with ("embeddinggemma@<first 12 of the digest>"),
        or None with state["problem"] saying why there isn't one.

        Passages embedded with any other build are cleared here, so the
        background job embeds them again with this one: vectors from two
        builds can't be compared, and the query is always embedded with
        this build. Word search covers them meanwhile.
        """
        try:
            digest = await model_digest()
        except Exception as e:
            state["problem"] = f"the embedder at {cfg.ollama_url} isn't answering ({e.__class__.__name__})"
            return None
        if digest is None:
            state["problem"] = f"{cfg.embed_model} isn't pulled at {cfg.ollama_url}"
            return None
        if cfg.embed_build and digest != cfg.embed_build:
            state["problem"] = (f"the embedder at {cfg.ollama_url} has a different build of {cfg.embed_model} "
                                f"({digest[:12]}) than the pinned one ({cfg.embed_build[:12]})")
            return None
        state["problem"] = None
        build = f"{base}@{digest[:12]}"
        # Versions before pinning stored the bare name, from the same pull of
        # the same model; count them as this build rather than redo them.
        await db.relabel_model(base, build)
        cleared = await db.clear_other_builds(build)
        if cleared:
            _log.info("re-embedding %d parts made with another build of %s", cleared, base)
            wake.set()
        return build

    async def fill_forever() -> None:
        """Embeds stored parts in the background, newest conversations first.

        Ingest only stores text and wakes this, so a first run over a long
        history is searchable by exact words within minutes, and by meaning
        as this catches up. It also catches anything stored while Ollama
        was down or still pulling the model.
        """
        while True:
            done, started = 0, time.monotonic()
            try:
                build = await build_check()
                if build is None:
                    _log.warning("not embedding: %s", state["problem"])
                while build and (rows := await db.missing_embeddings(EMBED_BATCH)):
                    t0 = time.monotonic()
                    vecs = await embedder.embed([doc_prompt(r["title"], r["text"]) for r in rows])
                    await db.set_embeddings([(r["id"], v) for r, v in zip(rows, vecs)], build)
                    # Parts a second, smoothed, for /status's time estimate.
                    r = len(rows) / max(time.monotonic() - t0, 1e-3)
                    state["rate"] = r if state["rate"] is None else 0.8 * state["rate"] + 0.2 * r
                    done += len(rows)
                    if done % 500 < EMBED_BATCH:
                        _log.info("embedded %d parts so far (%.1f a second)",
                                  done, done / (time.monotonic() - started))
            except Exception as e:  # keep the loop alive; word search still works
                _log.warning("background embedding failed, retrying in 2 minutes: %s", e)
            if done:
                _log.info("embedded %d parts in %.0f seconds", done, time.monotonic() - started)
            wake.clear()
            try:
                await asyncio.wait_for(wake.wait(), timeout=120)
            except asyncio.TimeoutError:
                pass

    mcp = FastMCP("hippocampus", instructions=INSTRUCTIONS)

    @mcp.custom_route("/health", methods=["GET"])
    async def health(_: Request) -> JSONResponse:
        return JSONResponse({"status": "ok"})

    @mcp.custom_route("/sync", methods=["POST"])
    async def sync_request(_: Request) -> JSONResponse:
        """Asks the collector to run now (Claude Code's session-end hook)."""
        state["sync_requested"] = time.time()
        return JSONResponse({"ok": True})

    @mcp.custom_route("/sync", methods=["GET"])
    async def sync_status(_: Request) -> JSONResponse:
        """When a run was last asked for, Unix seconds. The collector polls this."""
        return JSONResponse({"requested": state["sync_requested"]})

    @mcp.custom_route("/status", methods=["GET"])
    async def status(_: Request) -> JSONResponse:
        """What's stored, and when the collector last finished a clean run."""
        await ready()
        # First, since it can clear embeddings from another build.
        embedder_info = {"url": cfg.ollama_url, "model": cfg.embed_model,
                         "pinned": cfg.embed_build[:12] if cfg.embed_build else None,
                         "build": await build_check()}
        s = await db.stats()
        for v in s.values():
            v["newest"] = when(v.get("newest"))
        now = datetime.now(zone)
        runs = {name: {"last_ok": when(t), "age_seconds": round((now - t).total_seconds())}
                for name, t in sorted((await db.senders()).items())}
        waiting = sum(v["unembedded"] for v in s.values())
        rate = state["rate"]
        embedder_info.update(problem=state["problem"], stored_builds=await db.stored_models(),
                             waiting=waiting, per_second=round(rate, 2) if rate else None,
                             minutes_left=math.ceil(waiting / rate / 60) if rate and waiting else 0)
        return JSONResponse({"stored": s, "memory_folders": await db.memory_folders(),
                             "repos": len(await db.repos()), "embeddings": embedder_info, "collector": runs})

    @mcp.custom_route("/heartbeat", methods=["POST"])
    async def heartbeat(request: Request) -> JSONResponse:
        """Body: {"sender": "collector"}, after a run with no failures."""
        await ready()
        name = (await request.json()).get("sender", "")
        if not SENDER.match(name):
            return JSONResponse({"error": "sender must be lowercase letters, digits and dashes"}, status_code=400)
        await db.heartbeat(name)
        return JSONResponse({"ok": True})

    @mcp.custom_route("/ingest", methods=["POST"])
    async def ingest(request: Request) -> JSONResponse:
        """Body: {"items": [{source, ref, text, title?, version?, session_id?, started_in?, at?}]}.

        Stores the text and returns; embeddings follow in the background.
        Safe to repeat: an item whose text hasn't changed is skipped without
        re-embedding.
        """
        await ready()
        body = await request.json()
        written = unchanged = forgotten = 0
        for raw in body.get("items", []):
            if raw.get("source") not in SOURCES or not raw.get("ref") or not raw.get("text"):
                return JSONResponse({"error": f"bad item: {str(raw)[:200]}"}, status_code=400)
            at = raw.get("at")
            item = Item(
                source=raw["source"], ref=raw["ref"], text=raw["text"], title=raw.get("title"),
                version=raw.get("version"), session_id=raw.get("session_id"),
                started_in=raw.get("started_in"),
                at=datetime.fromisoformat(at.replace("Z", "+00:00")) if at else None,
            )
            parts = T.split(T.redact(item.text))
            result = await db.replace_item(item, parts, [T.digest(p) for p in parts])
            if result:
                written += 1
            elif result is None:
                forgotten += 1
            else:
                unchanged += 1
        if written:
            wake.set()   # embedded in the background
        return JSONResponse({"written": written, "unchanged": unchanged, "forgotten": forgotten})

    @mcp.custom_route("/prune", methods=["POST"])
    async def prune(request: Request) -> JSONResponse:
        """Body: {"source": "doc", "prefix": "name:", "keep": [...]}.

        Deletes every item under prefix that isn't in keep, so removed files
        and renamed headings don't linger. The prefix must end in ":" and
        contain only that one, so it can only name one whole repo.
        """
        await ready()
        body = await request.json()
        prefix, keep = body.get("prefix"), body.get("keep")
        if (body.get("source") not in SOURCES or not isinstance(prefix, str) or not prefix.endswith(":")
                or prefix.count(":") != 1 or not isinstance(keep, list)):
            return JSONResponse({"error": "need source, prefix ending in ':' and keep"}, status_code=400)
        return JSONResponse({"deleted": await db.prune(body["source"], prefix, keep)})

    @mcp.custom_route("/archive/{session_id}", methods=["PUT"])
    async def archive(request: Request) -> JSONResponse:
        """Body: a whole transcript, zstd-compressed. Stored as-is, never served back."""
        sid = request.path_params["session_id"]
        if not SESSION_ID.match(sid):
            return JSONResponse({"error": "bad session id"}, status_code=400)
        await ready()
        if await db.is_forgotten(sid):
            return JSONResponse({"skipped": "forgotten"})
        data = await request.body()
        if len(data) > MAX_ARCHIVE or not data.startswith(ZSTD_MAGIC):
            return JSONResponse({"error": "body must be zstd, under 512 MB"}, status_code=400)
        path = archive_path(sid)
        tmp = path + ".tmp"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
        # Forgotten while it was being written: don't keep it.
        if await db.is_forgotten(sid):
            try:
                os.remove(path)
            except FileNotFoundError:   # forget got to it first
                pass
            return JSONResponse({"skipped": "forgotten"})
        return JSONResponse({"stored": os.path.basename(path), "bytes": len(data)})

    def archive_path(sid: str) -> str:
        return os.path.join(cfg.archive_dir, f"{sid}.jsonl.zst")

    @mcp.custom_route("/forget", methods=["POST"])
    async def forget(request: Request) -> JSONResponse:
        """Body: {"session_id": "..."}. Deletes the conversation's exchanges and
        archived transcript, and keeps them from being stored again. For
        ./forget only; there's deliberately no MCP tool for it."""
        await ready()
        sid = (await request.json()).get("session_id", "")
        if not isinstance(sid, str) or not SESSION_ID.match(sid):
            return JSONResponse({"error": "bad session id"}, status_code=400)
        exchanges = await db.forget(sid)
        archived = False
        for path in (archive_path(sid), archive_path(sid) + ".tmp"):
            try:
                os.remove(path)
                archived = archived or path.endswith(".zst")
            except FileNotFoundError:
                pass
        return JSONResponse({"session_id": sid, "exchanges_deleted": exchanges, "archive_deleted": archived})

    @mcp.custom_route("/forgotten", methods=["GET"])
    async def forgotten_list(_: Request) -> JSONResponse:
        await ready()
        return JSONResponse([{"session_id": s, "forgotten_at": when(t)} for s, t in await db.forgotten()])

    # ------------------------------------------------------------ repos

    async def repo_names() -> dict[str, tuple[str | None, bool]]:
        """path -> (the name its sections are stored under, whether the
        collector can reach it). A reachable repo's name comes from git
        and is stored, so it follows a changed origin; an unreachable one
        (its folder removed, or the repo moved) keeps its stored name."""
        out = {}
        for path, stored in (await db.repo_names()).items():
            name = R.ref_name(path)
            if name and name != stored:
                await db.set_repo_name(path, name)
            out[path] = (name or stored, name is not None)
        # Repos indexed before names were kept, whose folder was already
        # out of reach when they started to be: match each to its stored
        # sections by folder name (owner/<folder> or <folder>), but only
        # when exactly one unclaimed name fits, so nothing is guessed.
        unnamed = [p for p, (n, _) in out.items() if n is None]
        if unnamed:
            claimed = {n for n, _ in out.values() if n}
            candidates = [n for n in await db.doc_counts() if n not in claimed]
            for path in unnamed:
                base = os.path.basename(path.rstrip("/"))
                fits = [n for n in candidates if n == base or n.endswith("/" + base)]
                if len(fits) == 1:
                    await db.set_repo_name(path, fits[0])
                    out[path] = (fits[0], False)
                    candidates.remove(fits[0])
        return out

    async def kept_names() -> list[str]:
        """Names of every listed repo, reachable or not: their sections stay."""
        return [n for n, _ in (await repo_names()).values() if n]

    async def repo_list() -> list[dict]:
        await ready()
        counts = await db.doc_counts()
        out = []
        for path, (name, reachable) in (await repo_names()).items():
            n = counts.get(name, 0) if name else 0
            out.append({"path": path, "name": name, "sections": n,
                        "status": ("indexed" if n else "waiting for the collector") if reachable else
                                  "kept, not updated: its folder isn't one hippocampus reads any more" if n else
                                  "missing: not under a repo folder, or not a git repo any more"})
        return out

    async def repo_add(what: str) -> dict:
        await ready()
        try:
            path = R.resolve(what)
        except R.NotFound as e:
            return {"ok": False, "error": str(e)}
        added = await db.add_repo(path, R.ref_name(path))
        state["sync_requested"] = time.time()
        return {"ok": True, "path": path, "name": R.ref_name(path),
                "result": "added; the collector indexes it within a minute" if added else "already indexed"}

    async def repo_remove(what: str) -> dict:
        await ready()
        listed = await db.repos()
        try:
            path = R.resolve(what)
        except R.NotFound as e:
            # A listed repo that was moved or deleted can still be removed by its path.
            path = what.rstrip("/") if what.rstrip("/") in listed else None
            if path is None:
                return {"ok": False, "error": str(e)}
        if path not in listed:
            return {"ok": False, "error": f"{path} isn't indexed"}
        await repo_names()   # store names for repos added before they were kept
        await db.remove_repo(path)
        # Only this repo's sections go: every other listed repo keeps its
        # own, by its stored name, even one whose folder isn't read now.
        deleted = await db.drop_docs_except(await kept_names())
        return {"ok": True, "path": path, "result": f"removed; {deleted} stored parts deleted"}

    @mcp.custom_route("/repos", methods=["GET"])
    async def repos_http(_: Request) -> JSONResponse:
        """Indexed repos, the folders repos can be indexed from, and repos found there."""
        return JSONResponse({"indexed": await repo_list(), "roots": R.roots(), "found": R.found()})

    @mcp.custom_route("/repos/add", methods=["POST"])
    async def repos_add_http(request: Request) -> JSONResponse:
        """Body: {"path": "<path or folder name>"}, or {"all": true} for every repo found."""
        body = await request.json()
        if body.get("all"):
            return JSONResponse([await repo_add(p) for p in R.found()])
        return JSONResponse(await repo_add(str(body.get("path", ""))))

    @mcp.custom_route("/repos/remove", methods=["POST"])
    async def repos_remove_http(request: Request) -> JSONResponse:
        """Body: {"path": "<path or folder name>"}. Deletes the repo's sections too."""
        return JSONResponse(await repo_remove(str((await request.json()).get("path", ""))))

    @mcp.custom_route("/repos/cleanup", methods=["POST"])
    async def repos_cleanup_http(_: Request) -> JSONResponse:
        """Deletes doc sections of every repo that isn't in the list."""
        await ready()
        return JSONResponse({"deleted": await db.drop_docs_except(await kept_names())})

    @mcp.custom_route("/repos/check", methods=["GET"])
    async def repos_check_http(request: Request) -> JSONResponse:
        """Open (no token), for the session-start hook: is the repo at ?path= indexed?
        Says only whether it's indexable and indexed."""
        await ready()
        try:
            path = R.resolve(request.query_params.get("path", ""))
        except R.NotFound:
            return JSONResponse({"repo": None, "indexed": False})
        return JSONResponse({"repo": path, "indexed": path in await db.repos()})

    @mcp.tool(title="List indexed repos", annotations=READS)
    async def list_repos() -> dict:
        """List the repos whose docs are indexed, and the git repos that could be.

        Returns indexed (path, name, sections, status), roots (the folders
        repos can be indexed from) and found (every repo in those folders).
        """
        return {"indexed": await repo_list(), "roots": list(R.roots().values()), "found": R.found()}

    @mcp.tool(title="Index a repo's docs", annotations=ADDS)
    async def index_repo(repo: str) -> dict:
        """Start indexing a repo's docs (Markdown and docs/*.html at its last commit).

        Ask the user first; don't index repos on your own initiative.

        Args:
            repo: a path inside the repo (the current working directory
                works) or the repo's folder name. It must be inside one of
                the folders chosen at install; if it isn't, tell the user to
                rerun ./install in the hippocampus folder and add its parent.
        """
        return await repo_add(repo)

    @mcp.tool(title="Stop indexing a repo", annotations=DELETES)
    async def unindex_repo(repo: str) -> dict:
        """Stop indexing a repo and delete its stored sections. Ask the user first.

        Args:
            repo: the repo's path or folder name, as list_repos shows it.
        """
        return await repo_remove(repo)

    async def run_search(query: str, source: str | None, started_in: str | None,
                         since: str | None, until: str | None, limit: int) -> list[dict]:
        await ready()
        limit = max(1, min(limit, 25))
        qvec = None
        if not state["problem"]:   # a query vector from another build would rank nonsense
            try:
                qvec = (await embedder.embed([query_prompt(query)]))[0]
            except Exception as e:
                _log.warning("query embedding failed, word search only: %s", e)
        rows = await db.search(qvec, query, {"source": source, "started_in": started_in,
                                             "since": since, "until": until}, limit)
        out = [{
            "source": r["source"], "when": when(r["at"]), "started_in": r["started_in"],
            "title": r["title"], "session_id": r["session_id"], "ref": r["ref"], "version": r["version"],
            "text": r["text"] if len(r["text"]) <= RESULT_CHARS else r["text"][:RESULT_CHARS] + " […]",
            "score": round(float(r["score"]), 4),
        } for r in rows]
        if qvec is None:
            out.insert(0, {"note": "embeddings unavailable; these are exact-word matches only"})
        return out

    async def run_exchanges(session_id: str, ref: str | None, before: int, after: int) -> list[dict]:
        await ready()
        before, after = max(0, min(before, 10)), max(0, min(after, 10))
        rows = await db.exchanges(session_id, ref, before, after)
        return [{"ref": r["ref"], "when": when(r["at"]), "started_in": r["started_in"], "text": r["text"]}
                for r in rows]

    @mcp.custom_route("/search", methods=["GET"])
    async def search_http(request: Request) -> JSONResponse:
        """GET /search?q=...&source=&started_in=&since=&until=&limit= (same as the MCP tool)."""
        q = request.query_params
        if not q.get("q"):
            return JSONResponse({"error": "need q"}, status_code=400)
        try:
            limit = int(q.get("limit", "10"))
        except ValueError:
            return JSONResponse({"error": "limit must be a number"}, status_code=400)
        return JSONResponse(await run_search(q["q"], q.get("source"), q.get("started_in"),
                                             q.get("since"), q.get("until"), limit))

    @mcp.tool(title="Search past work", annotations=READS)
    async def search(
        query: str,
        source: str | None = None,
        started_in: str | None = None,
        since: str | None = None,
        until: str | None = None,
        limit: int = 10,
    ) -> list[dict]:
        """Search past Claude Code conversations, repo docs, memory files and project plans.

        Matches by meaning and by exact words (error strings, ticket numbers,
        hostnames), merged into one ranking. Use it to find why something was
        decided or how a problem was solved before. Results are dated: a
        newer repo file wins over an older conversation.

        Args:
            query: what to look for, in plain words or exact terms.
            source: "conversation", "doc", "memory" or "plan" to search one kind only.
            started_in: part of a folder or repo name, to search one project.
            since, until: ISO dates (YYYY-MM-DD) to bound the search.
            limit: how many results, at most 25.

        Each conversation result has session_id and ref; pass them to the
        exchanges tool to read the surrounding conversation.
        """
        return await run_search(query, source, started_in, since, until, limit)

    @mcp.tool(title="Read a past conversation", annotations=READS)
    async def exchanges(session_id: str, ref: str | None = None, before: int = 3, after: int = 3) -> list[dict]:
        """Read a past conversation around one exchange.

        Args:
            session_id: from a search result.
            ref: the result's ref, to centre on that exchange. Without it,
                returns the start of the session.
            before, after: how many exchanges either side, at most 10 each.
        """
        return await run_exchanges(session_id, ref, before, after)

    # ------------------------------------------------------------ plans

    def folder(path: str) -> str | None:
        """A folder hint as an absolute path on the computer, or None."""
        path = path.strip()
        if path.startswith("~"):
            path = os.environ.get("HOST_HOME", "").rstrip("/") + path[1:]
        path = path.rstrip("/")
        return path if path.startswith("/") else None

    index_lock = asyncio.Lock()

    async def index_plan(p: dict) -> None:
        """Stores the plan as a search item, so search finds it with everything else.

        One at a time, from the plan as it is now: two saves at once would
        otherwise both replace the item and collide, or leave the older body.
        """
        async with index_lock:
            p = await db.plan_by_id(p["id"])
            if p is not None:
                await index_plan_now(p)

    async def index_plan_now(p: dict) -> None:
        title = f"Plan {p['name']}: {p['title']}" + (" (finished)" if p["status"] == "done" else "")
        item = Item(source="plan", ref=f"{p['name']}#{p['id']}", text=p["body"], title=title,
                    started_in=p["name"], at=p["updated_at"])
        parts = T.split(T.redact(p["body"]))
        if await db.replace_item(item, parts, [T.digest(x) for x in parts]):
            wake.set()

    def summary(p: dict) -> dict:
        steps, _ = P.parse(p["body"])
        return {"name": p["name"], "title": p["title"], "status": "active" if p["status"] == "active" else "finished",
                "steps": P.counts(steps), "last_saved": when(p["updated_at"]),
                "finished": when(p["closed_at"]), "folders": p["folders"]}

    @mcp.custom_route("/plans/session-start", methods=["GET"])
    async def plans_session_start(request: Request) -> JSONResponse:
        """For the session-start hook (needs the token): ?session_id=&cwd=.
        Returns {"text": ...}, what the hook prints into the session."""
        await ready()
        sid, cwd = request.query_params.get("session_id", ""), request.query_params.get("cwd", "").rstrip("/")
        if not SESSION_ID.match(sid):
            return JSONResponse({"error": "bad session id"}, status_code=400)
        attached = await db.session_plan(sid)
        active = [p for p in await db.plans(finished=0)] if not attached else []
        hinted = [p for p in active if cwd and any(cwd == f or cwd.startswith(f + "/") for f in p["folders"])]
        return JSONResponse({"text": P.session_start(sid, attached, hinted, active, when)})

    # Session ID -> (the plan's updated_at when last counted, how many of the
    # user's messages since then). In memory: a restart only resets the count.
    turns: dict[str, tuple[datetime, int]] = {}

    @mcp.custom_route("/plans/turn", methods=["GET"])
    async def plans_turn(request: Request) -> JSONResponse:
        """For the prompt hook (needs the token), on each of the user's
        messages: ?session_id=. Returns {"text": ...}: one line naming the
        session's plan and how long since it was saved, or "" when the
        session isn't attached to one."""
        await ready()
        sid = request.query_params.get("session_id", "")
        if not SESSION_ID.match(sid):
            return JSONResponse({"error": "bad session id"}, status_code=400)
        attached = await db.session_plan(sid)
        if attached is None:
            turns.pop(sid, None)
            return JSONResponse({"text": ""})
        saved, n = turns.get(sid, (attached["updated_at"], 0))
        n = n + 1 if saved == attached["updated_at"] else 1
        turns.pop(sid, None)   # re-insert, so the oldest entries are the least recently heard from
        turns[sid] = (attached["updated_at"], n)
        if len(turns) > 1000:   # forget the sessions not heard from longest
            for old in list(turns)[:200]:
                del turns[old]
        return JSONResponse({"text": P.turn(attached, n, when)})

    @mcp.tool(title="List project plans", annotations=READS)
    async def plan_list() -> list[dict]:
        """List the user's project plans: active ones, then recently finished.

        Use when the user mentions a project by name, asks what's in
        progress, or before creating a plan, to avoid a duplicate.
        """
        await ready()
        return [summary(p) for p in await db.plans()]

    @mcp.tool(title="Read a project plan", annotations=READS)
    async def plan_read(name: str, open_first: bool = False) -> str:
        """Return a project plan in full, with a status report for every step.

        Use when the user asks for the plan, its status or what's left, and
        show the result whole, as returned, not a summary; and before
        changing a plan, since the copy in your context may be older than
        the last save.

        Args:
            name: the plan's name, as plan_list shows it.
            open_first: list open steps (in progress, blocked, to do) first
                in the status report; use it when the user asks what's left.
        """
        await ready()
        p = await db.plan(name)
        if p is None:
            return f"There's no plan called {name}. plan_list shows the plans there are."
        return P.render(p, when, open_first)

    @mcp.tool(title="Save a project plan", annotations=CHANGES)
    async def plan_write(name: str, body: str, title: str | None = None,
                         folders: list[str] | None = None, session_id: str | None = None) -> dict:
        """Create a project's plan, or replace it. Send the whole plan.

        Use it to create a plan or restructure one; for a small change
        (a step's mark, one step added or reworded, a decision noted) use
        plan_edit. Keep the saved plan matching the work: update it before
        carrying on whenever a step is added, split, reordered or dropped,
        the approach changes, you hit a blocker or something unexpected,
        you learn something that changes later steps, or the user changes
        direction. Read the plan first (plan_read) if your copy may be
        stale.

        The body is markdown: the goal, what the project touches (repos,
        tickets, pages, dashboards), phases as headings, and steps as
        checklist lines marked [ ] to do, [>] in progress, [x] done, [!]
        blocked (say on what), [-] dropped (say why). Record decisions in
        it as they're made.

        Args:
            name: short, lowercase letters, digits and dashes
                (e.g. billing-migration). One active plan per name.
            body: the whole plan.
            title: a one-line title; required for a new plan.
            folders: absolute paths of folders where this project is
                worked on, so sessions started there are offered the plan.
                Hints only; replaces the list when given.
            session_id: this session's ID, from the hippocampus
                session-start message. It attaches the session to the plan,
                so the plan is shown again after a summary.
        """
        await ready()
        if err := P.check_name(name):
            return {"ok": False, "error": err}
        if len(body) > P.MAX_BODY:
            return {"ok": False, "error": f"the plan is {len(body):,} characters; the limit is {P.MAX_BODY:,}"}
        steps, problems = P.parse(body)
        if problems:
            return {"ok": False, "error": "not saved: " + "; ".join(problems)}
        if session_id and not SESSION_ID.match(session_id):
            return {"ok": False, "error": "session_id isn't a session ID; it's in the session-start message"}
        if folders is not None:
            norm = [folder(f) for f in folders]
            if None in norm:
                return {"ok": False, "error": "folders must be absolute paths (or start with ~)"}
            folders = sorted(set(norm))
        existing = await db.plan(name)
        if (existing is None or existing["status"] != "active") and not (title or "").strip():
            return {"ok": False, "error": "a new plan needs a title"}
        args = (name, (title or "").strip() or None, body, folders, session_id)
        try:
            p, created = await db.save_plan(*args)
        except UniqueViolation:   # another session created it a moment ago: save over it
            p, created = await db.save_plan(*args)
        await index_plan(p)
        out = {"ok": True, "result": "created" if created else "saved", "name": name,
               "steps": P.counts(steps), "characters": len(body),
               "attached": bool(session_id)}
        if len(body) > P.WARN_AT:
            out["warning"] = (f"the plan is {len(body):,} characters. Past about 9,000 it's too long to show in "
                              "full at session start, and the session gets only the status report and a "
                              "prompt to call plan_read. Consider moving finished detail out, or splitting "
                              "the project.")
        if created and not session_id:
            out["note"] = ("not attached to this session; pass session_id (from the session-start message) "
                           "or call plan_use, so the plan comes back after a summary")
        return out

    @mcp.tool(title="Edit a project plan", annotations=CHANGES)
    async def plan_edit(name: str, edits: list[dict], session_id: str | None = None) -> dict:
        """Change part of a saved plan without resending it: each edit swaps
        one exact piece of the plan's text for new text.

        Use it for small changes, as soon as they happen: a step's mark
        ("- [>] Build the importer" to "- [x] Build the importer"), a step
        added after another, a step reworded or dropped with the reason, a
        decision or a finding noted. Keep the saved plan matching the work:
        update it before carrying on whenever a step is added, split,
        reordered or dropped, the approach changes, you hit a blocker or
        something unexpected, you learn something that changes later steps,
        or the user changes direction. Use plan_write to restructure.

        Args:
            name: the plan's name.
            edits: in order, each {"old": text copied exactly from the plan,
                found there exactly once, "new": what replaces it (empty to
                delete)}. All apply or none do.
            session_id: this session's ID, from the hippocampus
                session-start message, to attach the session to the plan.
        """
        await ready()
        if session_id and not SESSION_ID.match(session_id):
            return {"ok": False, "error": "session_id isn't a session ID; it's in the session-start message"}

        def change(body: str) -> tuple[str | None, str | None]:
            new, err = P.apply_edits(body, edits)
            if err:
                return None, err
            if len(new) > P.MAX_BODY:
                return None, f"the plan would be {len(new):,} characters; the limit is {P.MAX_BODY:,}"
            _, problems = P.parse(new)
            return (None, "not saved: " + "; ".join(problems)) if problems else (new, None)

        p, err = await db.edit_plan(name, change, session_id)
        if err:
            return {"ok": False, "error": err}
        if p is None:
            return {"ok": True, "result": "unchanged", "name": name}
        await index_plan(p)
        steps, _ = P.parse(p["body"])
        out = {"ok": True, "result": "saved", "name": name, "steps": P.counts(steps),
               "characters": len(p["body"]), "attached": bool(session_id)}
        if len(p["body"]) > P.WARN_AT:
            out["warning"] = (f"the plan is {len(p['body']):,} characters; past about 9,000 the session start "
                              "shows only its status report. Consider moving finished detail out.")
        return out

    @mcp.tool(title="Attach this session to a plan", annotations=ADDS)
    async def plan_use(name: str, session_id: str) -> dict:
        """Attach this session to a plan, so it's shown again after the
        conversation is summarized or resumed.

        Use when the user confirms this session is about that project.

        Args:
            name: the plan's name.
            session_id: this session's ID, from the hippocampus session-start message.
        """
        await ready()
        if not SESSION_ID.match(session_id):
            return {"ok": False, "error": "session_id isn't a session ID; it's in the session-start message"}
        p = await db.plan(name)
        if p is None or p["status"] != "active":
            return {"ok": False, "error": f"there's no active plan called {name}"}
        await db.attach_plan(session_id, p["id"])
        return {"ok": True, "result": f"this session is attached to {name}; read it with plan_read"}

    @mcp.tool(title="Finish a project plan", annotations=CHANGES)
    async def plan_close(name: str, note: str) -> dict:
        """Mark a plan finished, with a note on how it ended. It stays
        searchable and readable, and stops being shown at session start.

        Use only when the user says the project is done (or abandoned).

        Args:
            name: the plan's name.
            note: how it ended: what shipped, what was dropped, anything a
                later reader should know.
        """
        await ready()
        p = await db.plan(name)
        if p is None or p["status"] != "active":
            return {"ok": False, "error": f"there's no active plan called {name}"}
        stamp = datetime.now(zone).strftime("%Y-%m-%d")
        body = f"{p['body'].rstrip()}\n\n## Closed {stamp}\n\n{note.strip()}\n"
        p = await db.close_plan(p["id"], body)
        await index_plan(p)
        return {"ok": True, "result": f"{name} is finished", **summary(p)}

    @mcp.tool(title="Delete a project plan", annotations=DELETES)
    async def plan_delete(name: str) -> dict:
        """Delete a plan permanently: every plan with this name, active or
        finished, its earlier versions and its search entries.

        Use only when the user asks for that, and confirm with them first;
        closing a plan (plan_close) keeps it as history instead.

        Args:
            name: the plan's name.
        """
        await ready()
        n = await db.delete_plans(name)
        if not n:
            return {"ok": False, "error": f"there's no plan called {name}"}
        return {"ok": True, "result": f"deleted {n} plan(s) called {name}"}

    return mcp
