"""Turning repos and memory folders into searchable sections.

Each Markdown file is split by heading and each docs/*.html file by section;
a memory folder gives one item per top-level .md file (its MEMORY.md index
and any README.md are left out). A git repo is read at its last commit
(git archive), so uncommitted work and untracked files aren't indexed.

Standard library only.
"""
import datetime
import hashlib
import html.parser
import io
import os
import re
import subprocess
import tarfile

MAX_FILE = 2_000_000


def slug(s):
    return re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")


def nest(path, level, title):
    """path is [(level, title)]: drop headings at this level or deeper, add this one."""
    return [p for p in path if p[0] < level] + [(level, title)]


HEADING = re.compile(r"^(#{1,4})\s+(.+?)\s*#*\s*$")


def markdown_sections(text):
    """(heading path, text) per section; headings inside code fences don't count."""
    out, path, buf, fence = [], [], [], None

    def flush():
        # A heading with nothing under it isn't worth a section.
        body = "\n".join(buf).strip()
        if body and any(l.strip() for l in buf[1 if path else 0:]):
            out.append(([t for _, t in path], body))

    for line in text.splitlines():
        m = re.match(r"^\s*(```|~~~)", line)
        if m:
            fence = None if fence == m.group(1) else (fence or m.group(1))
        h = None if fence else HEADING.match(line)
        if h:
            flush()
            buf = [line]
            path = nest(path, len(h.group(1)), h.group(2))
        else:
            buf.append(line)
    flush()
    return out


class HTMLSections(html.parser.HTMLParser):
    SKIP = {"script", "style", "svg", "head"}
    BLOCK = {"p", "li", "tr", "dt", "dd", "pre", "h1", "h2", "h3", "h4", "br", "div", "section"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.sections, self.path, self.buf, self.skip, self.heading = [], [], [], 0, None

    def flush(self):
        body = re.sub(r"[ \t]+", " ", "".join(self.buf))
        body = re.sub(r"\n\s*\n+", "\n\n", body).strip()
        if body and (not self.path or body != self.path[-1][1]):
            self.sections.append(([t for _, t in self.path], body))
        self.buf = []

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self.skip += 1
        elif not self.skip and tag in ("h1", "h2", "h3"):
            self.flush()
            self.heading = (int(tag[1]), [])
        elif not self.skip and tag in self.BLOCK:
            self.buf.append("\n")

    def handle_endtag(self, tag):
        if tag in self.SKIP:
            self.skip = max(0, self.skip - 1)
        elif self.heading and tag == f"h{self.heading[0]}":
            level, parts = self.heading
            title = re.sub(r"\s+", " ", "".join(parts)).strip()
            self.path = nest(self.path, level, title)
            self.buf = [title + "\n"]
            self.heading = None
        elif not self.skip and tag in self.BLOCK:
            self.buf.append("\n")

    def handle_data(self, data):
        if self.skip:
            return
        if self.heading:
            self.heading[1].append(data)
        else:
            self.buf.append(data)


def html_sections(text):
    p = HTMLSections()
    p.feed(text)
    p.flush()
    return p.sections


def items_for(repo, files, commit, at, memory=False):
    """Items for one repo. repo names it ("owner/repo", or a folder
    name), and is the prefix of every ref, so /prune can find them."""
    name = repo.split("/")[-1]
    items, seen = [], set()

    def add(source, ref, title, text):
        base, n = ref, 2
        while ref in seen:
            ref, n = f"{base}-{n}", n + 1
        seen.add(ref)
        items.append({"source": source, "ref": ref, "title": title, "text": text,
                      "version": commit, "started_in": name, "at": at})

    for path, text in sorted(files.items()):
        if memory:
            if path.endswith(".md") and "/" not in path and path not in ("MEMORY.md", "README.md"):
                add("memory", f"{repo}:{path}", f"{name}/{path}", text)
            continue
        if path.endswith(".md"):
            secs = markdown_sections(text)
        elif path.endswith(".html") and (path.startswith("docs/") or "/docs/" in path):
            secs = html_sections(text)
        else:
            continue
        for heads, body in secs:
            anchor = slug(heads[-1]) if heads else ""
            ref = f"{repo}:{path}" + (f"#{anchor}" if anchor else "")
            title = " › ".join([f"{name}/{path}"] + heads[-2:])
            add("doc", ref, title, body)
    return items


# ---------------------------------------------------------------- reading files

def from_tar(data, exclude=(), strip_top=True):
    """{path: text} for the .md and .html files in a tar archive."""
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data)) as tf:
        for m in tf.getmembers():
            if not m.isfile() or not m.name.endswith((".md", ".html")):
                continue
            path = m.name.split("/", 1)[1] if strip_top else m.name
            if any(path.startswith(x) for x in exclude) or m.size > MAX_FILE:
                continue
            files[path] = tf.extractfile(m).read().decode("utf-8", "replace")
    return files
def git(d, *args):
    # The repos may belong to another user (a bind mount in Docker).
    return subprocess.run(["git", "-c", "safe.directory=*", "-C", d, *args],
                          check=True, capture_output=True).stdout


def is_git(d):
    return os.path.exists(os.path.join(d, ".git"))


def head_of(d):
    try:
        return git(d, "rev-parse", "HEAD").decode().strip()
    except subprocess.CalledProcessError:
        return None   # no commits yet


def repo_name(d):
    """owner/repo from the origin URL, so a repo keeps its name wherever
    it's checked out; the folder name if there's no origin."""
    folder = os.path.basename(os.path.abspath(d))
    try:
        url = git(d, "remote", "get-url", "origin").decode().strip()
    except subprocess.CalledProcessError:
        return folder
    if "://" not in url and not re.match(r"^[^/]+@[^/]+:", url):
        return folder   # a local path, not a git host
    path = re.sub(r"\.git$", "", re.split(r"[:/]", url.split("://")[-1].split("@")[-1], 1)[-1])
    path = re.sub(r"^\d+/", "", path)   # ssh://host:port/owner/repo
    return path.strip("/") or folder


def dir_source(d, exclude=()):
    """(files, commit, at): a checkout's HEAD, or a plain folder as it is."""
    if is_git(d):
        commit = head_of(d)
        if not commit:
            return {}, None, None
        tar = git(d, "archive", "--format=tar", "--prefix=x/", "HEAD")
        at = git(d, "log", "-1", "--format=%cI", "HEAD").decode().strip()
        return from_tar(tar, exclude), commit[:12], at
    files = {}
    for root, dirs, names in os.walk(d):
        dirs[:] = [x for x in dirs if not x.startswith(".")]
        for n in names:
            full = os.path.join(root, n)
            path = os.path.relpath(full, d)
            if (n.endswith((".md", ".html")) and not any(path.startswith(x) for x in exclude)
                    and os.path.getsize(full) <= MAX_FILE):
                with open(full, encoding="utf-8", errors="replace") as f:
                    files[path] = f.read()
    now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    return files, None, now


def fingerprint(d):
    """Changes when a folder's indexed content might have: HEAD for a repo,
    names, sizes and times of its files otherwise."""
    if is_git(d):
        return head_of(d)
    h = hashlib.sha256()
    for root, dirs, names in os.walk(d):
        dirs[:] = sorted(x for x in dirs if not x.startswith("."))
        for n in sorted(names):
            st = os.stat(os.path.join(root, n))
            h.update(f"{root}/{n}:{st.st_size}:{st.st_mtime_ns};".encode())
    return h.hexdigest()
