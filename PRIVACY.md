# Privacy policy

This covers hippocampus: the Claude Code plugin, the Mac app and the
Docker version. Last changed 24 December 2026.

hippocampus runs on your own computer. There's no hippocampus account or
cloud service, it has no analytics or telemetry, and its author never
receives anything you store in it.

## What it reads and keeps

* **Claude Code conversations.** It reads the transcripts in `~/.claude`
  and keeps your messages and Claude's replies so they can be searched. It
  also keeps a compressed copy of each whole transcript, which includes
  tool output.
* **Claude's memory files.**
* **Docs in the repos you choose:** Markdown files and `docs/*.html`.
* **Project plans** that Claude saves in it.

Conversations can hold personal or confidential information, about you or
other people. hippocampus filters out text that looks like a password or
key before making it searchable, but the filter can miss some, and the
whole-transcript copies aren't filtered. Protect them like the
transcripts themselves, with disk encryption on.

## Where it goes

It's stored on your computer: in `~/Library/Application Support/hippocampus`
with the Mac app, or in Docker volumes. The server only accepts
connections from the same computer. The model that makes search by meaning
work runs there too.

When Claude searches hippocampus or reads a plan, the results become part
of your Claude Code conversation, and Claude Code sends them to your model
provider like the rest of it. If a session is attached to a plan, the
plugin's hooks add that plan to the conversation. That provider's privacy
policy covers what happens to it there.

hippocampus itself goes online only for software:

* It downloads the search model from Ollama's registry.
* The Mac app asks GitHub once a day whether there's a new version. You
  can turn that off in Settings.
* The Docker version downloads its container images and packages when you
  install or update it.

Those requests don't include anything you've stored. Like any download,
they show your IP address to the site.

## How long it's kept, and deleting it

Everything is kept until you delete it, including conversations Claude
Code has since removed.

* **One conversation:** see
  [Forgetting a conversation](README.md#forgetting-a-conversation).
* **A repo's docs:** ask Claude to stop indexing the repo.
* **A plan:** ask Claude to delete it.
* **Everything:** see
  [uninstalling](README.md#updating-going-back-uninstalling). Removing
  only the plugin doesn't delete what's stored.

## Children

hippocampus isn't meant for children under 18.

## Questions and changes

Open an issue at https://github.com/bryanhong/hippocampus/issues. For a
security problem, use "Report a vulnerability" on the repo's Security tab
instead. Changes to this policy are in this file's history.
