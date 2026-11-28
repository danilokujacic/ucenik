#!/usr/bin/env bash
# Prepares the gitignored secret inputs of the local overlay (k8s/overlays/local):
#
# 1. secrets.env - created once: random hex for every generated credential,
#    GROQ_API_KEY / HF_API_KEY / GHCR_KEY copied from the repo-root .env if
#    they're set there. Never overwritten - MongoDB only reads its root
#    password on the very first start, so silently rotating it would lock the
#    app out of the existing data volume. Delete the file yourself (and the
#    mongodb PVC) to start over.
#
# 2. ghcr-dockerconfig.json - rewritten on every run from GHCR_KEY in
#    secrets.env. kustomize's secretGenerator turns it into `ghcr-secret`, the
#    registry login the Deployments use to pull our private GHCR images. It
#    has to be pre-built here because a kubernetes.io/dockerconfigjson Secret
#    wants {"auths":{"ghcr.io":{"auth":base64("user:token")}}}, and kustomize
#    can only copy files, not compute that.
set -euo pipefail

cd "$(dirname "$0")/.."
target=k8s/overlays/local/secrets.env
dockerconfig=k8s/overlays/local/ghcr-dockerconfig.json
ghcr_user=${GHCR_USER:-danilokujacic}

umask 077 # files below are readable only by you

rand() { openssl rand -hex 24; }

# Value of KEY from the root .env, or empty. Only exact `KEY=value` lines.
from_dotenv() {
    [[ -f .env ]] || return 0
    grep -E "^$1=" .env | tail -1 | cut -d= -f2- || true
}

if [[ -f "$target" ]]; then
    echo "$target already exists - leaving it alone"
else
    cat > "$target" <<ENV
JWT_SECRET=$(rand)
MONGO_USERNAME=admin
MONGO_PASSWORD=$(rand)
S3_ACCESS_KEY=ucenik
S3_SECRET_KEY=$(rand)
LLM_PROXY_API_KEY=$(rand)
EMBEDDING_SERVICE_API_KEY=$(rand)
GROQ_API_KEY=$(from_dotenv GROQ_API_KEY)
HF_API_KEY=$(from_dotenv HF_API_KEY)
GHCR_KEY=$(from_dotenv GHCR_KEY)
ENV
    echo "wrote $target"
    if ! grep -qE '^(GROQ|HF)_API_KEY=.+' "$target"; then
        echo "note: GROQ_API_KEY and HF_API_KEY are both empty - LLM calls will fail until you set one and re-run 'make k8s-apply'"
    fi
fi

# secrets.env files created before GHCR_KEY existed: add the key, don't regenerate.
grep -qE '^GHCR_KEY=' "$target" || echo "GHCR_KEY=$(from_dotenv GHCR_KEY)" >> "$target"

ghcr_key=$(grep -E '^GHCR_KEY=' "$target" | tail -1 | cut -d= -f2-)
if [[ -z "$ghcr_key" ]]; then
    echo "error: GHCR_KEY is empty in $target - set it to a GitHub token with read:packages, then re-run 'make k8s-apply'" >&2
    exit 1
fi
auth=$(printf '%s:%s' "$ghcr_user" "$ghcr_key" | base64 | tr -d '\n')
printf '{"auths":{"ghcr.io":{"auth":"%s"}}}\n' "$auth" > "$dockerconfig"
echo "wrote $dockerconfig (registry login for $ghcr_user)"
