# Skills

Every folder here with a `SKILL.md` is a skill the hippocampus plugin
ships; Claude Code finds them on its own.

```
plugin/skills/
  <skill-name>/
    SKILL.md        # frontmatter (name, description), then the instructions
    scripts/        # optional helpers the skill runs
```

To add one:

1. Make a folder named after the skill and write its `SKILL.md`. The
   `description` decides when Claude uses it, so say what it's for and the
   phrases that should trigger it.
2. Keep it generic: no hostnames, accounts, people or paths from one
   person's setup. Anything that differs per person is something the skill
   asks for or reads from the environment.
3. Bump `version` in `plugin/.claude-plugin/plugin.json`. Claude Code
   only updates an installed plugin when the version changes.
4. Try it from the checkout: `claude --plugin-dir ./plugin`.
5. `claude plugin validate .` checks the manifests.

Installed copies update when the user reruns `./install`.
