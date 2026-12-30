{{- define "ledger-api.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "ledger-api.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else if contains (include "ledger-api.name" .) .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name (include "ledger-api.name" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{- define "ledger-api.selectorLabels" -}}
app.kubernetes.io/name: {{ include "ledger-api.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "ledger-api.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{ include "ledger-api.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "ledger-api.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "ledger-api.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/* Secret that the driver syncs from the mounted object. Empty when sync is off. */}}
{{- define "ledger-api.syncedSecretName" -}}
{{- if and .Values.csiSecrets.enabled .Values.csiSecrets.syncSecret.enabled }}
{{- default (printf "%s-api-token" (include "ledger-api.fullname" .)) .Values.csiSecrets.syncSecret.name }}
{{- end }}
{{- end }}

{{- define "ledger-api.secretProviderClassName" -}}
{{- default (printf "%s-vault" (include "ledger-api.fullname" .)) .Values.csiSecrets.className }}
{{- end }}
