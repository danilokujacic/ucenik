# syntax=docker/dockerfile:1
FROM python:3.14-slim

# uv, straight from its own published image - fast, reproducible installs
COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /bin/

# System deps, installed as root before dropping to appuser below:
# - tesseract-ocr(-eng): OCR fallback for scanned/image-based PDFs with no
#   text layer (rag/extractor.py's _ocr_pdf_text). Add more tesseract-ocr-*
#   language packs here if documents aren't all English.
# - poppler-utils: pdf2image renders PDF pages to images via poppler before
#   handing them to Tesseract - this is that renderer's actual binary.
# Nothing else needed for pypdf/chonkie/chromadb-client; kept minimal on
# purpose otherwise. Add build-essential here if a future dependency needs
# compiling from source instead of installing a prebuilt wheel.
RUN apt-get update && apt-get install -y --no-install-recommends \
    tesseract-ocr tesseract-ocr-eng poppler-utils \
    && rm -rf /var/lib/apt/lists/*

# Create the non-root user first and run everything as them from here on -
# files land with the right ownership as they're written (COPY --chown,
# `uv sync` running as appuser), instead of a bulk `chown -R` at the end.
RUN useradd --create-home --uid 1000 appuser
WORKDIR /app
RUN chown appuser:appuser /app
USER appuser

# Install dependencies first (separate layer from app code, so editing
# source doesn't invalidate the dependency-install cache).
COPY --chown=appuser:appuser pyproject.toml uv.lock ./
RUN uv sync --frozen --no-install-project --no-dev

COPY --chown=appuser:appuser . .
RUN uv sync --frozen --no-dev

# Where Hugging Face libraries cache downloads, owned by appuser (WORKDIR setup
# above). Nothing is downloaded there at build time any more (see below).
ENV HF_HOME=/app/.cache/huggingface

# The BGE-M3 weights (~2.3GB) are NOT in this image. Loading them here took
# 2-4GB of RAM during the build and often killed it, and only one of the
# four processes that run this image (embedding-service) ever needs them.
# On the cluster they're placed on the node by hand and mounted into that
# one pod (k8s/README.md, "The embedding model"); in local dev
# `make embedding-service` downloads them into ~/.cache/huggingface on first
# run. api and worker only call the service over HTTP (rag/embedder.py).
#
# The tokenizer IS baked in: api and worker load it at import time to size
# chunks in tokens (rag/chunker.py). It's tokenizer files only, no weights and no
# torch, so it costs neither RAM nor image size, and a cold container doesn't
# need Hugging Face to start. Note it lands in ~/.cache/huggingface
# (/home/appuser/...), not HF_HOME: chonkie's tokenizer backend, tokie,
# ignores HF_HOME. ~40MB, peak RAM ~130MB.
RUN uv run python -c "from chonkie import RecursiveChunker; RecursiveChunker(tokenizer='BAAI/bge-m3')"

EXPOSE 8000

# --forwarded-allow-ips="*": `fastapi run` already trusts X-Forwarded-For/
# -Proto/-Port by default (--proxy-headers is on unless disabled), but only
# from peers in --forwarded-allow-ips, which itself defaults to just
# "127.0.0.1" - the ingress controller in front of this in Kubernetes
# connects from its own pod IP, not 127.0.0.1, so that default never matches
# and every request's X-Forwarded-For would be ignored: every request would
# look like it came from the ingress controller (core/rate_limit.py's
# _client_ip(), keyed off request.client.host, would rate-limit "the ingress"
# instead of real clients - see docs/security-hardening.md). "*" is safe
# because the only thing allowed to connect to this port is the ingress
# controller: k8s/ucenik/templates/network/default-deny-ingress.yaml denies
# all incoming traffic by default and allow-from-ingress-controller.yaml next
# to it opens this port only to the controller pod. Pod IPs change on every restart, so a literal
# IP here wouldn't work anyway.
CMD ["uv", "run", "fastapi", "run", "src/ucenik/main.py", "--host", "0.0.0.0", "--port", "8000", "--forwarded-allow-ips=*"]
