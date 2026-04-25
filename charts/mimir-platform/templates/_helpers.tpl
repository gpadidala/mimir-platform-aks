{{/* vim: set filetype=mustache: */}}
{{/*
Common helpers for mimir-platform umbrella chart.
*/}}

{{- define "mimir-platform.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "mimir-platform.fullname" -}}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- printf "%s" $name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "mimir-platform.namespace" -}}
{{- default .Release.Namespace .Values.platform.namespace }}
{{- end }}

{{- define "mimir-platform.labels" -}}
app.kubernetes.io/name: {{ include "mimir-platform.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: mimir-platform
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
mimir-platform/cluster: {{ .Values.platform.clusterLabel | quote }}
{{- end }}

{{- define "mimir-platform.selectorLabels" -}}
app.kubernetes.io/name: {{ include "mimir-platform.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "mimir-platform.kedaPromAddress" -}}
{{- default "http://mimir-query-frontend.mimir.svc:8080/prometheus" .Values.kedaQuerySource.prometheusAddress }}
{{- end }}
