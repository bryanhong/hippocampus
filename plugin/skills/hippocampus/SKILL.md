---
name: hippocampus
description: Search past Claude Code conversations, memory and repo docs with the hippocampus MCP tools. Use before asking the user why something is the way it is, whether a problem was solved before, what was decided about a project, or where a past discussion happened. Also use when the user asks to "search my history", "what did we do about X", or "find the conversation where".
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
- A repo outside the folders chosen at install can't be added from here:
  tell the user to rerun `./install` in the hippocampus folder and add its
  parent folder.

## Weighing results

- Every result is dated. A newer repo file or the code itself wins over an
  older conversation; decisions get reversed.
- Say where an answer came from ("in a conversation on 3 March...") so the
  user can judge it.
- A result with a `note` saying embeddings are unavailable means only exact
  words matched; try other wordings.

If the tools aren't available, the server is probably not running: the
user can start Docker, then run `docker compose up -d` in the hippocampus
folder.
