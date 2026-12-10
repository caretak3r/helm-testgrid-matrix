{{- define "storefront.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "storefront.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "storefront.selectorLabels" -}}
app.kubernetes.io/name: {{ include "storefront.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "storefront.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{ include "storefront.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* Labels for Prometheus Operator objects: chart labels plus monitoring.labels. */}}
{{- define "storefront.monitoringLabels" -}}
{{ include "storefront.labels" . }}
{{- with .Values.monitoring.labels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* Shared pod containers: nginx serves the app, the exporter reads stub_status. */}}
{{- define "storefront.containers" -}}
- name: nginx
  image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"
  imagePullPolicy: {{ .Values.image.pullPolicy }}
  ports:
    - name: http
      containerPort: {{ .Values.web.port }}
  readinessProbe:
    httpGet: {path: /healthz, port: http}
  livenessProbe:
    httpGet: {path: /healthz, port: http}
  volumeMounts:
    - name: nginx-conf
      mountPath: /etc/nginx/conf.d
      readOnly: true
  resources:
    {{- toYaml .Values.resources.nginx | nindent 4 }}
- name: exporter
  image: "{{ .Values.exporter.image.repository }}:{{ .Values.exporter.image.tag }}"
  imagePullPolicy: {{ .Values.exporter.image.pullPolicy }}
  args:
    - --nginx.scrape-uri=http://127.0.0.1:8081/stub_status
    - --web.listen-address=:{{ .Values.exporter.port }}
  ports:
    - name: metrics
      containerPort: {{ .Values.exporter.port }}
  readinessProbe:
    httpGet: {path: /metrics, port: metrics}
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities: {drop: [ALL]}
  resources:
    {{- toYaml .Values.resources.exporter | nindent 4 }}
{{- end }}
