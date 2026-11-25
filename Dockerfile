FROM python:3.12-slim@sha256:5e2bdb1b0d542d5039cffb8181c65930093949194a65c365dfb1b0fe13a4fa5b

WORKDIR /app
# git reads the mounted repos (git archive); zstd compresses transcripts.
RUN apt-get update && apt-get install -y --no-install-recommends git zstd \
 && rm -rf /var/lib/apt/lists/*
# Dependencies from uv.lock (uv export), so the image matches what was tested.
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY pyproject.toml ./
COPY src ./src
RUN pip install --no-cache-dir --no-deps .

# Named volumes mounted here start with this ownership, so the app
# (uid 1000) can write them.
RUN mkdir /archive /state && chown 1000:1000 /archive /state
USER 1000:1000
EXPOSE 8000
CMD ["hippocampus"]
