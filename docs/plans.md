# Project plans: design

Status: built (plugin 0.3.0). The README's "Project plans" section is the
user-facing description; this is the design and why.

## The problem

On a large project, the plan is worked out early in a conversation. As the
conversation grows, Claude pays less attention to it, and when Claude Code
summarizes the conversation to make room, the plan survives only as a
summary. A plan saved to a file helps only if Claude remembers to open the
file again, which is the habit that fails in a long session.

hippocampus can keep the plan and put it back in front of Claude whenever
a session starts, resumes or is summarized.

## Decisions

* **A project is a name, not a folder.** A project can span several repos
  and things outside the computer altogether (tickets, wiki pages,
  dashboards). Its plan says what it touches; hippocampus doesn't map it to
  one place.
* **One plan per project**, and any number of projects active at once.
* **The whole plan is injected**, not just the open steps. Claude needs the
  whole project in view, including what's done and why, to make good
  decisions about what's left.
* **Finished plans are kept, not deleted.** Closing a plan stops it being
  injected, and it stays searchable like any other history. A plan with its
  decisions is the record of why the project went the way it did. A
  separate delete exists for when that's not wanted.
* **Stored in the existing Postgres**, as new tables, not a second
  database. A second database would add connections and migrations and
  isolate nothing that needs isolating.

## Data

```sql
CREATE TABLE IF NOT EXISTS plans (
  id          bigserial PRIMARY KEY,
  name        text NOT NULL,          -- short, e.g. "billing-migration"
  title       text NOT NULL,
  body        text NOT NULL,          -- markdown: goal, scope, steps, decisions
  status      text NOT NULL DEFAULT 'active',   -- active | done
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  closed_at   timestamptz
);
-- One active plan per name; a name can be reused after its plan is done.
CREATE UNIQUE INDEX IF NOT EXISTS plans_active ON plans (name) WHERE status = 'active';

-- Folders whose sessions are probably about this project. Optional hints
-- for new sessions, not the project's boundary.
CREATE TABLE IF NOT EXISTS plan_folders (
  plan_id  bigint NOT NULL REFERENCES plans ON DELETE CASCADE,
  path     text NOT NULL,
  PRIMARY KEY (plan_id, path)
);

-- Which plan a session is working on.
CREATE TABLE IF NOT EXISTS plan_sessions (
  session_id  text PRIMARY KEY,
  plan_id     bigint NOT NULL REFERENCES plans ON DELETE CASCADE,
  since       timestamptz NOT NULL DEFAULT now()
);

-- Every earlier body, so a bad rewrite can be undone and the plan's
-- history can be read back.
CREATE TABLE IF NOT EXISTS plan_versions (
  plan_id  bigint NOT NULL REFERENCES plans ON DELETE CASCADE,
  saved_at timestamptz NOT NULL DEFAULT now(),
  body     text NOT NULL
);
```

The plan is one markdown document, not a table of steps. Claude reads and
writes markdown well and the person can read it as is. Steps are checklist
lines, and the mark carries the step's status:

| Mark | Status |
|---|---|
| `- [ ]` | to do |
| `- [>]` | in progress |
| `- [x]` | done |
| `- [!]` | blocked; the line says on what |
| `- [-]` | dropped; the line says why |

The server parses these marks on every save, so it can report status
without trusting Claude to count, and `plan_write` refuses a body with no
steps or an unknown mark. Steps can be nested under headings for phases;
the status report keeps the headings. The body
has a "Touches" section listing the repos, tickets, pages and dashboards
involved, as paths and links. hippocampus stores them as text; it doesn't
read Jira or anything else outside the computer.

The plan is also stored as a chunk with source `plan`, so search finds it
alongside conversations and docs, and it gets embedded like everything else.
Each save replaces that chunk.

## MCP tools

| Tool | What it does |
|---|---|
| `plan_list()` | Active plans (name, title, last updated), then recently finished ones |
| `plan_read(name)` | The whole plan, active or finished, followed by a status report: each step with its status under its phase heading, and counts per status |
| `plan_write(name, title, body, folders?)` | Creates the plan, or replaces its body (the old body goes to `plan_versions`); `folders` sets the hints |
| `plan_use(name, session_id)` | Says this session is working on that plan, so it's injected from now on |
| `plan_close(name, note)` | Marks it done, appends the note (how it ended) and stops injection |
| `plan_delete(name)` | Deletes the plan and its history; Claude asks first |

`plan_write` on a new plan also calls `plan_use` for the session. Claude
learns its session ID from the hook's injected text (below), since the
server can't see it.

A replace instead of small edit operations keeps the tool simple, and
`plan_versions` covers mistakes. If plans grow large enough that rewriting
the whole body is slow or error-prone, a section edit can come later.

## Asking for the plan

The person asks in their own words ("show me the plan", "where are we on
billing-migration", "what's left"). Claude calls `plan_read` and prints the
whole plan as stored, then the status report, without summarizing or
reordering either. Asked only for what's left, it still shows the status
report in full, with open steps first. Claude shows the plan from the
server, not from its own context, since the copy in context may be older
than the last save.

## What Claude is told

Like the search tools, the plan tools must not depend on a CLAUDE.md line
or a skill to be used. Two places carry it, and both reach every session
where the server is connected.

**Server instructions** (`INSTRUCTIONS` in `server.py`) gain this
paragraph:

```
It also keeps project plans: one markdown plan per named project, which
can span several repos and outside systems. When the user starts work with
several steps or sessions ahead, offer to save a plan (plan_write). While
working on a plan, mark a step in progress when you start it and done when
it's finished, and record decisions and changes of course in the plan as
they happen, in the same turn. When the user asks for the plan or how it's
going, call plan_read and show the whole plan and its status report as
returned, not a summary. If a session-start message names a plan that may
match this work, ask before attaching to it (plan_use). Close a plan
(plan_close) when the user says the project is finished, and ask before
deleting one.
```

**Tool descriptions** (each tool's docstring, which MCP sends with the
tool list), so each tool says when to use it, not only what it does:

* `plan_list`: List the user's project plans: active ones, then recently
  finished. Use when the user mentions a project by name, asks what's in
  progress, or before creating a plan, to avoid a duplicate.
* `plan_read`: Return a project plan in full with a status report for
  every step. Use when the user asks for the plan, its status or what's
  left, and print the result whole; and before changing a plan, since the
  copy in your context may be stale.
* `plan_write`: Create or replace a project's plan (markdown; steps are
  checklist lines marked `[ ]` to do, `[>]` in progress, `[x]` done, `[!]`
  blocked, `[-]` dropped). Send the whole body each time. Use it whenever a
  step changes status or a decision is made, so the saved plan is never
  behind the work.
* `plan_use`: Attach this session to a plan, so it's shown again after
  the conversation is summarized or resumed. Use when the user confirms the
  session is about that project.
* `plan_close`: Mark a plan finished, with a note on how it ended. It
  stays searchable. Use only when the user says the project is done.
* `plan_delete`: Delete a plan and its history permanently. Use only when
  the user asks for that, and confirm first.

**Install check.** `install`'s health check already requires the MCP
handshake to carry the server instructions; it will also check they
mention plans and that the tool list includes the six plan tools.

## Getting the plan back into context

The plugin's session-start hook already runs when a session starts. Claude
Code also runs session-start hooks when a session is resumed, after
`/clear` and right after a conversation is summarized. The hook gets the
session's ID and folder on stdin and asks the server what to show:

1. **The session is attached to a plan** (resumed, or summarized
   mid-project): print the whole plan, headed with its name and a line
   saying to keep it current with `plan_write`.
2. **Otherwise, a plan lists this folder** as a hint: print a short line
   naming the plan and asking whether this session is about it. Claude
   asks the person, then calls `plan_use` and reads it. Printing a whole
   plan into a session that's about something else would waste context
   and mislead.
3. **Otherwise, plans are active:** one line listing their names, so
   Claude can offer one if the conversation turns to it.
4. **No active plans:** one line with the session ID, so a plan created
   later in the session can be attached.

Every case includes the session ID for `plan_use` and `plan_write`.

## Security

The open endpoints (`/health`, `/sync`, `/repos/check`) reveal almost
nothing, which is why hooks can call them without the token. A plan is
real content, so its endpoint needs the token. The hook reads it from the
plugin's own settings (see below), or failing that from the `.env` in the
hippocampus folder (named by `DIR` in the plugin config, the same user's
file, mode 600), and sends it as a header on stdin to curl, never on a
command line.

## Checked before building

Tested on Claude Code 2.1.326, 1 December 2026.

* **A hook can inject 10,000 characters.** Claude Code caps a hook's
  stdout (and each JSON context field) at 10,000 characters. Above that it
  saves the output to a file and gives Claude only the path and the first
  2,000 characters, without telling Claude to read the file. A test hook
  printing 9,900 characters arrived whole; at 12,000, Claude got a file
  path. So:
  * The injected text (header, plan and status report) must stay under
    10,000 characters, about 1,500 words.
  * `plan_write` saves a plan of any length, but its reply warns once the
    body passes about 8,000 characters, suggesting moving finished detail
    out or splitting the project.
  * When a plan is too long to inject, the hook prints, first, a line
    telling Claude to call `plan_read` now, then the status report. Both
    fit in the 2,000 characters Claude sees, so the full plan is one call
    away.
* **The hook runs after a summary, with the same session ID.** A test
  session saw session-start with source `startup`, then `compact` after
  `/compact`, then `resume` when resumed, all with one session ID. So a
  session attached to a plan gets it back after a summary. `/clear` wasn't
  tested (it can't run in non-interactive mode); it probably starts a new
  ID, which falls back to the folder hint.
* **Hooks can read the plugin's settings.** The hooks docs say a
  shell-form plugin hook gets each setting as `CLAUDE_PLUGIN_OPTION_<KEY>`,
  so the hook reads the token from `CLAUDE_PLUGIN_OPTION_TOKEN` and doesn't
  need `.env`. Not yet confirmed for a setting marked sensitive, as the
  token is; test that in the isolated install, and keep reading `.env` as
  the fallback.

## Also changes

* `uninstall`'s purge drops the new tables.
* README: a short "Plans" section under "Using it", and the diagram gains
  the plan tools and the hook's new job.
* Tests run in an isolated copy (`COMPOSE_PROJECT_NAME=hippotest`).
