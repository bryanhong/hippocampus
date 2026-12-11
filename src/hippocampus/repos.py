"""Which repos are indexed.

Install mounts a few parent folders ("roots") read-only at /repos/<name>
and writes /config/roots.json: {"<name>": "<the folder's path on the
computer>"}. Repos inside a root can be indexed; the list of which ones
are is in the database, so Claude (or ./repos) can change it without a
reinstall. Paths in and out are the computer's paths, not the container's.
"""
import json
import os
from pathlib import Path

from hippocampus import docs

ROOTS_FILE = Path(os.environ.get("ROOTS_FILE", "/config/roots.json"))
MOUNT = Path(os.environ.get("REPOS_DIR", "/repos"))


def roots() -> dict[str, str]:
    """mount name -> host path."""
    try:
        return {k: v.rstrip("/") for k, v in json.loads(ROOTS_FILE.read_text()).items()}
    except (OSError, ValueError):
        return {}


def to_container(host: str) -> Path | None:
    host = host.rstrip("/")
    for name, root in roots().items():
        if host == root or host.startswith(root + "/"):
            return MOUNT / name / host[len(root):].lstrip("/")
    return None


def to_host(container: Path) -> str | None:
    rel = container.relative_to(MOUNT)
    name, rest = rel.parts[0], Path(*rel.parts[1:]) if len(rel.parts) > 1 else Path()
    root = roots().get(name)
    return None if root is None else str(Path(root) / rest).rstrip("/")


def found() -> list[str]:
    """Every git repo install would offer: each root that is one, and each
    repo directly inside a root. Host paths."""
    out = []
    for name in sorted(roots()):
        top = MOUNT / name
        if docs.is_git(str(top)):
            out.append(to_host(top))
        elif top.is_dir():
            out.extend(to_host(d) for d in sorted(top.iterdir())
                       if not d.name.startswith(".") and docs.is_git(str(d)))
    return [p for p in out if p]


class NotFound(Exception):
    pass


def resolve(what: str) -> str:
    """A repo's host path from a path inside it, or its folder name."""
    what = what.strip()
    if not what:
        raise NotFound("give a repo's path or folder name")
    if what.startswith("~"):
        what = os.environ.get("HOST_HOME", "").rstrip("/") + what[1:]
    if what.startswith("/"):
        c = to_container(what)
        if c is None:
            raise NotFound(
                f"{what} is outside the folders hippocampus can read ({', '.join(roots().values()) or 'none'}). "
                "Add its parent folder: in the hippocampus Mac app, Settings > Folders; "
                "with Docker, rerun ./install in the hippocampus folder.")
        top = MOUNT / c.relative_to(MOUNT).parts[0]
        d = c
        while True:   # walk up to the repo, not past the root
            if docs.is_git(str(d)):
                return to_host(d)
            if d == top or d == d.parent:
                raise NotFound(f"{what} isn't inside a git repo")
            d = d.parent
    matches = [p for p in found() if os.path.basename(p) == what]
    if len(matches) == 1:
        return matches[0]
    if not matches:
        raise NotFound(f"no git repo named {what} in {', '.join(roots().values()) or 'the repo folders'}")
    raise NotFound(f"{what} matches several repos; give the path: " + ", ".join(matches))


def ref_name(host: str) -> str | None:
    """The name a repo's sections are stored under (owner/repo from origin)."""
    c = to_container(host)
    return docs.repo_name(str(c)) if c is not None and docs.is_git(str(c)) else None
