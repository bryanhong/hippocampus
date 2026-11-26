"""Sends conversations, memory and repo docs to the server.

Runs in its own container with ~/.claude and the chosen repo folders mounted
read-only. Every INTERVAL seconds, or within a few seconds of a POST /sync
(Claude Code's session-end hook), it:

  * sends each new exchange (the person's message plus Claude's text
    replies; no tool calls or tool output) from transcripts under
    ~/.claude/projects that changed since the last run
  * archives each transcript whole, zstd-compressed, once it has been quiet
    for ARCHIVE_IDLE, or every ARCHIVE_MAX_AGE while it's still growing
  * sends memory files: each project's memory folder, ~/.claude/memory,
    and any memory folder outside ~/.claude that install mounted at /memory
  * sends repo docs: each mounted folder that's a git repo, and each git
    repo directly inside one, when its last commit changed (and once a day)

then checks in with POST /heartbeat. Subagent transcripts and compaction
summaries are skipped. State is in /state/state.json (a Docker volume);
delete it to send everything again.

Settings: SERVER_URL, TOKEN, HOST_HOME (the home folder outside Docker, to
show where a conversation started), INTERVAL (seconds, default 300).
"""
import datetime
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

from hippocampus import docs
from hippocampus import repos as R

SERVER = os.environ.get("SERVER_URL", "http://server:8000").rstrip("/")
CLAUDE = Path(os.environ.get("CLAUDE_DIR", "/claude"))
# Memory folders outside ~/.claude, which install mounts here by name: an
# autoMemoryDirectory set elsewhere, or where ~/.claude/memory links to.
MEMORY = Path(os.environ.get("MEMORY_DIR", "/memory"))
STATE = Path(os.environ.get("STATE_FILE", "/state/state.json"))
HOST_HOME = os.environ.get("HOST_HOME", "").rstrip("/") + "/"
INTERVAL = int(os.environ.get("INTERVAL", "300"))
BATCH = 50
ARCHIVE_IDLE = 10 * 60
ARCHIVE_MAX_AGE = 6 * 3600
DOCS_MAX_AGE = 86400

REMINDER = re.compile(r"<system-reminder>.*?</system-reminder>", re.S)
# User-role records that aren't something the person typed.
NOT_TYPED = ("<command-", "<local-command", "<task-notification>", "Caveat:", "[Request interrupted")


def log(msg: str) -> None:
    stamp = datetime.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S")
    print(f"{stamp} {msg}", flush=True)


def request(method: str, path: str, body: bytes | None = None, ctype: str = "application/json") -> dict:
    req = urllib.request.Request(SERVER + path, data=body, method=method, headers={
        "Authorization": "Bearer " + os.environ["TOKEN"], "Content-Type": ctype})
    with urllib.request.urlopen(req, timeout=600) as r:
        return json.loads(r.read())


def post(path: str, obj) -> dict:
    return request("POST", path, json.dumps(obj).encode())


# ---------------------------------------------------------------- transcripts

def user_text(content) -> str | None:
    if isinstance(content, str):
        text = content
    elif isinstance(content, list):
        # A list holding only tool results is the harness answering a tool
        # call, not a message.
        parts = [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
        if not parts:
            return None
        text = "\n".join(parts)
    else:
        return None
    text = REMINDER.sub("", text).strip()
    if not text or text.startswith(NOT_TYPED):
        return None
    return text


def started_in(cwd: str) -> str:
    if HOST_HOME != "/" and cwd + "/" == HOST_HOME:
        return "~"
    if HOST_HOME != "/" and cwd.startswith(HOST_HOME):
        return cwd[len(HOST_HOME):]
    return cwd


def exchanges(path: Path) -> list[dict]:
    """Each message the person typed, with the text of Claude's replies up to the next one."""
    out, cur = [], None
    with open(path, errors="replace") as f:
        for line in f:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if e.get("isSidechain") or e.get("isCompactSummary") or e.get("isMeta"):
                continue
            t, msg = e.get("type"), e.get("message") or {}
            if t == "user":
                text = user_text(msg.get("content"))
                if text is None or not e.get("uuid"):
                    continue
                cur = {"source": "conversation", "ref": e["uuid"], "session_id": path.stem,
                       "started_in": started_in(e.get("cwd") or ""), "at": e.get("timestamp"),
                       "user": text, "replies": []}
                out.append(cur)
            elif t == "assistant" and cur is not None:
                for b in msg.get("content") or []:
                    if isinstance(b, dict) and b.get("type") == "text" and b.get("text", "").strip():
                        cur["replies"].append(b["text"].strip())
    items = []
    for x in out:
        text = "User: " + x.pop("user")
        replies = x.pop("replies")
        if replies:
            text += "\n\nClaude: " + "\n\n".join(replies)
        x["text"] = text
        items.append(x)
    return items


def archive(path: Path) -> None:
    # Compress a snapshot: zstd reading the file itself fails (exit 27)
    # when an open session appends to it meanwhile.
    data = subprocess.run(["zstd", "-q", "-3", "-c"], input=path.read_bytes(), check=True,
                          capture_output=True).stdout
    request("PUT", f"/archive/{path.stem}", data, "application/zstd")


def send_transcripts(state: dict, failures: list) -> str:
    seen = state.setdefault("transcripts", {})
    now = time.time()
    files = items = written = archived = 0
    # Newest first, so recent work is searchable soonest on a first run.
    paths = sorted((CLAUDE / "projects").glob("*/*.jsonl"), key=lambda p: p.stat().st_mtime, reverse=True)
    for path in paths:
        if path.stem.startswith("agent-"):
            continue
        st = path.stat()
        prev = seen.get(path.name, {})
        changed = prev.get("size") != st.st_size or prev.get("mtime") != st.st_mtime
        archive_due = prev.get("archived_size") != st.st_size and (
            now - st.st_mtime >= ARCHIVE_IDLE or now - prev.get("archived_at", 0) >= ARCHIVE_MAX_AGE)
        if not changed and not archive_due:
            continue
        try:
            if changed:
                found = exchanges(path)
                for i in range(0, len(found), BATCH):
                    written += post("/ingest", {"items": found[i:i + BATCH]}).get("written", 0)
                files += 1
                items += len(found)
                prev.update(size=st.st_size, mtime=st.st_mtime)
            if archive_due:
                archive(path)
                archived += 1
                prev.update(archived_size=st.st_size, archived_at=now)
            seen[path.name] = prev
        except (urllib.error.URLError, subprocess.CalledProcessError, OSError, KeyError) as e:
            failures.append(f"{path.name}: {e}")
    if not (files or archived):
        return ""
    return f"transcripts: {files} changed, {items} exchanges, {written} new or changed, {archived} archived"


# ---------------------------------------------------------------- memory and repos

def sources() -> list[tuple[str, Path, bool]]:
    """(name, folder, is_memory) for everything to index besides transcripts."""
    out = []
    for d in sorted((CLAUDE / "projects").glob("*/memory")):
        if d.is_dir():
            out.append((f"memory/{d.parent.name}", d, True))
    if (CLAUDE / "memory").is_dir():
        out.append(("memory/claude", CLAUDE / "memory", True))
    if MEMORY.is_dir():
        out.extend((f"memory/{d.name}", d, True) for d in sorted(MEMORY.iterdir()) if d.is_dir())
    # Only the repos in the list (Claude's index_repo, ./repos add).
    for item in request("GET", "/repos")["indexed"]:
        c = R.to_container(item["path"])
        if c is not None and docs.is_git(str(c)):
            out.append((None, c, False))
    return out


def index(name: str, files: dict, commit, at, memory: bool) -> str:
    items = docs.items_for(name, files, commit, at, memory)
    if not items:
        # An empty send followed by /prune would delete everything under this name.
        return ""
    written = 0
    for i in range(0, len(items), BATCH):
        written += post("/ingest", {"items": items[i:i + BATCH]})["written"]
    deleted = 0
    for source in {it["source"] for it in items}:
        keep = [it["ref"] for it in items if it["source"] == source]
        deleted += post("/prune", {"source": source, "prefix": f"{name}:", "keep": keep})["deleted"]
    return f"{name}: {len(items)} sections, {written} new or changed, {deleted} parts deleted"


def send_docs(state: dict, failures: list) -> list[str]:
    done = state.setdefault("docs", {})
    lines = []
    current = sources()
    # Forget repos taken off the list, so adding one back indexes it again.
    for key in set(done) - {str(d) for _, d, _ in current}:
        del done[key]
    for name, d, memory in current:
        key = str(d)
        try:
            fp = docs.fingerprint(str(d))
            last = done.get(key)
            if fp is None or (last and last["fp"] == fp and time.time() - last["at"] < DOCS_MAX_AGE):
                continue
            name = name or docs.repo_name(str(d))
            files, commit, at = docs.dir_source(str(d))
            line = index(name, files, commit, at, memory) if files else ""
            if line:
                lines.append(line)
            done[key] = {"fp": fp, "at": time.time()}
        except (urllib.error.URLError, subprocess.CalledProcessError, OSError, KeyError) as e:
            failures.append(f"{d}: {e}")
    return lines


# ---------------------------------------------------------------- the loop

def run_once() -> bool:
    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    failures: list = []
    lines = [send_transcripts(state, failures)] + send_docs(state, failures)
    STATE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(STATE)
    for line in lines:
        if line:
            log(line)
    for f in failures:
        log("FAILED: " + f)
    if not failures:
        post("/heartbeat", {"sender": "collector"})
    return not failures


def wait_for_server() -> None:
    while True:
        try:
            urllib.request.urlopen(SERVER + "/health", timeout=5)
            return
        except (urllib.error.URLError, OSError):
            time.sleep(3)


def main() -> None:
    if "--once" in sys.argv:
        sys.exit(0 if run_once() else 1)
    wait_for_server()
    log(f"collecting every {INTERVAL} seconds, and when asked")
    last_run = last_request = 0.0
    while True:
        try:
            requested = request("GET", "/sync").get("requested", 0)
        except (urllib.error.URLError, OSError):
            requested = 0
        if requested > last_request or time.time() - last_run >= INTERVAL:
            last_request = max(last_request, requested)
            last_run = time.time()
            try:
                run_once()
            except Exception as e:  # keep collecting; the next pass retries
                log(f"FAILED: {e}")
        time.sleep(5)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
