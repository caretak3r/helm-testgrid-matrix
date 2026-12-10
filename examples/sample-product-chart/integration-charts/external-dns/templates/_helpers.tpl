{{- define "status-page.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
The release name alone, unless overridden: the Service is "<release>".
*/}}
{{- define "status-page.fullname" -}}
{{- default .Release.Name .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "status-page.selectorLabels" -}}
app.kubernetes.io/name: {{ include "status-page.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "status-page.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "status-page.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
ExternalDNS Service annotations. Fails the render when the toggle is on and
no hostname is set, so a misconfigured release never ships silently.
*/}}
{{- define "status-page.externalDNSAnnotations" -}}
{{- with .Values.externalDNS }}
{{- if .enabled }}
external-dns.alpha.kubernetes.io/hostname: {{ required "externalDNS.hostname is required when externalDNS.enabled=true" .hostname | quote }}
{{- if .ttl }}
external-dns.alpha.kubernetes.io/ttl: {{ .ttl | toString | quote }}
{{- end }}
{{- with .target }}
external-dns.alpha.kubernetes.io/target: {{ . | quote }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
