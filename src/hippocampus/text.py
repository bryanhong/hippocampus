"""Redaction and chunking.

Redaction runs before anything is stored or embedded. It's a filter, not a
guarantee: the sender already drops tool output, which is where most secrets
appear, and this catches what's left that looks like a credential.
"""
import hashlib
import re

_REDACT = [
    # PEM private keys, whole block.
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S),
    # Well-known token prefixes.
    re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}"),
    re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"\bglpat-[A-Za-z0-9_-]{20,}"),
    re.compile(r"\bsk-(?:ant-)?[A-Za-z0-9_-]{20,}"),
    re.compile(r"\bxox[abprs]-[A-Za-z0-9-]{10,}"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    # JSON Web Tokens.
    re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"),
    # Long hex: tokens from `openssl rand -hex 32` look like this. Image
    # digests (sha256:...) are kept, they're useful to search for.
    re.compile(r"(?<!sha256:)\b[0-9a-fA-F]{56,}\b"),
]
# key = value / key: value where the key names a secret; keeps the key.
_REDACT_VALUE = re.compile(
    r"(?i)\b((?:api[_-]?key|secret|token|password|passwd|bearer|authorization)\b[\"']?\s*[:=]\s*[\"']?)"
    r"(?:Bearer\s+)?([^\s\"',;]{8,})"
)
_BEARER = re.compile(r"(?i)\b(Bearer\s+)([A-Za-z0-9._~+/=-]{16,})")

REDACTED = "[redacted]"


def redact(text: str) -> str:
    for rx in _REDACT:
        text = rx.sub(REDACTED, text)
    text = _BEARER.sub(lambda m: m.group(1) + REDACTED, text)
    text = _REDACT_VALUE.sub(lambda m: m.group(1) + REDACTED, text)
    return text


# embeddinggemma reads 2,048 tokens. 4,000 characters stays under that even
# for dense text (code, JSON), and the overlap keeps a sentence that straddles
# a cut findable from either side.
PART_CHARS = 4000
OVERLAP = 400


def split(text: str) -> list[str]:
    text = text.strip()
    if len(text) <= PART_CHARS:
        return [text]
    parts, start = [], 0
    while start < len(text):
        end = min(start + PART_CHARS, len(text))
        if end < len(text):
            # Prefer to cut at a paragraph, then a line, then a space.
            for sep in ("\n\n", "\n", " "):
                cut = text.rfind(sep, start + PART_CHARS // 2, end)
                if cut != -1:
                    end = cut
                    break
        parts.append(text[start:end].strip())
        if end >= len(text):
            break
        start = max(end - OVERLAP, start + 1)
    return [p for p in parts if p]


def digest(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()
