"""Project plans: step marks, the status report, and the session-start text.

A plan is one markdown document. Steps are checklist lines whose mark
carries the status; headings above them group steps into phases. The
server parses the marks on every save, so the status report never depends
on Claude counting.
"""
import re
from dataclasses import dataclass

MARKS = {" ": "to do", ">": "in progress", "x": "done", "!": "blocked", "-": "dropped"}
# The order the status report counts them in, and "open first" sorts by.
ORDER = ["in progress", "blocked", "to do", "done", "dropped"]
OPEN = {"in progress", "blocked", "to do"}

NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
STEP = re.compile(r"^\s*[-*+] \[(.)\]\s+(.+?)\s*$")
HEADING = re.compile(r"^(#{1,6})\s+(.+?)\s*#*\s*$")
FENCE = re.compile(r"^\s*(```|~~~)")

# Claude Code puts at most 10,000 characters of a hook's output into
# context; above that it saves the output to a file and shows Claude only a
# 2,000-character preview. The session-start text stays under INJECT_MAX,
# and plan_write warns once a plan passes WARN_AT.
INJECT_MAX = 9_500
WARN_AT = 8_000
MAX_BODY = 200_000
# The per-turn reminder gets firmer every STALE_TURNS of the user's
# messages without a save (docs/plans.md, "Keeping the plan current").
STALE_TURNS = 5
MAX_EDITS = 20

# What counts as the plan changing. The session-start header and the
# per-turn reminder use these; the server instructions, the plan_write and
# plan_edit descriptions and the skill say the same in their own words.
# Change them together, so Claude hears one rule everywhere.
DRIFT = ("a step is added, split, reordered or dropped; the approach for a step changes; "
         "you hit a blocker or something the plan didn't expect; you learn something that "
         "changes later steps; or the user changes direction")
KEEP_CURRENT = (f"Keep the saved plan matching what's actually happening: update it before "
                f"carrying on, not at the end, whenever {DRIFT}. Use plan_edit for small changes "
                f"and plan_write to restructure, and tell the user in one line what changed.")


@dataclass
class Step:
    phase: str | None
    status: str
    text: str


def check_name(name: str) -> str | None:
    """Why a plan name is unusable, or None."""
    if not NAME.match(name or ""):
        return "a plan name is lowercase letters, digits and dashes, up to 63 characters (e.g. billing-migration)"
    return None


def parse(body: str) -> tuple[list[Step], list[str]]:
    """The plan's steps, and problems that should stop it being saved."""
    steps, problems, phase, fenced = [], [], None, False
    for n, line in enumerate(body.splitlines(), 1):
        if FENCE.match(line):
            fenced = not fenced
            continue
        if fenced:
            continue
        if h := HEADING.match(line):
            phase = h.group(2)
            continue
        if s := STEP.match(line):
            mark = s.group(1).lower()
            if mark not in MARKS:
                problems.append(f"line {n}: unknown step mark [{s.group(1)}]; use "
                                + ", ".join(f"[{m}] {st}" for m, st in MARKS.items()))
                continue
            steps.append(Step(phase, MARKS[mark], s.group(2)))
    if not steps and not problems:
        problems.append("the plan has no steps; write them as checklist lines, e.g. '- [ ] Do the thing'")
    return steps, problems


def apply_edits(body: str, edits: list) -> tuple[str | None, str | None]:
    """The body with each edit's old text swapped for its new text, in order,
    or None and why not. Each old text must occur exactly once at that point."""
    if not edits:
        return None, "no edits given"
    if len(edits) > MAX_EDITS:
        return None, f"at most {MAX_EDITS} edits at once; use plan_write to rewrite more"
    for n, e in enumerate(edits, 1):
        old = e.get("old") if isinstance(e, dict) else None
        new = e.get("new") if isinstance(e, dict) else None
        if not isinstance(old, str) or not isinstance(new, str) or not old:
            return None, f"edit {n}: give it a non-empty \"old\" and a \"new\" (empty to delete)"
        found = body.count(old)
        if found != 1:
            why = "isn't in the plan" if not found else f"is in the plan {found} times; include more around it"
            return None, (f"edit {n}: the old text {why}. Nothing was saved. Read the plan "
                          f"(plan_read) and copy the text exactly.")
        body = body.replace(old, new, 1)
    return body, None


def counts(steps: list[Step]) -> dict[str, int]:
    return {st: n for st in ORDER if (n := sum(1 for s in steps if s.status == st))}


def report(steps: list[Step], open_first: bool = False) -> str:
    """Every step with its status, under its phase, after the counts."""
    c = counts(steps)
    lines = ["Status: " + ", ".join(f"{n} {st}" for st, n in c.items()) + f" ({len(steps)} steps)"]
    if open_first:
        groups = [("Open", [s for s in steps if s.status in OPEN]),
                  ("Closed", [s for s in steps if s.status not in OPEN])]
        for title, group in groups:
            if group:
                lines += ["", f"{title}:"]
                lines += [f"- {s.status}: {s.text}" + (f"  ({s.phase})" if s.phase else "") for s in group]
        return "\n".join(lines)
    phase = object()
    for s in steps:
        if s.phase != phase:
            phase = s.phase
            lines += ["", f"{phase}:" if phase else "Steps:"]
        lines.append(f"- {s.status}: {s.text}")
    return "\n".join(lines)


def render(plan: dict, when, open_first: bool = False) -> str:
    """A plan as plan_read returns it: a header, the plan, the status report."""
    steps, _ = parse(plan["body"])
    state = "active" if plan["status"] == "active" else f"finished {when(plan['closed_at'])}"
    head = (f"Plan {plan['name']}: {plan['title']} ({state}; last saved {when(plan['updated_at'])})")
    if plan.get("folders"):
        head += "\nFolders: " + ", ".join(plan["folders"])
    return f"{head}\n\n{plan['body'].rstrip()}\n\n---\n{report(steps, open_first)}"


def session_start(sid: str, attached: dict | None, hinted: list[dict], active: list[dict], when) -> str:
    """What the session-start hook prints for this session."""
    if attached:
        head = (f"hippocampus: this session (ID {sid}) is working on the project plan "
                f"\"{attached['name']}\", saved in hippocampus. Mark a step in progress when you "
                f"start it and done when it's finished. {KEEP_CURRENT} When the user asks for the "
                f"plan, show it with plan_read, in full.")
        text = f"{head}\n\n{render(attached, when)}"
        if len(text) <= INJECT_MAX:
            return text
        steps, _ = parse(attached["body"])
        short = (f"{head}\n\nThe plan is too long to show here ({len(attached['body']):,} characters). "
                 f"Call plan_read(\"{attached['name']}\") now, before anything else, to read it in full."
                 f"\n\n{report(steps)}")
        return short if len(short) <= INJECT_MAX else short[:INJECT_MAX] + "\n[status report cut short]"
    lines = []
    for p in hinted:
        lines.append(f"hippocampus: the project plan \"{p['name']}\" ({p['title']}) lists this folder. "
                     f"If this session is about that project, ask the user; if it is, attach it with "
                     f"plan_use(\"{p['name']}\", session_id=\"{sid}\") and read it with plan_read.")
    others = [p for p in active if p["name"] not in {h["name"] for h in hinted}]
    if others:
        lines.append("hippocampus: active project plans: "
                     + ", ".join(f"{p['name']} ({p['title']})" for p in others)
                     + f". If the work turns to one, offer to attach it (plan_use, session_id=\"{sid}\").")
    if not lines:
        lines.append(f"hippocampus: this session's ID is {sid} (plan_write and plan_use take it).")
    return "\n".join(lines)


def turn(attached: dict, turns: int, when) -> str:
    """The reminder the prompt hook prints on each of the user's messages,
    for a session attached to a plan. turns is how many of the user's
    messages (this one included) came since the plan was last saved."""
    steps, _ = parse(attached["body"])
    doing = [s.text for s in steps if s.status == "in progress"]
    now = ("in progress: " + "; ".join(t if len(t) <= 100 else t[:97] + "..." for t in doing[:2])
           + (f" and {len(doing) - 2} more" if len(doing) > 2 else "")) if doing else "no step is marked in progress"
    ago = "" if turns <= 1 else f", {turns - 1} message{'s' if turns > 2 else ''} ago"
    line = (f"hippocampus: this session is working on the plan \"{attached['name']}\" ({now}; "
            f"last saved {when(attached['updated_at'])}{ago}).")
    if turns > 1 and (turns - 1) % STALE_TURNS == 0:
        return (f"{line} It hasn't been saved in {turns - 1} messages. Before replying, compare the plan "
                f"with what's happened since and update it if it's behind (plan_edit for small changes); "
                f"if it still matches, carry on without saying so.")
    return f"{line} Update it before carrying on if {DRIFT}."
