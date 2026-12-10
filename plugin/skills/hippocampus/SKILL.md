---
name: hippocampus
description: Search past Claude Code conversations, memory and repo docs with the hippocampus MCP tools, and keep project plans there. Use before asking the user why something is the way it is, whether a problem was solved before, what was decided about a project, or where a past discussion happened. Also use when the user asks to "search my history", "what did we do about X", or "find the conversation where".
---

# Searching past work

The `hippocampus` MCP server holds every Claude Code conversation on this
computer (the user's messages and Claude's text replies, without tool
output), Claude's memory files, and the Markdown and `docs/*.html` files of
the repos the user chose to index. It runs locally; nothing leaves the
computer.

## When to search

- Before asking the user why something is built the way it is, or whether
  something was tried before.
- When the user refers to earlier work ("like we did last week", "the fix
  for the login bug").
- When starting work in a repo, to find decisions that aren't in its docs.

## How

1. `search` with plain words or exact terms. Exact strings (error
   messages, ticket numbers, function names) match well; so do
   descriptions in other words.
   - `source`: `conversation`, `doc` or `memory` to narrow it.
   - `started_in`: part of a folder or repo name, for one project.
   - `since` / `until`: `YYYY-MM-DD`.
2. For a conversation result, call `exchanges` with its `session_id` and
   `ref` to read what came before and after.

## Which repos are indexed

Only repos the user chose are indexed: conversations and memory always
are, repo docs only for listed repos.

- `list_repos` shows indexed repos, and the repos that could be.
- `index_repo` adds one: pass the current working directory or the
  repo's folder name. Ask the user first; offer it once when they work in
  a repo that isn't indexed, and don't push. It's indexed within a minute.
- `unindex_repo` removes one and deletes its stored sections; ask first.
- A repo outside the folders chosen at setup can't be added from here:
  tell the user to add its parent folder (in the hippocampus Mac app,
  Settings > Folders; with the Docker install, rerun `./install` in the
  hippocampus folder).

## Weighing results

- Every result is dated. A newer repo file or the code itself wins over an
  older conversation; decisions get reversed.
- Say where an answer came from ("in a conversation on 3 March...") so the
  user can judge it.
- A result with a `note` saying embeddings are unavailable means only exact
  words matched; try other wordings.

## Project plans

For work with several steps or sessions ahead, keep a plan with the
`plan_*` tools: one markdown plan per named project (a project can span
several repos and outside systems; list them in the plan).

- Steps are checklist lines; the mark is the status: `[ ]` to do, `[>]`
  in progress, `[x]` done, `[!]` blocked, `[-]` dropped.
- `plan_write` creates a plan or rewrites it whole. Pass the `session_id`
  from the hippocampus session-start message, so the plan is shown again
  after a summary.
- `plan_edit` swaps exact pieces of the plan's text, for small changes: a
  step's mark, a step added or reworded, a decision noted.
- Keep the saved plan matching what's actually happening. Work rarely
  goes as planned, so update it before carrying on, not at the end,
  whenever a step is added, split, reordered or dropped; the approach for a
  step changes; you hit a blocker or something the plan didn't expect; you
  learn something that changes later steps; or the user changes direction.
  Tell the user in one line what changed.
- While a session is attached to a plan, each of the user's messages comes
  with a hippocampus line naming the plan and when it was last saved. Take
  it as the cue to check the plan against the work.
- When the user asks for the plan, call `plan_read` and show the result
  whole, not a summary.
- If the session-start message offers a plan for this folder, ask the user
  before attaching it with `plan_use`.
- `plan_close` when the user says the project is done; ask before
  `plan_delete`.

If the tools aren't available, the server is probably not running: the
user can open the hippocampus app, or with the Docker install, start
Docker and run `docker compose up -d` in the hippocampus folder.
