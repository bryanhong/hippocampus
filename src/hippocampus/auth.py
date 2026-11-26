"""Who may talk to the server.

The server listens only on 127.0.0.1, so nothing on the network reaches it.
What can is a web page in the person's own browser: any page can send
requests to http://localhost:<port>, and with DNS rebinding it can read the
answers. Three checks stop that:

  * Host must be localhost, 127.0.0.1, [::1] or the collector's service
    name. A rebinding page sends its own domain name here.
  * A request with an Origin header came from a web page; it's refused.
    Claude Code and the collector don't send one.
  * Everything except /health, /sync and /repos/check needs the token.

Those three are open because they reveal and change almost nothing: the
server is up; run the collector now; whether one given repo is indexed
(the plugin's session-start hook asks, and hooks don't get the token).
"""
import hmac
import logging

_log = logging.getLogger("hippocampus.auth")

OPEN_PATHS = frozenset({"/health", "/sync", "/repos/check"})

# Newer MCP clients probe these to discover OAuth before presenting a bearer
# token. There's no OAuth here; letting them reach the app gets a plain 404
# instead of a 401 the client would try to parse as an OAuth error.
OAUTH_PROBES = ("/.well-known/", "/mcp/.well-known/", "/register")


def _open(path: str) -> bool:
    return path in OPEN_PATHS or any(path == p.rstrip("/") or path.startswith(p) for p in OAUTH_PROBES)


class Guard:
    def __init__(self, app, token: str | None, allowed_hosts: frozenset):
        self.app = app
        self.token = token
        self.allowed_hosts = allowed_hosts

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        headers = {k.decode("latin-1").lower(): v.decode("latin-1", errors="replace")
                   for k, v in scope.get("headers") or []}
        path = scope.get("path", "")

        host = headers.get("host", "")
        host = host.rsplit(":", 1)[0] if not host.endswith("]") else host
        if host not in self.allowed_hosts:
            _log.warning("refused host=%r path=%s", host, path)
            await _reply(send, 403, b"host not allowed\n")
            return
        if headers.get("origin"):
            _log.warning("refused a browser request origin=%r path=%s", headers["origin"], path)
            await _reply(send, 403, b"browser requests are not allowed\n")
            return
        if self.token and not _open(path):
            given = headers.get("authorization", "")
            if not hmac.compare_digest(given, f"Bearer {self.token}"):
                _log.warning("bad or missing token path=%s", path)
                await _reply(send, 401, b"unauthorized\n", [(b"www-authenticate", b'Bearer realm="hippocampus"')])
                return
        await self.app(scope, receive, send)


async def _reply(send, status, body, extra=()):
    await send({"type": "http.response.start", "status": status,
                "headers": [(b"content-type", b"text/plain; charset=utf-8"), *extra]})
    await send({"type": "http.response.body", "body": body})
