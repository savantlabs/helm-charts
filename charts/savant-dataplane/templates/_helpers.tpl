{{- define "savant-dataplane.labels" -}}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
WIF audience for the GCP projected-token volume. Parses the audience field
out of savantConfig.controlPlane.credentialConfig so customers don't have
to duplicate it. Returns empty string when credentialConfig is not set
(e.g. when existingCredentialConfigMap is used instead — in that case the
audience must be declared separately via savantConfig.controlPlane.wifAudience).
*/}}
{{- define "savant-dataplane.wifAudience" -}}
{{- $audience := .Values.savantConfig.controlPlane.wifAudience | default "" -}}
{{- if and (eq $audience "") .Values.savantConfig.controlPlane.credentialConfig -}}
  {{- $audience = (.Values.savantConfig.controlPlane.credentialConfig | fromJson).audience -}}
{{- end -}}
{{- $audience -}}
{{- end -}}

{{/*
Render `replicas: N` only on first install (resource doesn't yet exist) or
when the caller opts back in via `force=true`. On a normal `helm upgrade`
the field is omitted so the live value — set by the Savant agent's k8s
client or `kubectl scale` — is preserved across upgrades.

Args (dict): ctx, kind, name, replicas, force
*/}}
{{- define "savant-dataplane.replicas" -}}
{{- $existing := lookup "apps/v1" .kind .ctx.Release.Namespace .name -}}
{{- if or (not $existing) .force -}}
replicas: {{ .replicas }}
{{- end -}}
{{- end -}}

{{/*
IRSA annotation block for a ServiceAccount whose pods need the customer IAM
role. Renders nothing unless cloudProvider is aws and a role ARN is set.
*/}}
{{- define "savant-dataplane.irsaAnnotations" -}}
{{- if and (eq .Values.savantConfig.cloudProvider "aws") .Values.savantConfig.aws.roleArn -}}
annotations:
  eks.amazonaws.com/role-arn: {{ .Values.savantConfig.aws.roleArn | quote }}
{{- end -}}
{{- end -}}

{{/*
Label selector for the Savant workloads in the release namespace: every pod
except the restricted ones (sandbox, tei, warm-pool placeholders and the egress
proxy), which have their own NetworkPolicies. An exclusion is used because the
pods the services create at run time carry no common label.
*/}}
{{- define "savant-dataplane.workloadSelector" -}}
matchExpressions:
  - key: savant.io/component
    operator: NotIn
    values: ["sandbox"]
  - key: app.kubernetes.io/component
    operator: NotIn
    values: ["tei", "egress-proxy"]
  - key: app
    operator: NotIn
    values: ["savant-warm-pool"]
{{- end -}}
