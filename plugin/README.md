# hippocampus

Long-term memory for Claude Code, kept on your own computer. Claude can
search your past conversations, its memory files and your repos' docs, and
keep project plans that survive a long conversation being summarized.

**This plugin needs the hippocampus app.** The plugin connects Claude Code
to it; the app does the storing and searching. Without it the plugin only
tells you how to get it.

## Setting it up

1. Install the [Mac app, or the Docker version for Mac and Linux](https://github.com/bryanhong/hippocampus#installing).
2. Follow its setup. It connects this plugin for you, so leave the
   plugin's server address and token as they are.
3. Start a new Claude Code session.

If you added this plugin after the Mac app, open the app's Settings and
choose **Set Up Claude Code Again**. With Docker, rerun `./install`.

## Things to ask

* "What did we decide about retries in the billing service, and why?"
* "Search my history for this error and tell me how we fixed it."
* "Save a plan for this migration and keep it up to date as we go."

## What it reads, stores and sends

* **The app reads and keeps your Claude Code conversations.** It stores
  the text of every one, plus a compressed copy of the whole transcript,
  until you delete it. It also stores Claude's memory files, the docs of
  repos you choose, and your project plans.
* **It all stays on your computer.** The plugin only talks to the app's
  server at `localhost`. Search results and plans that Claude reads become
  part of your conversation, which Claude Code sends to your model
  provider as usual.
* **Three hooks run:** at session start (checks that the app is running
  and shows this session's plan), on each message (adds one line naming
  the plan, if there is one) and at session end (asks the app to store the
  session). They're short shell scripts using `curl` and `python3`, in
  [hooks](hooks).

The full details are in the
[privacy policy](https://github.com/bryanhong/hippocampus/blob/main/PRIVACY.md).

## Problems

* **"hippocampus isn't answering":** open the app, or start Docker.
* **Claude doesn't have the search tools:** choose Set Up Claude Code
  Again in the app's Settings, then start a new session.
* **Anything else:** see
  [When something's wrong](https://github.com/bryanhong/hippocampus#when-somethings-wrong)
  or [open an issue](https://github.com/bryanhong/hippocampus/issues).

Licensed under Apache 2.0.
