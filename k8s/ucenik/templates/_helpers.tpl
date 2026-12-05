{{/*
Named snippets reused by the templates: `include "name" .` pastes one in.
They start with _ so Helm doesn't render this file as a manifest itself.
*/}}

{{/*
Labels on every object's metadata. Only metadata - never selectors or pod
template labels: those stay `app.kubernetes.io/name: <x>`, exactly as the
Kustomize manifests had them, because a selector can't be changed on an
existing Deployment/StatefulSet.
*/}}
{{- define "ucenik.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: ucenik
{{- end }}

{{/*
The image tag: image.tag if set, else the chart's appVersion. A new tag in
the pod template is what rolls the pods.
*/}}
{{- define "ucenik.imageTag" -}}
{{- toString (.Values.image.tag | default .Chart.AppVersion) -}}
{{- end }}

{{/* The backend image (api, worker, llm-proxy, embedding all run it). */}}
{{- define "ucenik.image" -}}
image: {{ printf "%s:%s" .Values.image.repository (include "ucenik.imageTag" .) | quote }}
{{- with .Values.image.pullPolicy }}
imagePullPolicy: {{ . }}
{{- end }}
{{- end }}

{{/* The frontend image: its own repository, the same tag as the backend. */}}
{{- define "ucenik.frontendImage" -}}
image: {{ printf "%s:%s" .Values.frontend.image.repository (include "ucenik.imageTag" .) | quote }}
{{- with .Values.image.pullPolicy }}
imagePullPolicy: {{ . }}
{{- end }}
{{- end }}

{{/*
Pod annotations holding a hash of the ConfigMap / app Secret. Edit a value,
upgrade, the hash changes, the pod template changes, the pods restart with
the new values. (Kustomize did the same by putting the hash in the name.)
*/}}
{{- define "ucenik.configChecksum" -}}
checksum/config: {{ include (print $.Template.BasePath "/config.yaml") . | sha256sum }}
{{- end }}
{{- define "ucenik.secretsChecksum" -}}
checksum/secrets: {{ include (print $.Template.BasePath "/secrets.yaml") . | sha256sum }}
{{- end }}

{{/* One env var taken from the app Secret. Call with (list "NAME" "KEY"). */}}
{{- define "ucenik.secretEnv" -}}
- name: {{ index . 0 }}
  valueFrom: { secretKeyRef: { name: ucenik-secrets, key: {{ index . 1 }} } }
{{- end }}

{{/*
Secret env vars of api and worker - the same list for both: the worker loads
the same Settings(), which requires JWT_SECRET even though it never signs
tokens. `env` beats `envFrom` when both set the same name.
*/}}
{{- define "ucenik.backendSecretEnv" -}}
{{ include "ucenik.secretEnv" (list "JWT_SECRET" "JWT_SECRET") }}
{{ include "ucenik.secretEnv" (list "MONGO_USERNAME" "MONGO_USERNAME") }}
{{ include "ucenik.secretEnv" (list "MONGO_PASSWORD" "MONGO_PASSWORD") }}
# $(VAR) is filled in by Kubernetes from vars defined above in this list, so
# the password lives only in the Secret. Keep it URL-safe.
- name: MONGODB_URL
  value: mongodb://$(MONGO_USERNAME):$(MONGO_PASSWORD)@mongodb:27017/?authSource=admin
{{ include "ucenik.secretEnv" (list "S3_ACCESS_KEY" "S3_ACCESS_KEY") }}
{{ include "ucenik.secretEnv" (list "S3_SECRET_KEY" "S3_SECRET_KEY") }}
{{ include "ucenik.secretEnv" (list "LLM_PROXY_API_KEY" "LLM_PROXY_API_KEY") }}
{{ include "ucenik.secretEnv" (list "EMBEDDING_SERVICE_API_KEY" "EMBEDDING_SERVICE_API_KEY") }}
{{- end }}
