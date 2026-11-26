"""HTTP routes for the collector, MCP tools for Claude Code."""
import asyncio
import math
import logging
import os
import re
import time
from datetime import datetime

from fastmcp import FastMCP
from starlette.requests import Request
from starlette.responses import JSONResponse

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
        written = unchanged = 0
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
            if await db.replace_item(item, parts, [T.digest(p) for p in parts]):
                written += 1
            else:
                unchanged += 1
        if written:
            wake.set()   # embedded in the background
        return JSONResponse({"written": written, "unchanged": unchanged})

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
        data = await request.body()
        if len(data) > MAX_ARCHIVE or not data.startswith(ZSTD_MAGIC):
            return JSONResponse({"error": "body must be zstd, under 512 MB"}, status_code=400)
        path = os.path.join(cfg.archive_dir, f"{sid}.jsonl.zst")
        tmp = path + ".tmp"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
        return JSONResponse({"stored": os.path.basename(path), "bytes": len(data)})

    # ------------------------------------------------------------ repos

    async def repo_list() -> list[dict]:
        await ready()
        counts = await db.doc_counts()
        out = []
        for path in await db.repos():
            name = R.ref_name(path)
            out.append({"path": path, "name": name,
                        "sections": counts.get(name, 0) if name else 0,
                        "status": "indexed" if name and counts.get(name) else
                                  "waiting for the collector" if name else
                                  "missing: not under a repo folder, or not a git repo any more"})
        return out

    async def repo_add(what: str) -> dict:
        await ready()
        try:
            path = R.resolve(what)
        except R.NotFound as e:
            return {"ok": False, "error": str(e)}
        added = await db.add_repo(path)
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
        await db.remove_repo(path)
        keep = [n for n in (R.ref_name(p) for p in await db.repos()) if n]
        deleted = await db.drop_docs_except(keep)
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
        keep = [n for n in (R.ref_name(p) for p in await db.repos()) if n]
        return JSONResponse({"deleted": await db.drop_docs_except(keep)})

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

    @mcp.tool
    async def list_repos() -> dict:
        """List the repos whose docs are indexed, and the git repos that could be.

        Returns indexed (path, name, sections, status), roots (the folders
        repos can be indexed from) and found (every repo in those folders).
        """
        return {"indexed": await repo_list(), "roots": list(R.roots().values()), "found": R.found()}

    @mcp.tool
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

    @mcp.tool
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

    @mcp.tool
    async def search(
        query: str,
        source: str | None = None,
        started_in: str | None = None,
        since: str | None = None,
        until: str | None = None,
        limit: int = 10,
    ) -> list[dict]:
        """Search past Claude Code conversations, repo docs and memory files.

        Matches by meaning and by exact words (error strings, ticket numbers,
        hostnames), merged into one ranking. Use it to find why something was
        decided or how a problem was solved before. Results are dated: a
        newer repo file wins over an older conversation.

        Args:
            query: what to look for, in plain words or exact terms.
            source: "conversation", "doc" or "memory" to search one kind only.
            started_in: part of a folder or repo name, to search one project.
            since, until: ISO dates (YYYY-MM-DD) to bound the search.
            limit: how many results, at most 25.

        Each conversation result has session_id and ref; pass them to the
        exchanges tool to read the surrounding conversation.
        """
        return await run_search(query, source, started_in, since, until, limit)

    @mcp.tool
    async def exchanges(session_id: str, ref: str | None = None, before: int = 3, after: int = 3) -> list[dict]:
        """Read a past conversation around one exchange.

        Args:
            session_id: from a search result.
            ref: the result's ref, to centre on that exchange. Without it,
                returns the start of the session.
            before, after: how many exchanges either side, at most 10 each.
        """
        return await run_exchanges(session_id, ref, before, after)

    return mcp
