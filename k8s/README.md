# Kubernetes

The whole stack - frontend, API, Celery worker, LLM proxy, embedding
service, and Mongo/Redis/Chroma/MinIO - as one **Helm chart**. Local
development still uses `docker compose up` for infra plus the app on your
host (root README); this folder is for running everything containerized.

Two environments, both deployed with the same chart:

| Environment | Where | Namespace | Host | Deployed by |
|---|---|---|---|---|
| **development** | minikube locally, and the VPS | `ucenik-dev` | `ucenik.local` | `X.Y.Z-rc.N` tags |
| **production** | the same VPS's cluster | `ucenik-prod` | `ucenik.example.com` (TODO) | `X.Y.Z` tags |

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
   secrets.env, ghcr-dockerconfig.json      --set-file          (Kustomize: secretGenerator)
   --set-string image.tag=1.4.0             make k8s-deploy     (Kustomize: images.newTag)
   ```

   So to give development 2 API replicas, add `api: { replicas: 2 }` to
   `environments/development/values.yaml`. The chart doesn't change.

3. **A release is a numbered history.** `helm upgrade` creates revision N+1
   of the release `ucenik` and remembers exactly what it sent (stored as a
   Secret in the namespace). `helm history` lists the revisions, and
   `helm rollback ucenik 3` sends revision 3's manifests again.

To see exactly what would be sent, without touching the cluster:

```bash
make k8s-template | less        # careful: prints the Secrets too (base64)
```

## Running it locally

Needs Docker, minikube and [helm](https://helm.sh/docs/intro/install/) (v4).
The cluster takes 8GB RAM / 6 CPUs, mostly for the embedding service (BGE-M3
alone is ~2.5GB).

Before the first apply, two gitignored files must be in
`k8s/environments/development/`. Nothing in the repo creates them (see
[Configuration and secrets](#configuration-and-secrets)):

- `secrets.env` - app credentials
- `ghcr-dockerconfig.json` - the login for pulling our private GHCR images

```bash
make k8s-up        # 1. start a minikube cluster (profile "ucenik") with Calico + ingress-nginx
make k8s-apply     # 2. helm upgrade --install the chart into namespace ucenik-dev
make k8s-status    # 3. watch pods until everything is Running and READY 1/1
make k8s-forward   # 4. (leave running) expose the ingress on localhost:8080
```

If a file is missing, step 2 fails before touching the cluster, with
`open k8s/environments/development/secrets.env: no such file or directory`.

The Ingress serves everything on host `ucenik.local` (`ingress.host` in
`environments/development/values.yaml`), split by path:

```
http://ucenik.local/api/...   -> api        (longest prefix wins)
http://ucenik.local/...       -> frontend
```

Add `127.0.0.1 ucenik.local` to `/etc/hosts` and open
<http://ucenik.local:8080> in the browser. Or test the API with curl:

```bash
curl -i -H 'Host: ucenik.local' http://localhost:8080/api/
# HTTP/1.1 404 Not Found ... {"detail":"Not Found"}
```

That JSON 404 comes from FastAPI, so the request went all the way through
ingress -> Service -> api pod. An HTML 404 would be nginx saying no Ingress
rule matched the host.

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

The same image on `ucenik.local` calls `http://ucenik.local/api/...`, the dev
API. The planner WebSocket works the same way: `/api` is resolved against the
page, giving `wss://ucenik.example.com/api/ws/plans/<id>`
(`frontend/src/lib/api/client.ts`).

The prefix is needed because the API and the frontend share path names: the
frontend's page `/subjects/42` and the API's `/subjects/42` would otherwise
collide.

Swagger (`/docs`) is off: the chart's default `config.ENVIRONMENT` is
`production`. To turn it on for development, add this to
`environments/development/values.yaml` and `make k8s-apply`:

```yaml
config:
  ENVIRONMENT: development
```

Seed the demo users (`teacher@ucenik.dev` / `student@ucenik.dev`, password
`ucenik123`) the same way as in the root README, but inside the api pod:

```bash
kubectl --context ucenik -n ucenik-dev exec deploy/ucenik-api -- uv run ucenik-seed
```

Stop with `make k8s-down` (keeps data) or `make k8s-delete` (deletes the
cluster and **all data in it**).

### Which version runs: releases

A release is **one version number** for three artifacts, all in GHCR:

```
ghcr.io/danilokujacic/ucenik:1.4.0            backend image
ghcr.io/danilokujacic/ucenik-frontend:1.4.0   frontend image
ghcr.io/danilokujacic/charts/ucenik:1.4.0     the Helm chart (OCI artifact)
```

The chart picks its images by itself: `image.tag` is empty by default, which
means "the chart's `appVersion`", and a release packages the chart with
`--app-version 1.4.0`. So installing chart 1.4.0 runs images 1.4.0, and the
version in `helm history` says which templates *and* which images run.

Git stays the source (you edit `k8s/ucenik/`); the registry holds the
released, immutable copies, the same split as for the images.

```bash
git tag 1.4.0 && git push --tags      # CI: tag images, publish chart, deploy (deploy.yml)
```

What happens, step by step:

1. `deploy.yml` runs on the tag (`X.Y.Z` = prod, `X.Y.Z-rc.N` = stage).
2. **tag-image**: for each image it finds the build CI already made on main
   for that commit and adds the tag `1.4.0` to it. Nothing is rebuilt. If the
   tagged commit didn't change the frontend, the frontend's newest build is
   used instead, as long as no frontend file changed since. If one did (build
   still running or failed), the job fails; re-run it once the build is green.
3. **publish-chart**: `helm lint`, then
   `helm package k8s/ucenik --version 1.4.0 --app-version 1.4.0` and
   `helm push` to `oci://ghcr.io/danilokujacic/charts`.
4. **deploy**: SSHes into the VPS and runs
   `helm upgrade --install ucenik oci://ghcr.io/danilokujacic/charts/ucenik --version 1.4.0 ...`
   with the environment's `values.yaml` (sent from the tagged commit) and the
   VPS's own secret files. Helm renders the 4 backend Deployments with
   `ghcr.io/danilokujacic/ucenik:1.4.0` and the frontend with
   `ghcr.io/danilokujacic/ucenik-frontend:1.4.0`.
5. Kubernetes sees a different image in the pod templates and does a rolling
   update: new pod up and ready, then the old one removed. The StatefulSets
   (data stores) don't change, so they keep running.
6. `--wait` makes Helm block until every Deployment and StatefulSet is ready
   again. If that takes over 15 minutes (e.g. `ImagePullBackOff`), the command
   fails and the revision is marked `failed`.

| Tag | GitHub environment | Environment values | Namespace |
|---|---|---|---|
| `1.4.0-rc.1` | `stage` | `environments/development/values.yaml` | `ucenik-dev` |
| `1.4.0` | `prod` | `environments/production/values.yaml` | `ucenik-prod` |

Turn on **Required reviewers** for the `prod` environment (Settings →
Environments → prod), so a production deploy waits for your approval.

#### What the VPS needs

No git checkout: it only pulls the chart. The deploy job needs:

- `helm` (v4) on the SSH user's `PATH`, and the kubectl context
  `ucenik` (or set the repo variable `K8S_CONTEXT` to the context's name)
- in `DEPLOY_PATH/k8s/environments/<development|production>/`, by hand:
  `secrets.env` and `ghcr-dockerconfig.json`. The GHCR token in the latter
  needs `read:packages`. It's used twice: by the cluster to pull images, and
  by helm (`--registry-config`) to pull the chart.

One `DEPLOY_PATH` serves both environments: a deploy only reads from it.

#### By hand, without CI

Deploy a released version on the VPS (what the deploy job runs):

```bash
cd "$DEPLOY_PATH"
d=k8s/environments/production
helm upgrade --install ucenik oci://ghcr.io/danilokujacic/charts/ucenik --version 1.4.0 \
  --kube-context ucenik -n ucenik-prod --registry-config $d/ghcr-dockerconfig.json \
  -f production-values.yaml \
  --set-file secretsEnv=$d/secrets.env --set-file ghcrDockerConfig=$d/ghcr-dockerconfig.json --wait
```

(`production-values.yaml`: a copy of `k8s/environments/production/values.yaml`
from the same tag.) To look inside a released chart:
`helm pull oci://ghcr.io/danilokujacic/charts/ucenik --version 1.4.0 --untar`.

Locally, `make k8s-deploy` uses the chart straight from `k8s/ucenik/` and
sets the image tag with `--set-string image.tag`:

```bash
make k8s-deploy VERSION=1.4.0                      # development, namespace ucenik-dev
make k8s-deploy VERSION=1.4.0 K8S_ENV=production   # production, namespace ucenik-prod
```

`K8S_ENV` picks the folder in `environments/` and, through the Makefile's
`K8S_NS_<env>` lines, the namespace. `K8S_CONTEXT` picks the cluster
(default `ucenik`, the minikube profile).

#### History and rollback

Nothing in the repo is edited by a deploy. What's deployed lives in the
release history:

```bash
make k8s-history
# REVISION  CHART          STATUS      DESCRIPTION
# 4         ucenik-1.3.0   superseded  Upgrade complete
# 5         ucenik-1.4.0   deployed    Upgrade complete
```

Rollback: re-run the deploy job of the old tag's workflow run (GitHub →
Actions), or on the VPS `helm --kube-context ucenik -n ucenik-prod rollback
ucenik 4`, which re-sends revision 4 exactly: chart 1.3.0, images 1.3.0, and
that revision's config and secrets.

A plain `make k8s-apply` (e.g. after editing `secrets.env`) keeps the tag
that's running: the Makefile reads it off the `ucenik-api` Deployment and
passes it as `VERSION`. On an empty cluster it falls back to the chart's
`appVersion`, `latest`.

`latest` is pushed by CI on every push to main, but `helm upgrade` can't see a
change in it (the text `latest` stays the same), so after a new main build
you'd need `kubectl --context ucenik -n ucenik-dev rollout restart deploy`.
That's the reason to use version tags.

### Testing code you haven't pushed

`make k8s-build` builds both images straight into minikube as
`ucenik-backend:local` / `ucenik-frontend:local`. Point the release at them
with values flags, no file edits:

```bash
make k8s-apply VERSION=local HELM_FLAGS="--set image.repository=ucenik-backend \
  --set frontend.image.repository=ucenik-frontend --set image.pullPolicy=Never"
```

(`Never` = use the image already on the node; don't try to pull it.) After a
rebuild, `rollout restart` the Deployments, because `:local` doesn't change
either. Go back with `make k8s-deploy VERSION=<a release>`: that leaves out
the `--set` flags, so `image.repository` returns to the chart default.

## How a request travels: worked example

Say the browser fetches a subject's documents:

1. It calls `http://ucenik.local/api/subjects/42/documents` (locally:
   `curl -H 'Host: ucenik.local' http://localhost:8080/api/subjects/42/documents`).
2. `kubectl port-forward` (from `make k8s-forward`) passes it to the
   **ingress-nginx controller** pod (namespace `ingress-nginx`).
3. The controller reads `templates/network/ingress.yaml`: host `ucenik.local`,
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
| Secrets | `environments/<env>/secrets.env` -> `--set-file secretsEnv=...` | Secret `ucenik-secrets` |
| Image pull login | `environments/<env>/ghcr-dockerconfig.json` -> `--set-file ghcrDockerConfig=...` | Secret `ghcr-secret` |

Both secret files are gitignored and provisioned by hand on each machine
(they live at that same path on the VPS). For a new machine, start from the
committed templates:

```bash
cd k8s/environments/development
cp secrets.env.example secrets.env   # replace each change-me, e.g. with: openssl rand -hex 24
chmod 600 secrets.env
```

- `--set-file` hands Helm the file's whole content as one string value.
  `templates/secrets.yaml` splits it into lines, skips blanks and `#`
  comments, splits each line at its first `=`, and base64-encodes the values
  into the Secret. So the file format is the same one Kustomize used.
- Each pod gets **only the secret keys it uses** (e.g. only `llm-proxy` gets
  `GROQ_API_KEY`), listed one by one under `env:`.
- `MONGODB_URL` is composed in the manifest:
  `mongodb://$(MONGO_USERNAME):$(MONGO_PASSWORD)@mongodb:27017/...`. Kubernetes
  fills in `$(...)` from variables defined earlier in the same list, so the
  password exists in one place only.
- **Changing a value restarts the pods that use it.** Every pod template has
  annotations `checksum/config` / `checksum/secrets`: a SHA-256 of the
  rendered ConfigMap / Secret. Edit `secrets.env`, `make k8s-apply`, and the
  hash changes. A changed pod template means a rollout, so the pods restart
  with the new values. (Without it, running pods would keep the old values
  until something else restarted them. Kustomize got the same effect by
  putting a hash in the Secret's name.)

To add an LLM key: put `GROQ_API_KEY=...` (or `HF_API_KEY`) in
`environments/development/secrets.env` and run `make k8s-apply`.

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
New token: rewrite the file, `make k8s-apply`.

**Don't change `MONGO_PASSWORD` after the first start.** Mongo only reads it
when its data volume is empty, so changing it later locks the app out. To
start over, delete the volume: `kubectl --context ucenik -n ucenik-dev delete
statefulset/mongodb pvc/data-mongodb-0`, then `make k8s-apply`.

## Data

Each data store is a StatefulSet with a PersistentVolumeClaim
(`data-mongodb-0`, `data-minio-0`, ...). Data survives pod restarts,
`kubectl delete pod`, deleting the StatefulSet, `helm uninstall` and
`make k8s-down`: the PVCs are created by the StatefulSets, not by Helm, so
Helm never deletes them. Only deleting the PVC or the cluster
(`make k8s-delete`) loses it.

## Migrating from Kustomize (one time per cluster)

Until December 2026 this folder was Kustomize (`k8s/base` + `k8s/overlays`),
applied with `kubectl apply -k`. Helm refuses to touch objects it didn't
create, so a namespace deployed that way needs this once: on your minikube
and on the VPS.

```bash
# 0. (VPS) get onto the new code. The last Kustomize deploy edited a tracked
#    file; restore it first, or the checkout refuses.
git restore k8s/overlays/development/kustomization.yaml
git checkout main && git pull

# 1. Install helm v4 (https://helm.sh/docs/intro/install/), and move the two
#    secret files to their new place.
mkdir -p k8s/environments/development
mv k8s/overlays/development/secrets.env \
   k8s/overlays/development/ghcr-dockerconfig.json k8s/environments/development/

# 2. Note the running tag: step 3 removes the Deployment it's read from.
kubectl -n ucenik-dev get deploy ucenik-api -o jsonpath='{.spec.template.spec.containers[0].image}'; echo

# 3. Delete what Kustomize created, EXCEPT the PVCs (pvc isn't in this list).
#    The data stores stop here; their data stays in the PVCs.
kubectl -n ucenik-dev delete deployment,statefulset,service,ingress,networkpolicy --all

# 4. Install the chart. The new StatefulSets find their PVCs by name
#    (data-mongodb-0, ...) and start on the existing data.
make k8s-deploy VERSION=<tag from step 2>

# 5. Remove Kustomize's hashed ConfigMap/Secrets, which nothing uses anymore.
kubectl -n ucenik-dev get configmap,secret      # the ones ending in -<10 chars>:
kubectl -n ucenik-dev delete configmap/ucenik-configmap-1-<hash> \
  secret/ucenik-secrets-<hash> secret/ghcr-secret-<hash>

# 6. Whatever is left in k8s/overlays/ is untracked leftovers (gitignored,
#    so possibly real secrets from an older layout). Look before deleting.
ls -la k8s/overlays/*/
```

Why delete and reinstall instead of letting Helm adopt the objects? Helm 4's
`--take-ownership` can adopt them, but kubectl stays registered as co-owner of
fields like `image`. The next normal deploy then fails with
`conflict with "kubectl-client-side-apply"`, and the old
`ghcr-secret-<hash>` reference stays in `imagePullSecrets` for good. Deleting
costs a minute of downtime and leaves the cluster exactly as a fresh install
would. Tested on a scratch minikube: a document written to Mongo before
step 3 was still there after step 4.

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
- **Ingress controller choice for prod.** Locally this uses minikube's
  ingress-nginx addon. The ingress-nginx project has been retired upstream, so
  a production cluster should use a maintained controller (e.g. Traefik or
  a Gateway API implementation). Only `ingress.className` and
  `templates/network/allow-from-ingress-controller.yaml` depend on that choice.
