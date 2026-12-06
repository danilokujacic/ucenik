# Kubernetes

The whole stack - frontend, API, Celery worker, LLM proxy, embedding
service, and Mongo/Redis/Chroma/MinIO - as one **Helm chart**. Local
development still uses `docker compose up` for infra plus the app on your
host (root README); this folder is for running everything containerized.

Two environments, both deployed with the same chart:

| Environment | Where | Namespace | Host | Runs |
|---|---|---|---|---|
| **development** | the VPS's k3s cluster | `ucenik-dev` | `ucenik.179.67.195.18.nip.io` | `X.Y.Z-rc.N` releases |
| **production** | the same VPS's cluster (not set up yet) | `ucenik-prod` | `ucenik.example.com` (TODO) | `X.Y.Z` releases |

This repo builds and **publishes** releases (images + chart). **Argo CD** on
the VPS installs them; which release runs where is set in a second repo,
[danilokujacic/ucenik-k8s](https://github.com/danilokujacic/ucenik-k8s).
Nothing here deploys to the cluster.

## Layout

```
k8s/
  ucenik/                          the Helm chart (same in every environment)
    Chart.yaml                     chart name + version
    values.yaml                    defaults: image, config (ConfigMap), resources, storage
    templates/
      _helpers.tpl                 shared snippets: labels, image, secret env vars, checksums
      config.yaml                  ConfigMap `ucenik-config` from .Values.config
      secrets.yaml                 Secret `ucenik-secrets`, parsed from secrets.env
      image-pull-secret.yaml       Secret `ghcr-secret`, the GHCR pull login
      sets/                        StatefulSets: mongodb, redis, chromadb, minio
      services/                    Deployments: frontend, api, worker, llm-proxy, embedding-service
      network/                     Ingress (/ and /api) + NetworkPolicies (deny-by-default + who may talk to whom)
      NOTES.txt                    printed after every install/upgrade
  environments/
    development/
      values.yaml                  what differs from the chart defaults
      secrets.env.example          template - the real secrets.env is gitignored
      ghcr-dockerconfig.json.example  template - the real file is gitignored
    production/                    same three files: real domain, TLS, bigger volumes
```

### How Helm works here, in three ideas

1. **Templates + values = manifests.** A template is a normal Kubernetes YAML
   file with `{{ ... }}` holes. Helm fills them from values and sends the
   result to the cluster. For example `services/api.yaml` has

   ```yaml
   replicas: {{ .Values.api.replicas }}
   ```

   and `values.yaml` has `api: { replicas: 1 }`, so the cluster gets
   `replicas: 1`.

2. **Values are layered.** Later layers win, key by key:

   ```
   k8s/ucenik/values.yaml                   chart defaults      (Kustomize: base)
   k8s/environments/development/values.yaml   -f                  (Kustomize: overlay)
   createSecrets=false                      Argo's Application  (secrets made by hand)
   ```

   The image tag isn't in any of them: it comes from the chart's version
   (see [releases](#which-version-runs-releases)).

   So to give development 2 API replicas, add `api: { replicas: 2 }` to
   `environments/development/values.yaml`. The chart doesn't change.

3. **Argo uses Helm only to render.** It runs the equivalent of
   `helm template` and applies the result itself, so there's no Helm release
   on the cluster (`helm list` is empty) and no `helm upgrade`/`rollback`.
   History and rollback are Argo's: which version an environment runs is a
   line in ucenik-k8s, so git log there is the deploy history.

To see exactly what Argo would apply, without touching the cluster:

```bash
make k8s-template | less                       # development
make k8s-template K8S_ENV=production | less
```

## Running it on the VPS

Both environments run on one **k3s** cluster on the VPS. k3s ships its own
ingress controller, **Traefik** (namespace `kube-system`, IngressClass
`traefik`), and ServiceLB, which opens ports 80/443 on the node for it. The
chart's defaults are written for exactly that: `ingress.className: traefik`,
and `ingress.controller` (namespace + pod labels) so the NetworkPolicy lets
Traefik through to the api and frontend.

Dev + prod together need about 16GB RAM, mostly for the two embedding
services (BGE-M3 alone is ~2.5GB).

Setting it up (Argo CD, its access to the chart, the two Secrets) is
described once, in the ucenik-k8s README. After that:

```bash
make k8s-status    # pods, services, PVCs, Ingress of ucenik-dev
```

The Ingress serves everything on host `ucenik.179.67.195.18.nip.io` (`ingress.host` in
`environments/development/values.yaml`), split by path:

```
http://ucenik.179.67.195.18.nip.io/api/...   -> api        (longest prefix wins)
http://ucenik.179.67.195.18.nip.io/...       -> frontend
```

`ucenik.179.67.195.18.nip.io` resolves to the VPS through nip.io, public DNS that answers
with the IP written inside the name (`nslookup ucenik.179.67.195.18.nip.io`), so
<http://ucenik.179.67.195.18.nip.io> works from any browser. It's a stand-in until dev gets a
real domain. Or test the API with curl:

```bash
curl -i http://ucenik.179.67.195.18.nip.io/api/
# HTTP/1.1 404 Not Found ... {"detail":"Not Found"}
```

That JSON 404 comes from FastAPI, so the request went all the way through
Traefik -> Service -> api pod. A plain-text `404 page not found` (19 bytes)
is Traefik itself: no Ingress rule matched. Check the Host header, and that
`kubectl get ingress -n ucenik-dev` shows CLASS `traefik` with an ADDRESS.
A 504 instead means Traefik found the rule but the NetworkPolicy blocked it:
check `ingress.controller` against
`kubectl get pods -n kube-system -l app.kubernetes.io/name=traefik`.

Typing the VPS's IP into the browser also gives Traefik's 404: the browser
then sends `Host: <IP>`, and no rule is for that name.

If port 80 isn't reachable from your machine, `make k8s-forward` (leave it
running) puts Traefik on localhost:8080 instead: use
`http://localhost:8080` with `-H 'Host: ucenik.179.67.195.18.nip.io'`.

### Why `/api` on the same host

`NEXT_PUBLIC_API_URL` is compiled into the frontend's JavaScript when the
image is built, and a release reuses one image for every environment. So the
image is built with the relative URL `/api`, and each environment's Ingress
serves the API at `/api` on its own host. In production:

1. The browser loads `https://ucenik.example.com/login` -> Ingress -> frontend pod.
2. The page calls `fetch("/api/auth/login")`. Relative, so the browser sends it
   to `https://ucenik.example.com/api/auth/login`: same origin, no CORS.
3. The Ingress matches the longer prefix `/api` -> api pod, path unchanged.
4. The api runs with `ROOT_PATH=/api` (FastAPI `root_path`, set from
   `api.pathPrefix`), so `/api/auth/login` routes as `/auth/login`. Without
   the prefix, `/auth/login` still works, which is what local dev uses.

The same image on `ucenik.179.67.195.18.nip.io` calls `http://ucenik.179.67.195.18.nip.io/api/...`, the dev
API. The planner WebSocket works the same way: `/api` is resolved against the
page, giving `wss://ucenik.example.com/api/ws/plans/<id>`
(`frontend/src/lib/api/client.ts`).

The prefix is needed because the API and the frontend share path names: the
frontend's page `/subjects/42` and the API's `/subjects/42` would otherwise
collide.

Swagger (`/docs`) is off: the chart's default `config.ENVIRONMENT` is
`production`. To turn it on for development, add this to
`environments/development/values.yaml` and release it (Argo reads the values
file at the release's tag):

```yaml
config:
  ENVIRONMENT: development
```

Seed the demo users (`teacher@ucenik.dev` / `student@ucenik.dev`, password
`ucenik123`) the same way as in the root README, but inside the api pod:

```bash
kubectl --context ucenik -n ucenik-dev exec deploy/ucenik-api -- uv run ucenik-seed
```

### Which version runs: releases

A release is **one version number** for three artifacts, all in GHCR:

```
ghcr.io/danilokujacic/ucenik:1.4.0            backend image
ghcr.io/danilokujacic/ucenik-frontend:1.4.0   frontend image
ghcr.io/danilokujacic/charts/ucenik:1.4.0     the Helm chart (OCI artifact)
```

The chart picks its images by itself: `image.tag` is empty by default, which
means "the chart's `appVersion`", and a release packages the chart with
`--app-version 1.4.0`. So installing chart 1.4.0 runs images 1.4.0.

Git stays the source (you edit `k8s/ucenik/`); the registry holds the
released, immutable copies, the same split as for the images.

Releasing is two steps, in two repos:

```bash
# 1. here: publish
git tag 1.4.0-rc.1 && git push --tags
# 2. ucenik-k8s: deploy - set both targetRevision lines in apps/ucenik-dev.yaml
#    to 1.4.0-rc.1, then git commit && git push
```

What happens, step by step:

1. `deploy.yml` runs on the tag (`X.Y.Z` or `X.Y.Z-rc.N`; anything else fails).
2. **tag-image**: for each image it finds the build CI already made on main
   for that commit and adds the tag `1.4.0-rc.1` to it. Nothing is rebuilt.
   If the tagged commit didn't change the frontend, the frontend's newest
   build is used instead, as long as no frontend file changed since. If one
   did (build still running or failed), the job fails; re-run it once the
   build is green.
3. **publish-chart**: `helm lint`, then
   `helm package k8s/ucenik --version 1.4.0-rc.1 --app-version 1.4.0-rc.1`
   and `helm push` to `oci://ghcr.io/danilokujacic/charts`.
4. You change the version in ucenik-k8s and push. Argo CD sees it, pulls
   chart `1.4.0-rc.1`, takes `k8s/environments/development/values.yaml`
   from **this repo at tag `1.4.0-rc.1`** (so values and chart always come
   from the same commit), renders, applies.
5. Kubernetes sees a different image in the pod templates and does a rolling
   update: new pod up and ready, then the old one removed. The StatefulSets
   (data stores) don't change, so they keep running.
6. Argo shows the Application `Synced` and, once every pod is ready,
   `Healthy`. A pod stuck in `ImagePullBackOff` shows as `Progressing` /
   `Degraded` there.

Rollback = set the previous tag in ucenik-k8s and push. To look inside a
released chart:
`helm pull oci://ghcr.io/danilokujacic/charts/ucenik --version 1.4.0 --untar`.

Don't `helm upgrade` or `kubectl apply` into these namespaces by hand: Argo's
self-heal reverts it within minutes. Change git instead.

`latest` (pushed by CI on every push to main) is never deployed: a tag that
always reads `latest` gives Kubernetes no change to roll on.

### Testing code you haven't pushed

The cluster only runs images from GHCR, so code has to be pushed (and built
by CI) before it can run there. Before that, run it with `docker compose`
and the app on your host (root README). To try a build on the cluster, tag a
release candidate (`X.Y.Z-rc.N`) and point `ucenik-dev` at it.

## How a request travels: worked example

Say the browser fetches a subject's documents:

1. It calls `http://ucenik.179.67.195.18.nip.io/api/subjects/42/documents` (with curl:
   `curl http://ucenik.179.67.195.18.nip.io/api/subjects/42/documents`).
2. Port 80 on the node is ServiceLB's: it passes the request to Service
   `traefik` and on to the **Traefik** pod (namespace `kube-system`, port 8000).
3. The controller reads `templates/network/ingress.yaml`: host `ucenik.179.67.195.18.nip.io`,
   path prefix `/api` -> Service `ucenik-api`, port 8000.
4. The **NetworkPolicy** `allow-from-ingress-controller` lets that connection
   in (it admits the controller to the api and frontend pods only).
   Everything else in the namespace is closed by `default-deny-ingress`.
5. Service `ucenik-api` forwards to the api pod. The pod reads documents from
   `mongodb:27017`, which works because `data-stores-from-backend` allows
   api/worker -> data stores.

If any other pod (say llm-proxy) tried to connect to `mongodb:27017`, the
connection would just hang and time out: no policy allows it. You can test
that:

```bash
kubectl --context ucenik -n ucenik-dev exec deploy/llm-proxy-service -- \
  uv run python -c "import socket; s=socket.socket(); s.settimeout(3); print('OPEN' if s.connect_ex(('mongodb',27017))==0 else 'BLOCKED')"
```

## Configuration and secrets

Two sources, both injected as environment variables (the same names as
`.env.example`, so the Python settings classes need no changes):

| What | Where | Becomes |
|---|---|---|
| Non-secret settings | `config:` in `ucenik/values.yaml`, overridable per environment | ConfigMap `ucenik-config` (`envFrom`) |
| Secrets | `environments/<env>/secrets.env` -> `kubectl create secret generic --from-env-file` | Secret `ucenik-secrets` |
| Image pull login | `environments/<env>/ghcr-dockerconfig.json` -> `kubectl create secret generic --type=kubernetes.io/dockerconfigjson` | Secret `ghcr-secret` |

Both secret files are gitignored and provisioned by hand on each machine
(they live at that same path on the VPS). On the cluster, the two Secrets
are made from them **by hand with kubectl** (commands: ucenik-k8s README),
because Argo renders the chart with `createSecrets=false`: it can't read
files on the VPS, and secrets don't go in git. For a new machine, start
from the committed templates:

```bash
cd k8s/environments/development
cp secrets.env.example secrets.env   # replace each change-me, e.g. with: openssl rand -hex 24
chmod 600 secrets.env
```

- `secrets.env` is `KEY=value` lines; blanks and `#` comments are skipped,
  each line is split at its first `=`. That's `kubectl --from-env-file`'s
  format, and also what `templates/secrets.yaml` parses when the chart does
  create the Secret (`createSecrets: true`, e.g. `helm template` with
  `--set-file secretsEnv=...`).
- Each pod gets **only the secret keys it uses** (e.g. only `llm-proxy` gets
  `GROQ_API_KEY`), listed one by one under `env:`.
- `MONGODB_URL` is composed in the manifest:
  `mongodb://$(MONGO_USERNAME):$(MONGO_PASSWORD)@mongodb:27017/...`. Kubernetes
  fills in `$(...)` from variables defined earlier in the same list, so the
  password exists in one place only.
- **Changing a config value restarts the pods that use it.** Every pod
  template has the annotation `checksum/config`: a SHA-256 of the rendered
  ConfigMap. A new value, a new hash, a changed pod template, a rollout.
- **Changing a secret does not.** The Secrets aren't part of what Argo
  renders, so nothing notices. After updating one, restart the pods yourself:
  `kubectl --context ucenik -n ucenik-dev rollout restart deploy,statefulset`.

To add an LLM key: put `GROQ_API_KEY=...` (or `HF_API_KEY`) in
`environments/development/secrets.env` on the VPS, re-create the Secret
from it and restart the pods (ucenik-k8s README, "Secrets").

### The image pull secret (`ghcr-secret`)

The cluster logs in to GHCR with a Secret of type
`kubernetes.io/dockerconfigjson`. Every Deployment lists
`imagePullSecrets: [ghcr-secret]`.

The file is Docker's login format,
`{"auths":{"ghcr.io":{"username":…,"password":…,"auth":base64("user:token")}}}`.
kubectl can write it for you from a GitHub token with the `read:packages`
scope (`read -s` keeps the token out of your shell history):

```bash
read -rsp 'GHCR token: ' GHCR_KEY; echo
kubectl create secret docker-registry x \
  --docker-server=ghcr.io --docker-username=danilokujacic --docker-password="$GHCR_KEY" \
  --dry-run=client -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d \
  > k8s/environments/development/ghcr-dockerconfig.json
chmod 600 k8s/environments/development/ghcr-dockerconfig.json
unset GHCR_KEY
```

(`--dry-run=client` only prints the Secret; nothing is sent to the cluster.)
New token: rewrite the file, re-create `ghcr-secret` from it.

**Don't change `MONGO_PASSWORD` after the first start.** Mongo only reads it
when its data volume is empty, so changing it later locks the app out. To
start over, delete the volume: `kubectl --context ucenik -n ucenik-dev delete
statefulset/mongodb pvc/data-mongodb-0`; Argo recreates the StatefulSet and
with it an empty volume.

## Data

Each data store is a StatefulSet with a PersistentVolumeClaim
(`data-mongodb-0`, `data-minio-0`, ...). Data survives pod restarts,
`kubectl delete pod`, deleting the StatefulSet and deleting the Argo
Application: the PVCs are created by the StatefulSets, not by the chart, so
neither Helm nor Argo tracks or prunes them. Only deleting the PVC, the
namespace or the cluster loses it. On the VPS the volumes are set to
`Retain`, so even a deleted PVC leaves its data on disk.

### The embedding model (by hand, once per node)

The backend image has no BGE-M3 weights: loading them during
`docker build` took 2-4GB of RAM and killed builds. Instead the weights sit
in a folder on the node, `embedding.modelHostPath`
(`/var/lib/ucenik/models/bge-m3`), mounted read-only into
`embedding-service` only. api and worker never touch it; they call the
service over HTTP. Like the Secrets, this folder is not in git and not made
by the chart: a new or reinstalled VPS needs it again.

On the VPS, once (dev and prod share it):

```bash
sudo mkdir -p /var/lib/ucenik/models
sudo chown "$USER" /var/lib/ucenik/models
uvx --from huggingface_hub hf download BAAI/bge-m3 \
  --revision 5617a9f61b028005a4858fdac845db406aefb181 \
  --local-dir /var/lib/ucenik/models/bge-m3 \
  --include "*.json" "1_Pooling/*" "pytorch_model.bin" "sentencepiece.bpe.model"
sudo chmod -R a+rX /var/lib/ucenik/models   # the pod runs as uid 1000
du -sh /var/lib/ucenik/models/bge-m3        # ~2.3G; a few MB = weights missing
```

- `--revision`: the commit local dev has been embedding with, so the VPS
  produces the same vectors as what's already in Chroma. Different weights
  give different vectors and quietly worse retrieval.
- `--include`: only what sentence-transformers reads (the weights are
  `pytorch_model.bin` at this revision). The repo also has ONNX copies,
  ColBERT/sparse heads and images: several GB nobody here uses.

The pod runs with `HF_HUB_OFFLINE=1`, so it never downloads anything. If
the folder is missing, the pod stays in `ContainerCreating` and
`kubectl describe pod` shows `hostPath type check failed`. If it's there but
incomplete, the container crashes at startup and its log names the missing
file.

## Moving from Kustomize (one time per cluster)

Until December 2026 this was Kustomize, applied by an Argo CD Application
that read ucenik-k8s's `k8s/overlays/development`. Moving the VPS to the
chart is in the ucenik-k8s README, "One-time setup on the VPS". The
important part: the old Application managed the namespace itself, so it must
be deleted **without cascade**, or the namespace and every PVC go with it.

## CI runs on a self-hosted runner

Every workflow in `.github/workflows/` runs on `runs-on: [self-hosted, linux, x64]`,
so a machine registered as a GitHub Actions runner has to be online or jobs
sit in "Queued". One-time setup on that machine:

1. GitHub → repo **Settings → Actions → Runners → New self-hosted runner**
   (Linux, x64), and run the download + `./config.sh` commands it shows.
   The default labels (`self-hosted`, `Linux`, `X64`) are what the workflows
   ask for; label matching ignores case.
2. Install it as a service so it survives reboots:
   `sudo ./svc.sh install && sudo ./svc.sh start`.
3. The runner's user needs Docker without sudo (`docker` group): image
   builds and the backend tests' testcontainers use it.

`k8s-validate.yml` runs `helm lint` and `helm template` for every folder in
`environments/` (with the `*.example` secrets), and checks the output with
kubeconform. A template error fails it without needing a cluster.

Two things differ from GitHub-hosted runners:

- **The disk is not wiped between runs.** The build jobs delete their local
  images after pushing; still run `docker system prune` now and then.
- **The repo is public.** A PR from a fork would run a stranger's code on
  this machine, so `k8s-validate.yml` (the only workflow with a
  `pull_request` trigger) sends fork PRs to a GitHub-hosted VM instead. Also
  keep **Settings → Actions → General → "Require approval for all external
  contributors"** on.

## Not done yet

- **Production domain.** `environments/production/values.yaml` still has the
  placeholder `ucenik.example.com` (host and `FRONTEND_URL`).
- **The VPS cluster for production.** Production needs a cluster that's
  reachable on ports 80/443 from the internet, with cert-manager and a
  `letsencrypt-prod` ClusterIssuer installed once (TLS is on in
  `environments/production/values.yaml`). Dev + prod together run two
  embedding services (~3GB each), so the VPS needs about 16GB RAM.
- **Backups.** `backup/*.sh` ran as compose services; they should become
  CronJobs.
- **Logs/metrics.** Loki/Promtail/Grafana are still compose-only.
