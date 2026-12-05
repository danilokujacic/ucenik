# Local dev process runners. Each backend service (main API, Celery worker,
# LLM proxy, embedding service) runs as its own foreground process in its
# own terminal - see README.md for the main API (`uv run fastapi dev`, not
# duplicated here since it's the one already documented there). These wrap
# the exact commands documented in workers/celery_app.py's,
# llm_proxy/main.py's, and embedding_service/main.py's own docstrings, so
# there's one obvious way to start them instead of everyone retyping (and
# inevitably drifting from) the same long command.

.PHONY: celery llm-proxy embedding-service

celery:
	./scripts/run-celery.sh

llm-proxy:
	./scripts/run-llm-proxy.sh

embedding-service:
	./scripts/run-embedding-service.sh

# --- Local Kubernetes (minikube) ---------------------------------------------
# Whole stack on a local cluster, deployed with the Helm chart in k8s/ucenik -
# see k8s/README.md for the walkthrough.
# Separate minikube profile so it never touches your default `minikube`
# cluster. Docker runtime (so `minikube docker-env` works and images are built
# straight into the node), Calico (so NetworkPolicies are actually enforced).
K8S_PROFILE := ucenik
# kubectl context to deploy to: the minikube profile locally. Override it
# where the cluster's context has another name, e.g. K8S_CONTEXT=default on k3s.
K8S_CONTEXT ?= $(K8S_PROFILE)
KUBECTL := kubectl --context $(K8S_CONTEXT)
HELM := helm --kube-context $(K8S_CONTEXT)
# Which environment to deploy (k8s/environments/<K8S_ENV>/), and the
# namespace it goes in. One Helm release, `ucenik`, per namespace.
#   make k8s-deploy VERSION=1.4.0                      -> development, ucenik-dev
#   make k8s-deploy VERSION=1.4.0 K8S_ENV=production   -> production, ucenik-prod
K8S_ENV ?= development
K8S_NS_development := ucenik-dev
K8S_NS_production := ucenik-prod
K8S_NS ?= $(K8S_NS_$(K8S_ENV))
K8S_RELEASE := ucenik
K8S_ENV_DIR := k8s/environments/$(K8S_ENV)

# Chart defaults, then the environment's overrides, then the two gitignored,
# hand-provisioned secret files (see k8s/README.md) as file contents.
HELM_VALUES = -f $(K8S_ENV_DIR)/values.yaml \
	--set-file secretsEnv=$(K8S_ENV_DIR)/secrets.env \
	--set-file ghcrDockerConfig=$(K8S_ENV_DIR)/ghcr-dockerconfig.json

# Image tag the api currently runs (empty on a fresh cluster), so a plain
# `make k8s-apply` (e.g. after editing secrets.env) keeps the deployed
# release instead of falling back to the chart's default `latest`.
RUNNING_VERSION = $(shell $(KUBECTL) -n $(K8S_NS) get deploy ucenik-api \
	-o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | sed 's/.*://')
VERSION ?= $(RUNNING_VERSION)

.PHONY: k8s-up k8s-build k8s-template k8s-apply k8s-deploy k8s-history k8s-status k8s-forward k8s-down k8s-delete

k8s-up:
	minikube start -p $(K8S_PROFILE) --driver=docker --container-runtime=docker \
		--cni=calico --memory=8g --cpus=6 --addons=ingress

# Builds into minikube's own Docker daemon (eval docker-env), not your host's.
k8s-build:
	eval $$(minikube -p $(K8S_PROFILE) docker-env) && \
		docker build -t ucenik-backend:local . && \
		docker build -t ucenik-frontend:local \
			--build-arg NEXT_PUBLIC_API_URL=/api frontend

# Print the manifests Helm would send, without touching the cluster.
# Careful: that includes the Secrets (base64, not encrypted).
k8s-template:
	@test -d $(K8S_ENV_DIR) -a -n "$(K8S_NS)" || { echo "unknown K8S_ENV=$(K8S_ENV)" >&2; exit 1; }
	helm template $(K8S_RELEASE) k8s/ucenik -n $(K8S_NS) $(HELM_VALUES) \
		$(if $(VERSION),--set-string image.tag=$(VERSION))

# Install or upgrade the release. Needs the environment's two secret files.
# HELM_FLAGS passes extra flags to helm (k8s-deploy uses it for --wait).
# A namespace first deployed with Kustomize needs the one-time steps in
# k8s/README.md ("Migrating from Kustomize") before this works.
k8s-apply:
	@test -d $(K8S_ENV_DIR) -a -n "$(K8S_NS)" || { echo "unknown K8S_ENV=$(K8S_ENV)" >&2; exit 1; }
	$(HELM) upgrade --install $(K8S_RELEASE) k8s/ucenik -n $(K8S_NS) --create-namespace \
		$(HELM_VALUES) $(if $(VERSION),--set-string image.tag=$(VERSION)) $(HELM_FLAGS)

# Deploy images that CI has already published to GHCR (deploy.yml tags both
# images when you push a git tag):  make k8s-deploy VERSION=1.4.0
# Uses the chart from this folder. CI's deploy job installs the released
# chart from oci://ghcr.io/danilokujacic/charts/ucenik instead (k8s/README.md).
# The new tag lands in the Deployments' pod template, and that change is what
# makes Kubernetes roll the pods. --wait blocks until every Deployment and
# StatefulSet is ready again (fails after 15m, e.g. on ImagePullBackOff).
k8s-deploy:
	@test -n "$(filter command line,$(origin VERSION))" || { echo "usage: make k8s-deploy VERSION=1.4.0" >&2; exit 1; }
	$(MAKE) k8s-apply VERSION=$(VERSION) HELM_FLAGS="--wait --timeout 15m $(HELM_FLAGS)"

# Every helm upgrade is a numbered revision; `helm rollback` goes back to one.
k8s-history:
	$(HELM) -n $(K8S_NS) history $(K8S_RELEASE)

k8s-status:
	$(KUBECTL) -n $(K8S_NS) get pods,svc,pvc,ingress

# Ingress host ucenik.local:  curl -i -H 'Host: ucenik.local' http://localhost:8080/api/
k8s-forward:
	$(KUBECTL) -n ingress-nginx port-forward svc/ingress-nginx-controller 8080:80

k8s-down:
	minikube stop -p $(K8S_PROFILE)

# Deletes the cluster *and all its data* (Mongo, MinIO, Chroma volumes).
k8s-delete:
	minikube delete -p $(K8S_PROFILE)
