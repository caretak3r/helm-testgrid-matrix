{{- define "catalog-api.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-catalog-api" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "catalog-api.selectorLabels" -}}
app.kubernetes.io/name: catalog-api
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "catalog-api.labels" -}}
{{ include "catalog-api.selectorLabels" . }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "catalog-api.gatewayName" -}}
{{- if .Values.gateway.create -}}
{{- include "catalog-api.fullname" . -}}
{{- else -}}
{{- required "gateway.parentRef.name is required when gateway.enabled=true and gateway.create=false" .Values.gateway.parentRef.name -}}
{{- end -}}
{{- end -}}
