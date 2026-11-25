---
name: hippocampus
description: Search past Claude Code conversations, memory and repo docs with the hippocampus MCP tools. Use before asking the user why something is the way it is, whether a problem was solved before, what was decided about a project, or where a past discussion happened. Also use when the user asks to "search my history", "what did we do about X", or "find the conversation where".
---

# Searching past work

The `hippocampus` MCP server holds every Claude Code conversation on this
computer (the user's messages and Claude's text replies, without tool
output), Claude's memory files, and the Markdown and `docs/*.html` files of
the repos the user chose at install. It runs locally; nothing leaves the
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
