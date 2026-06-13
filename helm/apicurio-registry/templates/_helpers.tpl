{{/*
Expand the name of the chart.
*/}}
{{- define "apicurio-registry.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "apicurio-registry.fullname" -}}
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

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "apicurio-registry.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "apicurio-registry.labels" -}}
helm.sh/chart: {{ include "apicurio-registry.chart" . }}
{{ include "apicurio-registry.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "apicurio-registry.selectorLabels" -}}
app.kubernetes.io/name: {{ include "apicurio-registry.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "apicurio-registry.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "apicurio-registry.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
UI fullname / labels / selector labels.
Distinct app.kubernetes.io/name keeps the API Service selector from
matching UI pods (and vice versa) without mutating the existing
immutable API selectors.
*/}}
{{- define "apicurio-registry.ui.fullname" -}}
{{- printf "%s-ui" (include "apicurio-registry.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "apicurio-registry.ui.selectorLabels" -}}
app.kubernetes.io/name: {{ include "apicurio-registry.name" . }}-ui
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "apicurio-registry.ui.labels" -}}
helm.sh/chart: {{ include "apicurio-registry.chart" . }}
{{ include "apicurio-registry.ui.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Proxy fullname / labels / selector labels.
The proxy is a single-LoadBalancer nginx that fronts both the UI and the
API under one origin so the browser never makes a cross-origin call and
the public IP is decoupled from the API/UI Service IPs.
*/}}
{{- define "apicurio-registry.proxy.fullname" -}}
{{- printf "%s-proxy" (include "apicurio-registry.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "apicurio-registry.proxy.selectorLabels" -}}
app.kubernetes.io/name: {{ include "apicurio-registry.name" . }}-proxy
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "apicurio-registry.proxy.labels" -}}
helm.sh/chart: {{ include "apicurio-registry.chart" . }}
{{ include "apicurio-registry.proxy.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
