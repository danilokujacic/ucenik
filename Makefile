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

# --- Kubernetes (k3s on the VPS) ---------------------------------------------
# The stack runs from the Helm chart in k8s/ucenik, installed by Argo CD on
# the VPS (versions are picked in the ucenik-k8s repo) - see k8s/README.md.
# Nothing here deploys: a `helm upgrade` by hand would be reverted by Argo.
# kubectl context of the VPS cluster: `ucenik`. Override it if yours has
# another name, e.g. K8S_CONTEXT=default with k3s's own k3s.yaml.
K8S_CONTEXT ?= ucenik
KUBECTL := kubectl --context $(K8S_CONTEXT)
# Which environment (k8s/environments/<K8S_ENV>/), and its namespace.
#   make k8s-status                        -> development, ucenik-dev
#   make k8s-status K8S_ENV=production     -> production, ucenik-prod
K8S_ENV ?= development
K8S_NS_development := ucenik-dev
K8S_NS_production := ucenik-prod
K8S_NS ?= $(K8S_NS_$(K8S_ENV))
K8S_ENV_DIR := k8s/environments/$(K8S_ENV)

.PHONY: k8s-template k8s-status k8s-forward

# Print the manifests for an environment, rendered the way Argo CD renders
# them (createSecrets=false: no Secrets, so nothing secret is printed).
# Needs no cluster. Optional: VERSION=1.4.0 sets the image tag.
k8s-template:
	@test -d $(K8S_ENV_DIR) -a -n "$(K8S_NS)" || { echo "unknown K8S_ENV=$(K8S_ENV)" >&2; exit 1; }
	helm template ucenik k8s/ucenik -n $(K8S_NS) -f $(K8S_ENV_DIR)/values.yaml \
		--set createSecrets=false $(if $(VERSION),--set-string image.tag=$(VERSION))

k8s-status:
	$(KUBECTL) -n $(K8S_NS) get pods,svc,pvc,ingress

# The ingress controller (k3s's Traefik) on localhost:8080, for a machine that
# can't reach the VPS's port 80 directly:
#   curl -i -H 'Host: ucenik.179.67.195.18.nip.io' http://localhost:8080/api/
k8s-forward:
	$(KUBECTL) -n kube-system port-forward svc/traefik 8080:80
