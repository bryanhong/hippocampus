"""Embeddings from Ollama (the ollama container)."""
import logging

import httpx

_log = logging.getLogger("hippocampus.embed")

# EmbeddingGemma was trained with these prompt prefixes; using them for
# documents and queries is what makes the two comparable.
def doc_prompt(title: str | None, text: str) -> str:
    return f"title: {title or 'none'} | text: {text}"


def query_prompt(q: str) -> str:
    return f"task: search result | query: {q}"


class Embedder:
    def __init__(self, url: str, model: str):
        self.url = url
        self.model = model
        self.client = httpx.AsyncClient(timeout=httpx.Timeout(120.0, connect=5.0))

    async def embed(self, inputs: list[str]) -> list[list[float]]:
        """Embeds a batch. Raises on any failure; callers decide what to do."""
        r = await self.client.post(
            f"{self.url}/api/embed",
            json={"model": self.model, "input": inputs, "truncate": True},
        )
        r.raise_for_status()
        out = r.json()["embeddings"]
        if len(out) != len(inputs):
            raise RuntimeError(f"asked for {len(inputs)} embeddings, got {len(out)}")
        return out
