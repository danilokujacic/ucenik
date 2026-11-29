# Kubernetes

The whole stack - API, Celery worker, LLM proxy, embedding service, frontend,
and Mongo/Redis/Chroma/MinIO - as Kubernetes manifests, organized with
Kustomize. This replaces the old `docker-compose.prod.yaml` + nginx-certbot
deploy. Local development still uses `docker compose up` for infra plus the
app on your host (root README); this folder is for running everything
containerized.

So far there is one environment: **local**, on minikube.

## Layout

```
k8s/
  base/                       same in every environment
    kustomization.yaml        lists resources + generates the ucenik-config ConfigMap
    namespace.yaml            everything lives in namespace `ucenik`
    networkpolicies.yaml      deny-by-default + who may talk to whom
    data/                     StatefulSets: mongodb, redis, chromadb, minio
    services/                 Deployments: api, worker, llm-proxy, embedding-service, frontend
  overlays/
    local/                    minikube: image tags, hostnames, Ingress, secrets
      secrets.env.example     template - the real secrets.env is gitignored
      ghcr-dockerconfig.json.example   template - the real file is generated + gitignored
```

An **overlay** is "base, plus these changes". `kubectl apply -k
k8s/overlays/local` builds base, applies the local changes on top, and sends
the result to the cluster. To see exactly what would be applied, without
applying it:

```bash
kubectl kustomize k8s/overlays/local | less
```

## Running it locally

Needs Docker and minikube. The cluster takes 8GB RAM / 6 CPUs - mostly for the
embedding service (BGE-M3 alone is ~2.5GB).

Before the first apply, two gitignored files must be in
`k8s/overlays/local/` - nothing in the repo creates them (see
[Configuration and secrets](#configuration-and-secrets)):

- `secrets.env` - app credentials
- `ghcr-dockerconfig.json` - the login for pulling our private GHCR images

```bash
make k8s-up        # 1. start a minikube cluster (profile "ucenik") with Calico + ingress-nginx
make k8s-apply     # 2. apply the local overlay
make k8s-status    # 3. watch pods until everything is Running and READY 1/1
make k8s-forward   # 4. (leave running) expose the ingress on localhost:8080
```

If a file is missing, step 2 fails before touching the cluster, with
`... secrets.env: no such file or directory`.

Then open:

- frontend: <http://ucenik.localhost:8080>
- API: <http://api.ucenik.localhost:8080/docs> (Swagger - local overlay sets `ENVIRONMENT=development`)

`*.localhost` always resolves to your own machine, so there's no `/etc/hosts`
editing.

Seed the demo users (`teacher@ucenik.dev` / `student@ucenik.dev`, password
`ucenik123`) the same way as in the root README, but inside the api pod:

```bash
kubectl --context ucenik -n ucenik exec deploy/api -- uv run ucenik-seed
```

Stop with `make k8s-down` (keeps data) or `make k8s-delete` (deletes the
cluster and **all data in it**).

### Which version runs: releases

The overlay's `images:` block says which tag of each image the Deployments
use. Kubernetes never watches the registry: pods only change when that tag in
the pod template changes. So a deploy is "write a new tag, apply":

```bash
git tag 1.4.0 && git push --tags      # CI tags both images 1.4.0 (deploy.yml)
make k8s-deploy VERSION=1.4.0         # writes newTag: "1.4.0" into the overlay,
                                      # applies, waits for all 5 rollouts
```

What happens, step by step:

1. `deploy.yml` runs on the tag (`X.Y.Z` = prod, `X.Y.Z-rc.N` = stage). For
   each image it finds the build CI already made on main for that commit and
   adds the tag `1.4.0` to it - nothing is rebuilt. If the tagged commit
   didn't change the frontend, the frontend's newest build is used instead,
   as long as no frontend file changed since. If one did (build still running
   or failed), the job fails; re-run it once the build is green.
2. `make k8s-deploy` changes `newTag: latest` -> `newTag: "1.4.0"` in
   `overlays/local/kustomization.yaml`. That file now records what's
   deployed.
3. `kubectl apply` sees a different image in the 5 Deployments and does a
   rolling update: new pod up and ready, then the old one removed. The
   StatefulSets (data stores) don't change, so they keep running.

Rollback is the same command with the older version:
`make k8s-deploy VERSION=1.3.0`.

On the VPS, CI does this for you: the `deploy` job in `deploy.yml` SSHes in
(secrets `SSH_HOST`, `SSH_USER`, `SSH_PRIVATE_KEY`, `SSH_PORT`, `DEPLOY_PATH`,
optional `SSH_FINGERPRINT`) and runs, in `DEPLOY_PATH`:

```bash
git restore k8s/overlays/local/kustomization.yaml   # undo the previous deploy's newTag edit
git fetch --tags --force origin
git checkout refs/tags/1.4.0                        # manifests from the same commit as the images
make k8s-deploy VERSION=1.4.0
```

So the VPS checkout sits on a detached tag, not on `main` - `git pull` there
won't work; `git checkout main` first if you need it. A hand edit to any
other tracked file makes the checkout fail (and the deploy stop) rather than
being thrown away. A rollback via CI is re-running the deploy job of the old
tag's workflow run.

Until the first release exists, the overlay uses `latest`, which CI pushes on
every push to main. `kubectl apply` can't see a change in `latest` (the text
is the same), so after a new main build you'd need
`kubectl --context ucenik -n ucenik rollout restart deploy/api ...` to pull
it - that's the reason to use version tags.

### Testing code you haven't pushed

`make k8s-build` builds both images straight into minikube as
`ucenik-backend:local` / `ucenik-frontend:local`. The overlay points at GHCR,
so to run them, temporarily set the two `images:` entries in
`overlays/local/kustomization.yaml` to `newName: ucenik-backend` /
`ucenik-frontend` and `newTag: local`, then `make k8s-apply`. After a
rebuild, `rollout restart` the Deployments - `:local` doesn't change either.

## How a request travels - worked example

Say the browser loads a subject's documents:

1. The browser calls `http://api.ucenik.localhost:8080/subjects/42/documents`.
   (`NEXT_PUBLIC_API_URL` is baked into the frontend image when it's built -
   see "Not done yet": the GHCR image currently gets it from the repo's
   GitHub variables, not this local URL.)
2. `*.localhost` -> 127.0.0.1:8080 -> `kubectl port-forward` -> the
   **ingress-nginx controller** pod (namespace `ingress-nginx`).
3. The controller reads `overlays/local/ingress.yaml`: host
   `api.ucenik.localhost` -> Service `api`, port 8000.
4. The **NetworkPolicy** `allow-from-ingress-controller` lets that connection
   in. Everything else in the namespace is closed by `default-deny-ingress`.
5. Service `api` forwards to the `api` pod. The pod reads documents from
   `mongodb:27017`, which works because `data-stores-from-backend` allows
   api/worker -> data stores.

If the frontend pod tried to connect to `mongodb:27017` directly, the
connection would just hang and time out: no policy allows frontend -> mongodb.
You can test that:

```bash
kubectl --context ucenik -n ucenik exec deploy/frontend -- \
  node -e "require('net').connect(27017,'mongodb').on('connect',()=>console.log('OPEN')).setTimeout(3000,()=>{console.log('BLOCKED');process.exit()})"
```

## Configuration and secrets

Two sources, both injected as environment variables (the same names as
`.env.example`, so the Python settings classes need no changes):

| What | Where | Example |
|---|---|---|
| Non-secret settings | `configMapGenerator` in `base/kustomization.yaml`, overridden per overlay | `REDIS_URL=redis://redis:6379` |
| Secrets | `overlays/local/secrets.env` -> `secretGenerator` | `JWT_SECRET`, `MONGO_PASSWORD`, `GROQ_API_KEY` |
| Image pull login | `overlays/local/ghcr-dockerconfig.json` -> `secretGenerator` | see below |

Both files are gitignored and provisioned by hand on each machine (they live
at that same path on the VPS). For a new machine, start from the committed
templates:

```bash
cd k8s/overlays/local
cp secrets.env.example secrets.env   # replace each change-me, e.g. with: openssl rand -hex 24
chmod 600 secrets.env
```

- Each pod gets **only the secret keys it uses** (e.g. only `llm-proxy` gets
  `GROQ_API_KEY`), listed one by one under `env:`.
- `MONGODB_URL` is composed in the manifest:
  `mongodb://$(MONGO_USERNAME):$(MONGO_PASSWORD)@mongodb:27017/...`. Kubernetes
  fills in `$(...)` from variables defined earlier in the same list, so the
  password exists in one place only.
- Generated names get a content hash (`ucenik-secrets-64dk8kc289`). Edit
  `secrets.env`, run `make k8s-apply`, and the name changes, so every pod
  using it restarts with the new values. A plain Secret edit would leave
  running pods on the old values.

To add an LLM key: put `GROQ_API_KEY=...` (or `HF_API_KEY`) in
`overlays/local/secrets.env` and run `make k8s-apply`.

### The image pull secret (`ghcr-secret`)

The cluster logs in to GHCR with a Secret of type
`kubernetes.io/dockerconfigjson`. base adds `imagePullSecrets: [ghcr-secret]`
to every Deployment; the overlay's `secretGenerator` builds the Secret from
`ghcr-dockerconfig.json` and kustomize renames the Deployments' reference to
the hashed name (`ghcr-secret-<hash>`).

The file is Docker's login format,
`{"auths":{"ghcr.io":{"username":…,"password":…,"auth":base64("user:token")}}}`.
kubectl can write it for you from a GitHub token with the `read:packages`
scope (`read -s` keeps the token out of your shell history):

```bash
read -rsp 'GHCR token: ' GHCR_KEY; echo
kubectl create secret docker-registry x \
  --docker-server=ghcr.io --docker-username=danilokujacic --docker-password="$GHCR_KEY" \
  --dry-run=client -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d \
  > k8s/overlays/local/ghcr-dockerconfig.json
chmod 600 k8s/overlays/local/ghcr-dockerconfig.json
unset GHCR_KEY
```

(`--dry-run=client` only prints the Secret; nothing is sent to the cluster.)
New token: rewrite the file, `make k8s-apply`.

**Don't change `MONGO_PASSWORD` after the first start.** Mongo only reads it
when its data volume is empty, so changing it later locks the app out. To
start over, delete the volume: `kubectl --context ucenik -n ucenik delete
statefulset/mongodb pvc/data-mongodb-0`, then `make k8s-apply`.

## Data

Each data store is a StatefulSet with a PersistentVolumeClaim
(`data-mongodb-0`, `data-minio-0`, ...). Data survives pod restarts,
`kubectl delete pod`, and `make k8s-down`. Only deleting the PVC or the
cluster (`make k8s-delete`) loses it.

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
   builds, Trivy scans and the backend tests' testcontainers all use it.

Two things differ from GitHub-hosted runners:

- **The disk is not wiped between runs.** The build jobs delete their local
  images after pushing; still run `docker system prune` now and then.
- **The repo is public.** A PR from a fork would run a stranger's code on
  this machine, so `k8s-validate.yml` (the only workflow with a
  `pull_request` trigger) sends fork PRs to a GitHub-hosted VM instead. Also
  keep **Settings → Actions → General → "Require approval for all external
  contributors"** on.

## Not done yet

- **Separate stage/prod overlays.** Both `X.Y.Z` and `X.Y.Z-rc.N` tags deploy
  the `local` overlay to whatever `SSH_HOST` the GitHub environment points
  at. Next: `overlays/prod` and `overlays/stage` (real hostname, TLS via
  cert-manager, pull secret from Sealed Secrets / External Secrets instead of
  a file), with the deploy job passing `OVERLAY=<env>`.
- **Frontend API URL per environment.** `NEXT_PUBLIC_API_URL` is compiled into
  the frontend bundle at build time, from the repo's GitHub variables. So the
  GHCR frontend image calls that URL, not `api.ucenik.localhost:8080`, and one
  image can't serve both stage and prod. Options: build one frontend image
  per environment, or have the frontend read the API URL at runtime.
- **Backups.** `backup/*.sh` ran as compose services; they should become
  CronJobs.
- **Logs/metrics.** Loki/Promtail/Grafana are still compose-only.
- **Ingress controller choice for prod.** Locally this uses minikube's
  ingress-nginx addon. The ingress-nginx project has been retired upstream, so
  a production cluster should use a maintained controller (e.g. Traefik or
  a Gateway API implementation). Only `overlays/*/ingress.yaml` and
  `networkpolicy-ingress.yaml` depend on that choice.
