#!/bin/sh
# Downloads the podcast model (Cohere Transcribe 2, 4.3 GB) into ./models once, at a fixed revision
# (kaku/fetch.py), in a throwaway container of the Kaku image: build that first. Then choose it on the
# Settings page, or with KAKU_PODCAST_MODEL.
#   ./get-podcast-model.sh [models folder, default ./models]
set -e
cd "$(dirname "$0")"
models=$(cd "${1:-./models}" && pwd)
docker run --rm -v "$models:/models" -e HF_HOME=/tmp/hf --entrypoint python3 "${KAKU_IMAGE:-kaku:1}" -m kaku.fetch --models /models
