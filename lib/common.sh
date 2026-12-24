# Shared by install, uninstall, repos, embedder and forget. Sourced, not run.
# Expects DIR (the hippocampus folder) to be set.

# Settings live outside this folder, so deleting or replacing the folder
# (a fresh download instead of git pull) loses nothing. install leaves
# links to env and compose.override.yaml here, so docker compose commands
# still work from this folder.
CONF="${XDG_CONFIG_HOME:-$HOME/.config}/hippocampus"
ENVF="$CONF/env"
OVERRIDE="$CONF/compose.override.yaml"
REPOS_FILE="$CONF/repos"
MEMORY_FILE="$CONF/memory"
ROOTS_FILE="$CONF/roots.json"
# Claude Code's user settings, where install adds the permission rules.
CLAUDE_SETTINGS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
# The embedding model, pinned: a version tag, and the build (digest) that
# tag pointed to when it was pinned. Every pull is checked against the
# build; embeddings from different builds can't be compared. Changing the
# pin is a deliberate commit, and the server then re-embeds everything.
MODEL=embeddinggemma:300m
MODEL_BUILD=85462619ee721b466c5927d109d4cb765861907d5417b9109caebc4e614679f1
# The Ollama app, as seen from this computer and from a container. Settable
# for testing against another Ollama.
APP_URL="${HIPPOCAMPUS_APP_URL:-http://localhost:11434}"
APP_URL_FROM_DOCKER="${HIPPOCAMPUS_APP_URL_FROM_DOCKER:-http://host.docker.internal:11434}"
DOCKER_OLLAMA_URL=http://ollama:11434

step() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok: %s\n' "$*"; }
did() { printf '   done: %s\n' "$*"; }
die() { printf '\nSTOP: %s\n' "$*" >&2; exit 1; }
# Prompts read the terminal even if stdin is a pipe.
ask() { local a; read -r -p "$1" a </dev/tty; printf '%s' "$a"; }
yes_no() {   # yes_no "question" default(y|n)
  local a; a="$(ask "$1 [$([[ $2 == y ]] && echo Y/n || echo y/N)] ")"
  a="${a:-$2}"; [[ "$a" == [yY]* ]]
}
# Always with the ollama profile, so stop/down/exec reach the ollama
# container whichever embedder is in use. The settings are named
# explicitly, rather than through the links in this folder, so a missing
# link can't make compose run without them.
compose() {
  local files=(-f "$DIR/compose.yaml")
  [[ -f "$ENVF" ]] && files=(--env-file "$ENVF" "${files[@]}")
  [[ -f "$OVERRIDE" ]] && files+=(-f "$OVERRIDE")
  docker compose --project-directory "$DIR" "${files[@]}" --profile docker-embeddings "$@"
}
# The plugin's tools Claude may use without asking, when the person
# agrees at install. The other three (unindex_repo, plan_close,
# plan_delete) remove things, so Claude Code keeps asking for those.
ALLOWED_TOOLS="search exchanges list_repos index_repo plan_list plan_read plan_write plan_edit plan_use"
TOOL_PREFIX=mcp__plugin_hippocampus_hippocampus__
# The hippocampus plugins installed for this user, as name@marketplace, one
# per line: the enabled ones, or with "all" the disabled ones too. Copies
# that belong to one project don't count.
plugin_copies() {   # plugin_copies [all]
  claude plugin list --json 2>/dev/null | python3 -c 'import json, sys
try: plugins = json.load(sys.stdin)
except ValueError: plugins = []
for p in plugins:
    if p.get("id", "").startswith("hippocampus@") and p.get("scope") == "user" and (p.get("enabled") or sys.argv[1:] == ["all"]): print(p["id"])' "$@"
}
claude_allow() {   # claude_allow add|remove|check: our rules in Claude Code's user settings
  # add and remove print what they changed (nothing if nothing needed to);
  # check prints all, some or none. A settings file that isn't valid JSON
  # is left alone, with exit status 2.
  # shellcheck disable=SC2086
  python3 - "$1" "$CLAUDE_SETTINGS" "$TOOL_PREFIX" $ALLOWED_TOOLS <<'PY'
import json, os, sys, tempfile
action, path, prefix, tools = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
rules = [prefix + t for t in tools]
real = os.path.realpath(path)   # it may be a link into a dotfiles repo
try:
    data = json.load(open(real)) if os.path.exists(real) else {}
    allow = data.get("permissions", {}).get("allow", [])
    assert isinstance(allow, list)
except (ValueError, AttributeError, AssertionError):
    print(f"{path} isn't settings JSON this can read; left it alone")
    sys.exit(2)
if action == "check":
    have = sum(r in allow for r in rules)
    print("all" if have == len(rules) else "some" if have else "none")
    sys.exit(0)
if action == "add":
    new = allow + [r for r in rules if r not in allow]
else:   # every rule for this plugin's tools, including any added by hand
    new = [r for r in allow if not (isinstance(r, str) and r.startswith(prefix))]
if new == allow:
    sys.exit(0)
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
n = abs(len(new) - len(allow))
print(f"{'allowed' if action == 'add' else 'removed'} {n} hippocampus tool permission(s) in {path}")
PY
}
installed() {   # stop unless install has run (and moved any old settings)
  [[ -f "$ENVF" ]] && return 0
  [[ -f "$DIR/.env" && ! -L "$DIR/.env" ]] \
    && die "this version keeps its settings in $CONF, and yours are still in this folder. Run ./install to move them."
  die "hippocampus isn't installed. Run ./install."
}

setting() {   # a value from the settings (env), empty if unset
  [[ -f "$ENVF" ]] || return 0
  { grep -E "^$1=" "$ENVF" || true; } | tail -1 | cut -d= -f2- | sed 's/^"//; s/"$//'
}
set_setting() {   # set_setting KEY VALUE: replace or add one line in env
  ( umask 077
    { grep -vE "^$1=" "$ENVF" 2>/dev/null || true; printf '%s=%s\n' "$1" "$2"; } >"$ENVF.new"
    mv "$ENVF.new" "$ENVF" )
}

code() {   # code URL [curl args...]: HTTP status, 000 if unreachable
  curl -s -o /dev/null -w '%{http_code}' -m 10 "$@" || true
}
api() {   # api METHOD PATH [JSON]: call the server with the token (kept off the command line)
  local port token; port="$(setting PORT)"; token="$(setting TOKEN)"
  if [[ -n "${3:-}" ]]; then
    printf 'Authorization: Bearer %s\n' "$token" | curl -s -m 600 -H @- -X "$1" \
      -H 'Content-Type: application/json' -d "$3" "http://localhost:$port$2"
  else
    printf 'Authorization: Bearer %s\n' "$token" | curl -s -m 60 -H @- -X "$1" "http://localhost:$port$2"
  fi
}
json() {   # json EXPR: evaluate a Python expression on JSON from stdin as d
  python3 -c 'import json, sys
try:
    d = json.load(sys.stdin)
    r = eval(sys.argv[1])
    print("" if r is None else r)
except Exception:
    pass' "$1"
}

app_running() { [[ "$(code "$APP_URL/api/version")" == 200 ]]; }
pin_check() {   # pin_check WHERE BUILD: stop unless BUILD is the pinned one
  [[ "$2" == "${MODEL_BUILD:0:${#2}}" && -n "$2" ]] && return 0
  die "$1 has a different build of $MODEL (${2:0:12}) than this version of hippocampus pins (${MODEL_BUILD:0:12}).
   If you pulled it yourself, pull it again: ollama pull $MODEL
   If the tag has moved upstream, the pinned build can't be downloaded any
   more: update hippocampus (git pull) for a newer pin, or ask whoever
   maintains it to move the pin. Moving it re-embeds everything once."
}
app_build() {   # the model's full digest in the Ollama app, empty if not pulled
  curl -s -m 5 "$APP_URL/api/tags" | json "next((m['digest'].split(':')[-1] for m in d['models'] if m['name'] == '$MODEL'), None)"
}
app_pull() {
  printf '   Pulling %s into the Ollama app (about 600 MB)...\n' "$MODEL"
  curl -s -m 3600 -X POST "$APP_URL/api/pull" -d "{\"model\":\"$MODEL\",\"stream\":false}" | grep -q success \
    || die "the Ollama app couldn't pull $MODEL"
}
app_ready() {   # the app has the pinned build, pulling it if needed
  [[ -n "$(app_build)" ]] || app_pull
  pin_check "The Ollama app" "$(app_build)"
}
docker_build() {   # the model's build in the container (ollama list shows 12 characters), empty if not pulled
  compose exec -T ollama ollama list 2>/dev/null | awk -v m="$MODEL" '$1 == m {print $2}'
}
docker_ready() {   # the container has the pinned build, pulling it if needed
  if [[ -z "$(docker_build)" ]]; then
    printf '   Pulling %s into the ollama container (about 600 MB)...\n' "$MODEL"
    mkdir -p "$CONF"
    compose exec -T ollama ollama pull "$MODEL" >"$CONF/last-pull.log" 2>&1 \
      || die "pulling $MODEL failed (output: $CONF/last-pull.log)"
  fi
  pin_check "The ollama container" "$(docker_build)"
}
default_cores() {   # half the cores Docker has, at least 1
  local n; n="$(docker info --format '{{.NCPU}}' 2>/dev/null || echo 2)"
  echo $(( n > 1 ? n / 2 : 1 ))
}
wait_health() {
  local port i; port="$(setting PORT)"
  for i in $(seq 1 60); do [[ "$(code "http://localhost:$port/health")" == 200 ]] && return 0; sleep 2; done
  return 1
}
embed_status() {   # one line on embeddings, from /status
  api GET /status | json "(lambda e: ('PROBLEM: ' + e['problem']) if e.get('problem') else
    (f\"{e['waiting']} parts waiting, about {e['minutes_left']} minute(s) left at {e['per_second']} a second\" if e['waiting'] and e['per_second'] else
     f\"{e['waiting']} parts waiting\" if e['waiting'] else 'everything embedded') + f\" ({e['build']} at {e['url']})\")(d['embeddings'])"
}

# Claude's memory folders the collector can't see through ~/.claude:
# autoMemoryDirectory (user settings) when it's anywhere else, and the
# folder ~/.claude/memory links to when it's a symlink (links don't resolve
# inside a container). Prints "name<TAB>path" per folder to mount at
# /memory/<name>; problems go to stderr.
outside_memory() {
  python3 - "$HOME" <<'PY'
import glob, json, os, re, sys
home = sys.argv[1]
claude = os.path.join(home, ".claude")
real = os.path.realpath
out, covered = [], set()
m = os.path.join(claude, "memory")
if os.path.islink(m):
    if os.path.isdir(m):
        out.append(("claude", real(m)))
    else:
        print(f"~/.claude/memory links to {os.readlink(m)}, which doesn't exist", file=sys.stderr)
elif os.path.isdir(m):
    covered.add(real(m))
covered.update(real(d) for d in glob.glob(os.path.join(claude, "projects", "*", "memory"))
               if os.path.isdir(d) and not os.path.islink(d))
try:
    v = json.load(open(os.path.join(claude, "settings.json"))).get("autoMemoryDirectory")
except (OSError, ValueError):
    v = None
if v:
    p = real(os.path.join(home, v[2:]) if v.startswith("~/") else os.path.expanduser(v))
    if not os.path.isdir(p):
        print(f"autoMemoryDirectory is {v}, which doesn't exist yet; rerun ./install after Claude "
              "has written memory there", file=sys.stderr)
    elif p not in covered and p not in [x for _, x in out]:
        name = re.sub(r"[^A-Za-z0-9._-]", "-", os.path.basename(p)) or "memory"
        base, i = name, 2
        while name in [n for n, _ in out]:
            name, i = f"{base}-{i}", i + 1
        out.append((name, p))
for name, path in out:
    if '"' in path or "\\" in path:
        print(f"skipping memory folder {path}: paths with \" or \\ aren't supported", file=sys.stderr)
    else:
        print(f"{name}\t{path}")
PY
}
