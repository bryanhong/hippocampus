# hippocampus

A searchable memory for Claude Code that runs entirely on your own
computer. It keeps every Claude Code conversation, Claude's memory files
and the docs of the repos you choose, and gives every Claude Code session
two tools to search them: by meaning ("how did we handle retries for the
billing API") and by exact words (an error message, a ticket number).

Claude Code deletes conversations after 30 days by default; hippocampus
also keeps a compressed copy of each whole transcript, so they aren't lost.

Nothing leaves the computer. Each person runs their own copy; nothing is
shared.

![One computer: Claude Code loads the hippocampus plugin (MCP tools, a skill, a session-start check, a session-end nudge). Docker runs the server on 127.0.0.1, postgres, ollama for embeddings, and a collector that reads ~/.claude and the chosen repo folders read-only and sends them to the server.](docs/overview.svg)

## Contents

* [Installing](#installing)
* [What it changes on your computer](#what-it-changes-on-your-computer)
* [Using it](#using-it)
* [Updating, going back, uninstalling](#updating-going-back-uninstalling)
* [How it works](#how-it-works)
* [Privacy and security](#privacy-and-security)
* [Adding skills](#adding-skills)
* [When something's wrong](#when-somethings-wrong)
* [Code](#code)

## Installing

It runs on a Mac or Linux. You need Docker (Docker Desktop on a Mac,
Docker Engine on Linux), running, and Claude Code. Then:

```sh
git clone https://github.com/bryanhong/hippocampus.git
cd hippocampus
./install
```

It asks for:

* **Which folders hold your repos.** For each folder you give: if it's a
  git repo, it's indexed; otherwise each git repo directly inside it is.
  Only Markdown files and `docs/*.html` are read, at each repo's last
  commit. You can give none and index only conversations and memory.
* **A port** for the server, default 8765.

It finds Claude's memory on its own: each project's memory folder,
`~/.claude/memory`, and, if your `autoMemoryDirectory` setting points
anywhere else or `~/.claude/memory` is a symlink, that folder too. It
lists them before going ahead. If you change `autoMemoryDirectory` later,
rerun `./install`.

Then it starts the Docker stack, downloads the embedding model (about
600 MB), installs the Claude Code plugin, and checks every piece: the
server, the token, that web pages are refused, the MCP connection, the
model, the plugin, search, one collector run, and that every memory file
is indexed. It ends with "All set" or exactly what failed.

Start a new Claude Code session (or run `/reload-plugins` in an open one)
and the tools are there.

The first run sends every past conversation and repo. Exact-word search
works right away; search by meaning fills in as embeddings finish, which
on the CPU can take a while for a long history. `./install --check` reruns
the checks.

## What it changes on your computer

Everything `./install` adds, and `./uninstall` removes:

| What | Where |
|------|-------|
| Four containers: `server`, `postgres`, `ollama`, `collector` | Docker, project `hippocampus`; they restart with Docker |
| Images: `hippocampus:local` (built here), `pgvector/pgvector`, `ollama/ollama` | Docker |
| Volumes: `pgdata` (the database), `archive` (whole transcripts), `state` (what the collector has sent), `models` (the embedding model) | Docker, named `hippocampus_*` |
| `.env`: the token, the database password, the port, your time zone | This folder, mode 600; never committed |
| `.repos`, `.memory`, `compose.override.yaml`: the repo folders you chose and memory folders outside `~/.claude` | This folder; never committed |
| The plugin's address and where this folder is, for its hooks | `~/.config/hippocampus/config` |
| The plugin `hippocampus` and its marketplace entry (this folder) | Claude Code, user scope; the token is kept in Claude Code's secure storage |

It installs no LaunchAgents, cron jobs, login items or shell profile lines,
and changes no Claude Code settings besides adding the plugin. The
collector only reads: `~/.claude` and the repo folders are mounted
read-only.

## Using it

Claude uses the tools on its own when it helps (the plugin's skill tells
it when), or ask: "search my history for the Postgres upgrade", "what did
we decide about retries in the alpha service".

| Tool | Takes | Returns |
|------|-------|---------|
| `search` | `query`; optional `source` (`conversation`, `doc`, `memory`), `started_in` (part of a folder or repo name), `since`, `until` (`YYYY-MM-DD`), `limit` (default 10, at most 25) | Ranked results, each dated, with where it came from |
| `exchanges` | `session_id` and `ref` from a search result; `before`, `after` | The conversation around that result |

From a terminal:

```sh
T=$(sed -n 's/^TOKEN=//p' .env)
printf 'Authorization: Bearer %s\n' "$T" | curl -s -H @- "localhost:8765/search?q=retry+billing" | python3 -m json.tool
printf 'Authorization: Bearer %s\n' "$T" | curl -s -H @- localhost:8765/status | python3 -m json.tool
```

`/status` shows how much is stored, how much is waiting for embeddings,
memory files per memory folder, and when the collector last finished a run.

## Updating, going back, uninstalling

**Updating:** `git pull`, then `./install`. It keeps your settings (say
yes to "Keep these settings?"), rebuilds, and updates the plugin.

**Changing the repo folders or port:** `./install`, and answer no to
"Keep these settings?".

**Going back to an earlier version:** save the database first, in case
the older code doesn't understand something newer, then check out the
version and reinstall:

```sh
docker compose exec -T postgres pg_dump -U hippocampus -Fc hippocampus >hippocampus-$(date +%F).dump
git log --oneline            # or git tag, for released versions
git checkout <version>
./install
```

To restore a dump: `docker compose exec -T postgres pg_restore -U hippocampus -d hippocampus --clean <hippocampus-DATE.dump`.

**Uninstalling:** `./uninstall`. It removes everything in the table
above. It asks whether to delete your stored data too; the default keeps
it (the Docker volumes, plus `.env` and `.repos`, which a reinstall needs
to open it). Deleting it offers a database dump first and needs you to
type `delete`. It ends by checking nothing is left. Then delete this
folder.

## How it works

**The collector** runs every 5 minutes, and within seconds when a Claude
Code session ends (the plugin's session-end hook asks it to). Each run:

* reads the transcripts in `~/.claude/projects` that changed, and sends
  each exchange: your message plus the text of Claude's replies, without
  tool calls or tool output (which is where most secrets and noise are).
  Subagent transcripts and compaction summaries are skipped.
* sends each whole transcript, compressed, to the archive once it's been
  quiet for 10 minutes (or every 6 hours while it's still growing).
* sends memory: one item per file in each project's memory folder, in
  `~/.claude/memory`, and in a memory folder outside `~/.claude` that
  install found (`MEMORY.md`, the index, is left out). A deleted memory
  file is removed from the index.
* sends each repo whose last commit changed (and every repo once a day):
  every Markdown file split by heading, every `docs/*.html` split by
  section, then deletes that repo's sections that no longer exist.

**The server** redacts anything that looks like a credential (private
keys, common token formats, `password=...`), splits long text into
overlapping parts, stores them in Postgres, and embeds them with
`embeddinggemma` through Ollama. Sending the same thing again is cheap:
unchanged text is skipped without re-embedding. If Ollama is down, text is
stored anyway and embedded later.

**Search** runs a vector search (by meaning) and a word search (each word
weighted by how rare it is) and merges the two rankings, so a result that
ranks well on either comes back. One result per item, at most 25.

**Embeddings run on the CPU.** Docker on a Mac can't use the GPU, and the
model is small (about 300 million parameters), so day to day it isn't
noticeable. Only the first pass over a long history takes time. To use an
Ollama you already run instead, set `OLLAMA_URL` in `.env` (from a
container, the Mac itself is `http://host.docker.internal:11434`) and
rerun `./install`.

## Privacy and security

* The server listens only on `127.0.0.1`: nothing else on the network can
  reach it.
* Every request except `/health` and `/sync` needs the token, which
  `./install` generates and hands to the plugin. You never type or see it.
* Requests from web pages are refused (any `Origin` header, or a `Host`
  that isn't `localhost`), so a malicious page in your browser can't read
  your history through `localhost`, even with DNS rebinding.
* Redaction is a filter, not a guarantee. Treat the database and the
  archive as being as sensitive as the transcripts themselves; the archive
  keeps tool output. Both live in Docker volumes on your disk, so keep disk
  encryption (FileVault, LUKS) on.
* A program already running as you can read `~/.claude` directly; nothing
  here changes that.

## Adding skills

The plugin ships skills from `plugin/skills/`, one folder each. See
[plugin/skills/README.md](plugin/skills/README.md). Bump the version in
`plugin/.claude-plugin/plugin.json` and rerun `./install` to update the
installed plugin.

## When something's wrong

Run `./install --check` first.

| Symptom | Cause |
|---------|-------|
| A session says "hippocampus isn't answering" | Docker isn't running. Start it; the containers come back on their own |
| The search tool isn't in Claude Code | The plugin loads at session start: start a new session or run `/reload-plugins`. `claude plugin list` should show `hippocampus` |
| Results have a note saying embeddings are unavailable | Ollama isn't up or the model isn't pulled: `docker compose logs ollama`, then rerun `./install` |
| A recent conversation isn't found | The collector runs every 5 minutes: `docker compose logs collector` shows each run |
| A memory folder isn't indexed | It's outside `~/.claude` and was added or moved after install: rerun `./install`, which finds it and checks it |
| A repo isn't indexed | It has to be a git repo with at least one commit, in a folder you gave or directly inside one. Uncommitted changes aren't indexed |
| `./install` says the port is in use | Pick another; rerunning keeps everything else |

Logs: `docker compose logs -f collector` (what was sent), `docker compose
logs server` (requests, refusals, embedding errors).

## Code

| Path | What it is |
|------|------------|
| `install`, `uninstall` | The only commands you need |
| `compose.yaml`, `Dockerfile` | The four containers; images pinned by digest |
| `src/hippocampus/server.py` | HTTP routes for the collector, MCP tools for Claude Code |
| `src/hippocampus/collector.py` | Reads `~/.claude` and the repos, sends what changed |
| `src/hippocampus/docs.py` | Splits Markdown and HTML into sections |
| `src/hippocampus/db.py` | Postgres schema, storing, search |
| `src/hippocampus/text.py` | Redaction and splitting long text |
| `src/hippocampus/auth.py` | Token, `Host` and `Origin` checks |
| `plugin/` | The Claude Code plugin: MCP server, hooks, skills |
| `.claude-plugin/marketplace.json` | Makes this folder installable as a plugin source |

Dependencies are locked in `uv.lock`; `requirements.txt` is its export
(`uv export --frozen --no-hashes --no-dev --no-emit-project -o requirements.txt`).
