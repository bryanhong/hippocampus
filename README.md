# hippocampus

<img src="docs/mascot.svg" align="left" width="200" hspace="12" alt="The hippocampus mascot: a hippo in glasses and a scarf, leaning on a database marked with a network symbol">

*Long-term memory plugin for Claude Code, kept on your own computer.*

hippocampus keeps every Claude Code conversation, Claude's memory files
and the docs of the repos you choose, and gives every Claude Code session
two tools to search them: by meaning ("how did we handle retries for the
billing API") and by exact words (an error message, a ticket number).
For longer projects it keeps a plan, and shows it to Claude again after a
conversation is summarized, so the plan isn't lost.

Claude Code deletes conversations after 30 days by default. hippocampus
keeps a compressed copy of every transcript indefinitely, so it never
forgets, unless you tell it to ([forgetting](#forgetting-a-conversation)).

Nothing you store leaves the computer. Each person runs their own copy;
nothing is shared. It's a Mac app you download, or, on a Mac or Linux, a
set of Docker containers.

<br clear="left">

![One computer, three tiers. Claude Code loads the hippocampus plugin (MCP tools including project plans, server instructions, hooks at session start, on each message and at session end) and talks to the server over MCP. The hippocampus app in the menu bar runs the collector, the server on 127.0.0.1 and its own embeddings (llama.cpp: the GPU on Apple silicon, the processor on Intel); the server stores text, embeddings and plans in postgres and whole transcripts in the archive, both in Application Support. The collector reads your files and watches them for changes: ~/.claude, memory folders outside it, and the repo folders you chose. The app goes online only to fetch the model once and check for updates.](docs/mac-app.svg)

## Contents

* [Installing](#installing)
* [What it changes on your computer](#what-it-changes-on-your-computer)
* [Using it](#using-it)
* [Choosing repos](#choosing-repos)
* [Forgetting a conversation](#forgetting-a-conversation)
* [Embeddings](#embeddings)
* [Updating, going back, uninstalling](#updating-going-back-uninstalling)
* [How it works](#how-it-works)
* [Privacy and security](#privacy-and-security)
* [Adding skills](#adding-skills)
* [When something's wrong](#when-somethings-wrong)
* [Code](#code)

## Installing

### The Mac app

You need Claude Code, and a Mac with Apple silicon on macOS 15 or later,
or an Intel Mac on macOS 13.3 or later.

1. From the [latest release](https://github.com/bryanhong/hippocampus/releases/latest),
   download `hippocampus-<version>-apple-silicon.zip` or
   `hippocampus-<version>-intel.zip` for your Mac, unzip it, and move
   `Hippocampus.app` to Applications.
2. Open it. A setup window checks for Claude Code and Apple's Command Line
   Tools (indexing repos uses their `git`; it offers to install them),
   then asks:
   * **Which folders your repos live in.** Claude can index repos in them
     when you ask; you can add none. macOS asks once to let hippocampus
     read a folder like Documents.
   * **Whether Claude may use the everyday tools without asking** (as
     below; default yes).
   * **Whether to start hippocampus when you log in** (default yes).
3. **Set Up** fetches the search model (about 600 MB, or Ollama's copy if
   the Mac has one), starts everything, and sets up the Claude Code plugin.

If the plugin is already installed from another marketplace, setup connects
that copy instead of adding its own. If you add one later, choose **Set Up
Claude Code Again** in Settings to switch to it.

Start a new Claude Code session (or run `/reload-plugins` in an open one)
and the tools are there. hippocampus lives in the menu bar: what's
stored, how much is left to embed and how long that will take, Settings,
and Quit. If a full menu bar hides its icon, open the app again for the
same in a window. The first embedding pass over a long history keeps the
processor busy for a while; searches answer more slowly until it's done.

**Already running hippocampus with Docker?** The setup window moves it
into the app: it stops the Docker server and collector, copies the
database, the archived transcripts and the collector's record of what it
sent (nothing is embedded or sent again), carries over your folders and
choices, and points the plugin at the app. If anything fails, nothing
moves and the Docker copy is started again. The Docker copy is kept,
stopped, until you remove it: the setup window and Settings offer to.

### With Docker

![The same three tiers with Docker: the plugin talks to the server over MCP; Docker runs the collector, the server on 127.0.0.1 and ollama (or the Ollama app); the server stores text, embeddings and plans in postgres and whole transcripts in the archive volume; the collector reads ~/.claude, memory folders outside it and the repo folders you chose through read-only mounts.](docs/overview.svg)

It runs on a Mac or Linux. You need Docker (Docker Desktop on a Mac,
Docker Engine on Linux), running, and Claude Code. Then:

```sh
git clone https://github.com/bryanhong/hippocampus.git
cd hippocampus
./install
```

It asks for:

* **Which folders your repos live in**, such as `~/work`. Repos in them
  (each folder that's a git repo, and each git repo directly inside one)
  can be indexed; you choose which below. You can give none and index
  only conversations and memory.
* **A port** for the server, default 8765.
* **Where embeddings come from**: Docker on the CPU, or, on a Mac with the
  Ollama app running, the app on the GPU. With Docker, **how many CPU
  cores** it may use (default half). See
  [Embeddings](#embeddings).
* **Whether Claude may use the everyday tools without asking**: searching,
  reading past conversations, listing and indexing repos, and reading and
  updating plans (default yes). Yes adds permission rules for them to
  `~/.claude/settings.json`; otherwise Claude Code asks before Claude
  uses them. Removing an indexed repo and closing or deleting a plan
  always ask.
* **Which repos to index**: none for now (the default), some by name, or
  all. Add more any time; see [Choosing repos](#choosing-repos).

It finds Claude's memory on its own: each project's memory folder,
`~/.claude/memory`, and, if your `autoMemoryDirectory` setting points
anywhere else or `~/.claude/memory` is a symlink, that folder too. It
lists them before going ahead. If you change `autoMemoryDirectory` later,
rerun `./install`.

It starts the Docker stack, downloads the embedding model (about
600 MB), installs the Claude Code plugin, and checks every piece: the
server, the token, that web pages are refused, the MCP connection,
embeddings, the plugin, search, one collector run, and that every memory
file is indexed. It ends with "All set" or exactly what failed.

Start a new Claude Code session (or run `/reload-plugins` in an open one)
and the tools are there.

The first run stores every past conversation, newest first, within
minutes: exact-word search covers them right away. Search by meaning fills
in as embeddings finish, newest conversations first, then memory, then
repo docs; `./embedder` shows how far along that is and how long is left.
`./install --check` reruns the checks.

## What it changes on your computer

### The Mac app

| What | Where |
|------|-------|
| The app | Where you put it, usually Applications |
| The database, archived transcripts, the search model, logs, your folders and choices | `~/Library/Application Support/hippocampus` (the model is left out of Time Machine; it can be fetched again) |
| The server's token | Your login keychain, service `hippocampus` |
| `config`: the server's address, for the plugin's hooks | `~/.config/hippocampus` |
| The plugin `hippocampus` and its marketplace entry (a copy in Application Support) | Claude Code, user scope; the token is kept in Claude Code's secure storage |
| If you said yes, permission rules for the everyday tools | `permissions.allow` in `~/.claude/settings.json` |
| If you said yes, a login item | System Settings > General > Login Items |
| The update check setting | The app's preferences |

It only reads `~/.claude` and your repo folders. Postgres listens on a
socket in its own folder, not on the network; the server on 127.0.0.1.

### With Docker

Everything `./install` adds, and `./uninstall` removes:

| What | Where |
|------|-------|
| Four containers: `server`, `postgres`, `ollama` (only when embedding in Docker), `collector` | Docker, project `hippocampus`; they restart with Docker |
| Images: `hippocampus:local` (built here), `pgvector/pgvector`, `ollama/ollama` | Docker |
| Volumes: `pgdata` (the database), `archive` (whole transcripts), `state` (what the collector has sent), `models` (the embedding model) | Docker, named `hippocampus_*` |
| `env`: the token, the database password, the port, your time zone, where embeddings come from, the CPU limit | `~/.config/hippocampus`, mode 600 |
| `repos`, `roots.json`, `memory`, `compose.override.yaml`: the folders repos live in, and memory folders outside `~/.claude` | `~/.config/hippocampus` |
| `config`: the server's address and where this folder is, for the plugin's hooks | `~/.config/hippocampus` |
| Links to `env` (as `.env`) and `compose.override.yaml`, so `docker compose` commands work from this folder | This folder; never committed |
| The list of indexed repos | The database |
| The embedding model, if you chose the Ollama app | The app; `./uninstall` leaves it (`ollama rm embeddinggemma`) |
| The plugin `hippocampus` and its marketplace entry (this folder) | Claude Code, user scope; the token is kept in Claude Code's secure storage |
| If you said yes, permission rules for the everyday tools (`mcp__plugin_hippocampus_hippocampus__search` and so on) | `permissions.allow` in `~/.claude/settings.json` |

The settings live outside this folder, so deleting it or replacing it
with a fresh download loses nothing: run `./install` in the new folder
and it finds them. (Versions before plugin 0.4 kept them in this folder;
`./install` moves them.)

It installs no LaunchAgents, cron jobs, login items or shell profile lines,
and changes no Claude Code settings besides adding the plugin and the
permission rules you agreed to. The collector only reads: `~/.claude` and
the repo folders are mounted read-only.

## Using it

Claude uses the tools on its own when earlier work might matter: the
server's instructions, which Claude Code puts in every session, say when
(you refer to something from before, it's about to ask you why something
is the way it is, you ask what it remembers). Or ask: "search my history for the Postgres upgrade", "what did
we decide about retries in the alpha service".

| Tool | Takes | Returns |
|------|-------|---------|
| `search` | `query`; optional `source` (`conversation`, `doc`, `memory`), `started_in` (part of a folder or repo name), `since`, `until` (`YYYY-MM-DD`), `limit` (default 10, at most 25) | Ranked results, each dated, with where it came from |
| `exchanges` | `session_id` and `ref` from a search result; `before`, `after` | The conversation around that result |
| `list_repos` | nothing | Indexed repos, and the repos that could be |
| `index_repo` | a path inside the repo (Claude passes its working directory) or the repo's folder name | Starts indexing it within a minute |
| `unindex_repo` | the repo's path or folder name | Stops indexing it and deletes its sections |
| `plan_list` | nothing | Active project plans, then recently finished ones |
| `plan_read` | a plan's name; optional `open_first` | The whole plan, then every step's status |
| `plan_write` | `name`, the whole `body`; `title` for a new plan; optional `folders`, `session_id` | Creates or replaces the plan |
| `plan_edit` | `name`, `edits` (each an exact `old` text and its `new` text); optional `session_id` | Changes part of the plan without resending it |
| `plan_use` | `name`, `session_id` | Attaches the session to the plan |
| `plan_close` | `name`, a closing `note` | Marks it finished; it stays searchable |
| `plan_delete` | `name` | Deletes it and its history |

From a terminal (with the Mac app, the token is
`T=$(/Applications/Hippocampus.app/Contents/MacOS/Hippocampus token)`; the
port is 18765):

```sh
T=$(sed -n 's/^TOKEN=//p' .env)
printf 'Authorization: Bearer %s\n' "$T" | curl -s -H @- "localhost:8765/search?q=retry+billing" | python3 -m json.tool
printf 'Authorization: Bearer %s\n' "$T" | curl -s -H @- localhost:8765/status | python3 -m json.tool
```

`/status` shows how much is stored, how much is waiting for embeddings,
memory files per memory folder, and when the collector last finished a run.

### Project plans

For work that spans several sessions, Claude can keep a plan in
hippocampus so it isn't lost as a conversation grows or is summarized.
Claude offers one when you start something with several steps ahead, or
ask for it ("save a plan for this").

* A plan belongs to a named project (`billing-migration`), not a folder:
  a project can span several repos, tickets and dashboards, and the plan
  lists what it touches.
* It's one markdown document. Steps are checklist lines, and the mark is
  the step's status: `[ ]` to do, `[>]` in progress, `[x]` done, `[!]`
  blocked, `[-]` dropped. Every earlier version is kept.
* Claude keeps it matching the work, not only the step marks: when a step
  is added, split or dropped, the approach changes, something unexpected
  or blocking turns up, or you change direction, Claude updates the plan
  before carrying on (small changes with `plan_edit`) and says in one line
  what changed.
* While a session is attached to a plan, the plugin's prompt hook adds one
  line to each of your messages, for Claude only: the plan's name, the
  step in progress and when it was last saved. After five of your messages
  without a save it asks Claude to check the plan against what's happened.
* A session working on a plan is attached to it. The plugin's
  session-start hook then shows the whole plan to that session again when
  it's resumed and right after it's summarized. A new session started in
  one of the plan's folders is offered the plan; any other new session gets
  one line naming the active plans.
* Ask for it ("show me the plan", "what's left on billing-migration") and
  Claude shows the whole plan and the status of every step.
* When the project ends, Claude closes the plan with a note on how it
  ended. Closed plans stay searchable; deleting one is separate, and
  Claude asks first.

Claude Code shows at most 10,000 characters of a hook's output, so a
plan over about 9,000 characters is too long to show in full at session
start: the session gets the status report and is told to read the plan.
Claude warns when a plan gets that long. The design is in
[docs/plans.md](docs/plans.md).

## Choosing repos

Only repos you choose are indexed. Each one adds embedding work, so start
with the ones you work in. Any time:

* **Ask Claude**: "index this repo", "stop indexing the old-api repo",
  "which repos are indexed?". When a session starts in a repo that isn't
  indexed, Claude may offer once; it doesn't index anything without
  asking.
* **In the Mac app:** Settings, Folders with repos, says which folders
  repos can be indexed from. Removing one asks whether to take its
  indexed repos out of the index or keep them searchable (they stop
  updating); either way your files aren't touched.
* **With Docker, from a terminal**, in this folder:

  ```sh
  ./repos                      # indexed, and what could be
  ./repos add ~/work/billing   # a path inside the repo, or its folder name
  ./repos add --all
  ./repos remove billing       # also deletes its stored sections
  ```

A repo has to be inside a folder you gave; nothing else is read. To add a
folder: in the Mac app, Settings; with Docker, rerun `./install` and
answer no to "Keep these settings?".

## Forgetting a conversation

To take a conversation out of hippocampus (a test session, or one where
something sensitive was pasted):

**In the Mac app:** Settings, Forget a Conversation. It lists your
conversations, newest first, with the first thing you typed and where;
search by what you typed, the folder or a session ID. Forget asks first,
and can also move the transcript to the Trash (off by default: Claude Code
can't resume it afterwards).

**With Docker**, in this folder:

```sh
./forget                     # list what's been forgotten
./forget SESSION_ID ...      # by session ID
./forget ~/.claude/projects/-Users-me-scratch   # every conversation in a folder
```

A session's ID is in Claude Code's `/status`, in search results, and is
the transcript's file name in `~/.claude/projects/<folder>/`. `./forget`
shows each conversation's folder and first message and asks first. It
deletes the conversation's exchanges and its archived transcript, and
records the session ID so the collector never stores it again, even though
the transcript is still in `~/.claude/projects`. Then it offers to delete
the transcripts there too (Claude Code can't resume them afterwards).

Claude can't do this: there's deliberately no tool for it. The session's
ID stays in the list of forgotten sessions; nothing else of it is kept.

## Embeddings

Embeddings are what make search by meaning work.

The model is Google's EmbeddingGemma, which is provided under and subject
to the [Gemma Terms of Use](https://ai.google.dev/gemma/terms), including
its [Prohibited Use Policy](https://ai.google.dev/gemma/prohibited_use_policy).
It's downloaded from Ollama's registry (by Docker, the Ollama app, or the
Mac app, which keeps a copy of the terms next to it); hippocampus doesn't
distribute it.

**The Mac app** embeds itself, with llama.cpp: on the GPU on Apple
silicon, on the processor on Intel Macs. Nothing to choose. It runs the
same pinned model build as Ollama, so its embeddings match Ollama's and a
Docker install moved into it keeps the ones it has.

**With Docker**, they come from Docker or the Ollama app. Your stored data
stays in the same place either way; only where the server sends embedding
work changes.

* **Docker** (the default): nothing else to install, but Docker on a Mac
  can't use the GPU. Measured on an M4: about one 150-word passage a
  second. Day to day that's a minute or two of work; the first pass over a
  long history or many repos takes hours. It's limited to the cores you
  chose, so the computer stays usable.
* **The Ollama app** (Mac): uses the GPU, much faster. It has to be
  running.

A good pattern: the app for the first big pass, then back to Docker.

```sh
./embedder              # which, how many parts are waiting, minutes left
./embedder app          # switch to the Ollama app (pulls the model into it if needed)
./embedder docker 4     # back to Docker, on 4 cores
```

**The model is pinned.** Embeddings are only comparable when they come
from the same build of the model: a different build places text
differently, and comparing across builds ranks results close to at random,
without any error. So this repo pins `embeddinggemma:300m` to one build
(its digest, in `lib/common.sh`), every pull into Docker or the app is
checked against it, and the server only embeds with that build. The app
and Docker run the same build, so switching between them changes nothing
stored.

**Moving the pin re-embeds on its own.** When an update moves the pin (a
deliberate commit), `./install` pulls the new build, and the server clears
the embeddings made with the old one and makes them again in the
background, newest conversations first. Exact-word search covers
everything meanwhile, and search by meaning covers what's been redone. If
Ollama's tag has moved past the pinned build, it can't be downloaded any
more; installs that already have it keep working, and a new install stops
and says so until the pin is updated.

## Updating, going back, uninstalling

### The Mac app

**Updating:** the app checks GitHub for a newer release once a day (turn
it off in Settings); the menu then offers it. Quit hippocampus, replace
the app with the new one, and open it. Your data and settings stay in
Application Support.

**Uninstalling:**

1. Quit hippocampus from its menu, and turn off Start at Login in
   Settings first if it's on.
2. Delete the app, and `~/Library/Application Support/hippocampus` (your
   stored data; back it up first if you might want it).
3. In Terminal: `claude plugin uninstall hippocampus@hippocampus`,
   `claude plugin marketplace remove hippocampus`, and
   `rm ~/.config/hippocampus/config`. If you installed the plugin from
   another marketplace, `claude plugin list` shows its name to use in the
   first command, and the second isn't needed.
4. The token: in Keychain Access, delete the `hippocampus` item, or
   `security delete-generic-password -s hippocampus -a hippocampus`.
5. The permission rules, if you allowed them: the entries starting
   `mcp__plugin_hippocampus_hippocampus__` in `~/.claude/settings.json`.

### With Docker

**Updating:** `git pull`, then `./install`. It keeps your settings (say
yes to "Keep these settings?"), rebuilds, and updates the plugin. If the
update moved the model pin, everything is re-embedded in the background.
A fresh download in place of this folder works the same way: the settings
are in `~/.config/hippocampus`, so run `./install` in the new folder.

**Changing the repo folders, port, embedder or cores:** `./install`, and
answer no to "Keep these settings?".

**Going back to an earlier version:** save the database first, in case
the older code doesn't understand something newer, then check out the
version and reinstall:

```sh
docker compose exec -T postgres pg_dump -U hippocampus -Fc hippocampus >hippocampus-$(date +%F).dump
git log --oneline            # or git tag, for released versions
git checkout <version>
./install
```

A version before plugin 0.4 keeps its settings in this folder; the link
`.env` lets it read them, but its install replaces the link with a file.
Coming back to a newer version, `./install` then finds settings in both
places and asks you to keep one.

To restore a dump: `docker compose exec -T postgres pg_restore -U hippocampus -d hippocampus --clean <hippocampus-DATE.dump`.

**Uninstalling:** `./uninstall`. It removes everything in the table
above. It asks whether to delete your stored data too; the default keeps
it (the Docker volumes, plus `env` and `repos` in `~/.config/hippocampus`, which a reinstall needs
to open it; the list of indexed repos is in the database). Deleting it offers a database dump first and needs you to
type `delete`. It ends by checking nothing is left. Then delete this
folder.

## How it works

**The collector** runs every 5 minutes, and within seconds when a Claude
Code session ends (the plugin's session-end hook asks it to); in the Mac
app also within seconds of a transcript or memory file changing. Each
run:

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
* sends each indexed repo whose last commit changed (and each once a day):
  every Markdown file split by heading, every `docs/*.html` split by
  section, then deletes that repo's sections that no longer exist.

**The server** redacts anything that looks like a credential (private
keys, common token formats, `password=...`), splits long text into
overlapping parts and stores them in Postgres, then answers. A background
job embeds what's waiting with `embeddinggemma` through Ollama:
conversations first, then memory, then repo docs, newest first. Sending
the same thing again is cheap: unchanged text is skipped without
re-embedding. If Ollama is down, text is stored anyway and embedded later.
In the Mac app the embeddings come from the app itself, which answers the
same requests Ollama does.

**Search** runs a vector search (by meaning) and a word search (each word
weighted by how rare it is) and merges the two rankings, so a result that
ranks well on either comes back. One result per item, at most 25.


## Privacy and security

What's read, kept and sent, in short: [PRIVACY.md](PRIVACY.md).

* The server listens only on `127.0.0.1`: nothing else on the network can
  reach it. In the Mac app, Postgres has no network port at all, only a
  socket in its own folder.
* The Mac app goes online for two things: fetching the search model once
  (from Ollama's registry, checked against the pinned build) and, once a
  day, asking GitHub for the latest release (Settings turns that off).
  Nothing you've stored is sent anywhere.
* Every request except `/health`, `/sync` and `/repos/check` (whether
  one given repo is indexed, for the session-start hook) needs the token, which
  `./install` or the Mac app generates and hands to the plugin. You never
  type or see it. The Mac app keeps it in your login keychain.
  The session-start and prompt hooks send it too, to fetch the session's
  plan.
* Requests from web pages are refused (any `Origin` header, or a `Host`
  that isn't `localhost`), so a malicious page in your browser can't read
  your history through `localhost`, even with DNS rebinding.
* Redaction is a filter, not a guarantee. Treat the database and the
  archive as being as sensitive as the transcripts themselves; the archive
  keeps tool output. Both live on your disk (Docker volumes, or the Mac
  app's Application Support folder), so keep disk encryption (FileVault,
  LUKS) on.
* A program already running as you can read `~/.claude` directly; nothing
  here changes that.
* To remove a conversation, [forget it](#forgetting-a-conversation).
  Deleting the transcript from `~/.claude` isn't enough: hippocampus keeps
  its own copy.

## Adding skills

The plugin ships skills from `plugin/skills/`, one folder each. See
[plugin/skills/README.md](plugin/skills/README.md). Bump the version in
`plugin/.claude-plugin/plugin.json` and rerun `./install` to update the
installed plugin.

## When something's wrong

**The Mac app:** its menu says what it's doing, and Open Logs shows the
server's, collector's and Postgres's logs.

| Symptom | Cause |
|---------|-------|
| The icon isn't in the menu bar | A full menu bar hides it. Open the app again for the same in a window; System Settings > Menu Bar may list it |
| A session says "hippocampus isn't answering" | The app isn't running: open it (Start at Login in Settings keeps it running) |
| The setup window says Docker isn't running | It found a Docker install to move in. Open Docker Desktop, then Check Again |
| The computer is busy, searches are slow | The first embedding pass; the menu shows how long is left |
| Claude Code doesn't show hippocampus's tools | Start a new session or run `/reload-plugins`; if that doesn't help, Settings, Set Up Claude Code Again |

**With Docker:** run `./install --check` first.

| Symptom | Cause |
|---------|-------|
| A session says "hippocampus isn't answering" | Docker isn't running. Start it; the containers come back on their own |
| Claude only searches when told to | The server's instructions aren't reaching it: `./install --check` tests for them; rerun `./install` to rebuild the server. `/mcp` in Claude should show `hippocampus` connected |
| The search tool isn't in Claude Code | The plugin loads at session start: start a new session or run `/reload-plugins`. `claude plugin list` should show `hippocampus` |
| The computer is slow, fans running | The first embedding pass. `./embedder` shows minutes left; `./embedder docker 2` uses fewer cores, `./embedder app` uses the GPU. Fewer indexed repos means less work: `./repos remove` |
| Results have a note saying embeddings are unavailable | Run `./embedder`: Ollama isn't up, the model isn't pulled, or it has a build other than the pinned one, and it says which. For the last, pull it again: `ollama pull embeddinggemma:300m` (the app) or rerun `./install` (Docker) |
| A recent conversation isn't found | The collector runs every 5 minutes: `docker compose logs collector` shows each run |
| A memory folder isn't indexed | It's outside `~/.claude` and was added or moved after install: rerun `./install`, which finds it and checks it |
| A repo isn't indexed | `./repos` shows the list. It has to be a git repo with at least one commit, inside a folder you gave at install. Uncommitted changes aren't indexed |
| `./install` says the port is in use | Pick another; rerunning keeps everything else |
| `./install` says hippocampus is already installed but its settings are missing | `~/.config/hippocampus/env` was deleted, or a version before 0.4 kept it in a folder that was deleted or replaced. Answer yes: it takes the token and database password from the old containers and keeps your data |
| Claude Code asks before every hippocampus tool | You said no to allowing them, or the rules were removed from `~/.claude/settings.json`. Rerun `./install` and answer no to "Keep these settings?" to be asked again; `./install --check` says whether the rules are there |

Logs: `docker compose logs -f collector` (what was sent), `docker compose
logs server` (requests, refusals, embedding errors).

## Code

| Path | What it is |
|------|------------|
| `install`, `uninstall` | Set up, update, remove |
| `repos`, `embedder`, `forget` | Which repos are indexed; where embeddings come from; forgetting conversations |
| `lib/common.sh` | Shared by those five |
| `compose.yaml`, `Dockerfile` | The four containers; images pinned by digest |
| `src/hippocampus/server.py` | HTTP routes for the collector, MCP tools for Claude Code |
| `src/hippocampus/collector.py` | Reads `~/.claude` and the indexed repos, sends what changed |
| `src/hippocampus/repos.py` | Which repos can be indexed, and finding one from a path or name |
| `src/hippocampus/docs.py` | Splits Markdown and HTML into sections |
| `src/hippocampus/plans.py` | Project plans: step marks, edits, the status report, what the session-start and prompt hooks show |
| `src/hippocampus/db.py` | Postgres schema, storing, search, plans |
| `src/hippocampus/text.py` | Redaction and splitting long text |
| `src/hippocampus/auth.py` | Token, `Host` and `Origin` checks |
| `plugin/` | The Claude Code plugin: MCP server, hooks, skills |
| `macos/app/` | The Mac app (Swift): menu bar, setup, Settings, running everything, embeddings (llama.cpp), the model download, moving a Docker install |
| `macos/postgres/build`, `macos/python/build`, `macos/bundle` | Build the bundled Postgres + pgvector and Python, then the app, signed (`--notarize` to notarize); `ARCH=x86_64` for the Intel build |
| `macos/release` | Both builds, notarized and zipped for a release |
| `macos/test-ui.swift`, `macos/test-move` | Drive the built app's windows through accessibility, and move a throwaway Docker install into it |
| `macos/icons/` | The app and menu-bar icons |
| `.claude-plugin/marketplace.json` | Makes this folder installable as a plugin source |

Dependencies are locked in `uv.lock`; `requirements.txt` is its export
(`uv export --frozen --no-hashes --no-dev --no-emit-project -o requirements.txt`).

## License

Apache License 2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE).
