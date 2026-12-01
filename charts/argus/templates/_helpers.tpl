{{/*
Image ref. Default: upstream ref as-is. If .Values.imageRegistry is set,
rewrite to <registry>/argus/<basename:tag> (matches deploy/images.txt ACR import).
Usage: {{ include "argus.image" (list $ "repo/name:tag") }}
*/}}
{{- define "argus.image" -}}
{{- $root := index . 0 -}}
{{- $ref := index . 1 -}}
{{- if $root.Values.imageRegistry -}}
{{- printf "%s/argus/%s" (trimSuffix "/" $root.Values.imageRegistry) (base $ref) -}}
{{- else -}}
{{- $ref -}}
{{- end -}}
{{- end -}}

{{/*
Common labels
*/}}
{{- define "argus.labels" -}}
app.kubernetes.io/part-of: argus
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
Secret value for mode=generate: reuse the live value on upgrade, else random.
Usage: {{ include "argus.genSecret" (list $ "secret-name" "KEY") }}  -> base64
*/}}
{{- define "argus.genSecret" -}}
{{- $root := index . 0 -}}
{{- $name := index . 1 -}}
{{- $key := index . 2 -}}
{{- $existing := lookup "v1" "Secret" $root.Release.Namespace $name -}}
{{- if and $existing $existing.data (hasKey $existing.data $key) -}}
{{- index $existing.data $key -}}
{{- else -}}
{{- randAlphaNum 40 | b64enc -}}
{{- end -}}
{{- end -}}

{{/*
ServiceNow Incident Table API URL (paging + correlation).
*/}}
{{- define "argus.servicenowUrl" -}}
{{- if .Values.paging.servicenowUrl -}}
{{- .Values.paging.servicenowUrl -}}
{{- else if .Values.paging.servicenowMock.enabled -}}
{{- printf "http://argus-servicenow-mock.%s.svc.cluster.local:8088/api/now/table/incident" .Release.Namespace -}}
{{- else -}}
{{- fail "paging/correlation enabled: set paging.servicenowUrl or paging.servicenowMock.enabled=true" -}}
{{- end -}}
{{- end -}}
