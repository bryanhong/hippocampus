"""Claude Code setup for the Mac app: what ./install does for Claude Code.

    python3 -I -B setup.py find-claude
        {"claude": path or null, "version": "..."}
    python3 -I -B setup.py existing-install
        {"dir": the Docker install's folder, or null}
    python3 -I -B setup.py install < {"claude", "source", "market", "url", "token", "allow"}
        {"ok": bool, "steps": [...], "error": "..."}
    python3 -I -B setup.py allow on|off
        {"ok": bool, "steps": [...], "error": "..."}   (the permission rules only)

install copies the plugin bundled in the app (source) to a folder that
stays put across app updates (market), adds that folder as the
"hippocampus" plugin marketplace, installs or updates the plugin, gives
it the server's address and token, writes the settings file the plugin's
hooks read (with APP=1, so they know the app runs the server), and adds
or removes the permission rules for the everyday tools. When the plugin
is already installed from another marketplace, such as Anthropic's plugin
directory, that copy is set up instead and the app's own is removed: with
two, Claude Code runs only one copy's hooks, maybe the one without a token.
A copy synced from claude.ai (hippocampus@synced) is left alone, since
Claude Code loads an installed copy instead of it.

Claude Code's folder is CLAUDE_CONFIG_DIR, or ~/.claude; the settings
file is under XDG_CONFIG_HOME, or ~/.config. The app passes its own
environment through, which is how tests keep away from the real ones.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

PLUGIN = "hippocampus@hippocampus"
PREFIX = "mcp__plugin_hippocampus_hippocampus__"
# The same list as lib/common.sh ALLOWED_TOOLS: everything but removing a
# repo and closing or deleting a plan, which keep asking.
TOOLS = "search exchanges list_repos index_repo plan_list plan_read plan_write plan_edit plan_use".split()

HOME = Path.home()
CONF = Path(os.environ.get("XDG_CONFIG_HOME") or HOME / ".config") / "hippocampus"
SETTINGS = Path(os.environ.get("CLAUDE_CONFIG_DIR") or HOME / ".claude") / "settings.json"


def find_claude() -> dict:
    """Apps opened from Finder don't get the shell's PATH, so look where
    Claude Code installs, then ask a login shell."""
    for p in [HOME / ".local/bin/claude", HOME / ".claude/local/claude",
              Path("/opt/homebrew/bin/claude"), Path("/usr/local/bin/claude")]:
        if os.access(p, os.X_OK):
            return {"claude": str(p), "version": version(str(p))}
    shell = os.environ.get("SHELL") or "/bin/zsh"
    try:
        out = subprocess.run([shell, "-lic", "command -v claude"], capture_output=True, text=True,
                             timeout=10, stdin=subprocess.DEVNULL).stdout.strip().splitlines()
        if out and os.access(out[-1], os.X_OK):
            return {"claude": out[-1], "version": version(out[-1])}
    except (OSError, subprocess.TimeoutExpired):
        pass
    return {"claude": None, "version": None}


def version(claude: str) -> str | None:
    try:
        return subprocess.run([claude, "--version"], capture_output=True, text=True, timeout=20,
                              env=claude_env(claude)).stdout.strip() or None
    except (OSError, subprocess.TimeoutExpired):
        return None


def claude_env(claude: str) -> dict:
    env = dict(os.environ)
    env["PATH"] = os.path.dirname(claude) + ":" + env.get("PATH", "/usr/bin:/bin")
    return env


def existing_install() -> dict:
    """A Docker install's settings file has no APP=1 line."""
    conf = CONF / "config"
    if not conf.exists():
        return {"dir": None}
    lines = dict(l.split("=", 1) for l in conf.read_text().splitlines() if "=" in l)
    return {"dir": None if lines.get("APP") == "1" else lines.get("DIR", str(CONF))}


def run(claude: str, *args: str, stdin: str | None = None) -> str:
    r = subprocess.run([claude, *args], input=stdin, capture_output=True, text=True, timeout=180,
                       env=claude_env(claude))
    if r.returncode != 0:
        raise RuntimeError(f"claude {' '.join(args)}: {(r.stderr or r.stdout).strip()}")
    return r.stdout


def allow(add: bool) -> str | None:
    """The permission rules, as lib/common.sh claude_allow does it."""
    rules = [PREFIX + t for t in TOOLS]
    real = os.path.realpath(SETTINGS)   # it may be a link into a dotfiles repo
    try:
        data = json.load(open(real)) if os.path.exists(real) else {}
        have = data.get("permissions", {}).get("allow", [])
        assert isinstance(have, list)
    except (ValueError, AttributeError, AssertionError):
        raise RuntimeError(f"{SETTINGS} isn't settings JSON this can read; left it alone")
    if add:
        new = have + [r for r in rules if r not in have]
    else:
        new = [r for r in have if not (isinstance(r, str) and r.startswith(PREFIX))]
    if new == have:
        return None
    data.setdefault("permissions", {})["allow"] = new
    d = os.path.dirname(real)
    os.makedirs(d, exist_ok=True)
    mode = os.stat(real).st_mode & 0o777 if os.path.exists(real) else 0o644
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".settings-")
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.chmod(tmp, mode)
    os.replace(tmp, real)
    n = abs(len(new) - len(have))
    return f"{'allowed' if add else 'removed'} {n} tool permission(s) in {SETTINGS}"


def plugin_copies(claude: str) -> list[str]:
    """The hippocampus plugins installed for this user, as name@marketplace.
    Copies that are disabled or belong to one project don't count."""
    return [p["id"] for p in json.loads(run(claude, "plugin", "list", "--json") or "[]")
            if p.get("id", "").startswith("hippocampus@") and p.get("scope") == "user" and p.get("enabled")]


def use_other_copy(claude: str, other: str) -> list[str]:
    """Leaves `other` as the only copy: removes the app's, if it's there."""
    steps = [f"using the plugin already installed ({other})"]
    if PLUGIN in plugin_copies(claude):
        run(claude, "plugin", "uninstall", PLUGIN)
        steps.append("removed the app's own copy of the plugin")
    if any(m.get("name") == "hippocampus" for m in json.loads(run(claude, "plugin", "marketplace", "list", "--json") or "[]")):
        run(claude, "plugin", "marketplace", "remove", "hippocampus")
        steps.append("removed the app's own plugin marketplace")
    return steps


def install_own_copy(claude: str, market: Path) -> list[str]:
    # A "hippocampus" marketplace from elsewhere (a Docker install's repo
    # folder) is switched to the app's copy; the plugin follows it.
    steps = []
    markets = {m.get("name"): m for m in json.loads(run(claude, "plugin", "marketplace", "list", "--json") or "[]")}
    ours = markets.get("hippocampus")
    if ours and os.path.realpath(ours.get("path") or "") == os.path.realpath(market):
        run(claude, "plugin", "marketplace", "update", "hippocampus")
        steps.append("refreshed the hippocampus plugin marketplace")
    else:
        if ours:
            run(claude, "plugin", "marketplace", "remove", "hippocampus")
            steps.append(f"removed the hippocampus plugin marketplace that pointed at {ours.get('path') or ours.get('source')}")
        run(claude, "plugin", "marketplace", "add", str(market))
        steps.append(f"added the hippocampus plugin marketplace ({market})")
    if PLUGIN in plugin_copies(claude):
        run(claude, "plugin", "update", PLUGIN)
        steps.append("updated the plugin")
    else:
        run(claude, "plugin", "install", PLUGIN, "--scope", "user")
        steps.append("installed the plugin")
    return steps


def install(o: dict) -> dict:
    steps = []
    try:
        claude, market = o["claude"], Path(o["market"])
        shutil.rmtree(market, ignore_errors=True)
        shutil.copytree(o["source"], market)
        other = next((c for c in plugin_copies(claude) if c != PLUGIN), None)
        steps += use_other_copy(claude, other) if other else install_own_copy(claude, market)
        # The token goes in on stdin, never on a command line.
        run(claude, "plugin", "configure", other or PLUGIN, "--values-stdin",
            stdin=json.dumps({"url": o["url"], "token": o["token"]}))
        steps.append("gave the plugin the server's address and token")
        CONF.mkdir(parents=True, exist_ok=True)
        (CONF / "config").write_text(f"URL={o['url']}\nAPP=1\n")
        steps.append(f"wrote {CONF / 'config'}")
        changed = allow(bool(o.get("allow")))
        if changed:
            steps.append(changed)
        return {"ok": True, "steps": steps}
    except Exception as e:
        return {"ok": False, "steps": steps, "error": str(e)}


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "find-claude":
        out = find_claude()
    elif cmd == "existing-install":
        out = existing_install()
    elif cmd == "install":
        out = install(json.load(sys.stdin))
    elif cmd == "allow" and len(sys.argv) > 2:
        try:
            changed = allow(sys.argv[2] == "on")
            out = {"ok": True, "steps": [changed] if changed else []}
        except Exception as e:
            out = {"ok": False, "steps": [], "error": str(e)}
    else:
        sys.exit("usage: setup.py find-claude | existing-install | install < options.json | allow on|off")
    print(json.dumps(out))
