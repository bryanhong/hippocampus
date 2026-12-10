"""Settings, all from the environment (compose.yaml passes them from .env)."""
import os
from dataclasses import dataclass
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from psycopg.conninfo import make_conninfo


def local_zone() -> ZoneInfo:
    """The computer's time zone, which install passes in as TZ."""
    try:
        return ZoneInfo(os.environ.get("TZ") or "UTC")
    except (ZoneInfoNotFoundError, ValueError):
        return ZoneInfo("UTC")


@dataclass(frozen=True)
class Config:
    pg_conninfo: str
    ollama_url: str
    embed_model: str
    embed_build: str | None
    archive_dir: str
    token: str | None
    allowed_hosts: frozenset

    @classmethod
    def from_env(cls) -> "Config":
        e = os.environ
        # make_conninfo quotes each value, so PGHOST can be a socket folder
        # with a space in its path (the Mac app's Application Support).
        conninfo = make_conninfo(
            host=e.get("PGHOST", "postgres"), port=e.get("PGPORT", "5432"),
            dbname=e.get("PGDATABASE", "hippocampus"), user=e.get("PGUSER", "hippocampus"),
            password=e.get("PGPASSWORD", ""),
        )
        hosts = {"localhost", "127.0.0.1", "[::1]", "server"}
        hosts.update(h.strip() for h in e.get("ALLOWED_HOSTS", "").split(",") if h.strip())
        return cls(
            pg_conninfo=conninfo,
            ollama_url=e.get("OLLAMA_URL", "http://ollama:11434").rstrip("/"),
            embed_model=e.get("EMBED_MODEL", "embeddinggemma:300m"),
            # The pinned build (the model's digest). Embeddings from any other
            # build can't be compared with these, so the server won't use one.
            embed_build=(e.get("EMBED_MODEL_BUILD") or "").strip().removeprefix("sha256:") or None,
            archive_dir=e.get("ARCHIVE_DIR", "/archive"),
            token=(e.get("TOKEN") or "").strip() or None,
            allowed_hosts=frozenset(hosts),
        )
