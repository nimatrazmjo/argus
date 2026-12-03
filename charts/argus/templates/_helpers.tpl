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
{{- $len := 40 -}}
{{- $suffix := "" -}}
{{- if gt (len .) 3 }}{{ $len = index . 3 }}{{ end -}}
{{- if gt (len .) 4 }}{{ $suffix = index . 4 }}{{ end -}}
{{- printf "%s%s" (randAlphaNum (int $len)) $suffix | b64enc -}}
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

{{/* Pod template for argus-retention Job / CronJob. */}}
{{- define "argus.retentionPod" -}}
metadata:
  labels:
    app.kubernetes.io/name: argus-retention
    app.kubernetes.io/part-of: argus
spec:
  restartPolicy: OnFailure
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 101
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: apply
      image: {{ include "argus.image" (list . .Values.clickhouse.serverImage) }}
      imagePullPolicy: IfNotPresent
      command: ["/bin/bash", "/etc/argus-retention/apply.sh"]
      env:
        - name: CH_HOST
          value: clickhouse-argus-clickhouse.{{ .Release.Namespace }}.svc.cluster.local
        {{- if .Values.tls.internal.enabled }}
        - name: CH_PORT
          value: "9440"
        - name: CH_CONFIG
          value: /etc/argus-retention/client.xml
        {{- end }}
        - name: CLICKHOUSE_PASSWORD
          valueFrom:
            secretKeyRef:
              name: argus-clickhouse-secret
              key: CLICKHOUSE_PASSWORD
      resources:
        requests: {cpu: 10m, memory: 64Mi}
        limits: {cpu: 200m, memory: 256Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - name: cfg
          mountPath: /etc/argus-retention
        - name: tmp
          mountPath: /tmp
        {{- include "argus.caMount" . | nindent 8 }}
  volumes:
    - name: cfg
      configMap:
        name: argus-retention
    - name: tmp
      emptyDir: {}
    {{- include "argus.caVolume" . | nindent 4 }}
{{- end }}

{{/*
Pod scheduling for stateful / critical Argus pods: (list $ "<app.kubernetes.io/name>").
(list $ "<name>" false) skips the data node pool.
Spreads replicas across nodes (hard or soft) and zones (soft), pins to the data
node pool when configured, sets the non-preempting PriorityClass.
*/}}
{{- define "argus.dataScheduling" -}}
{{- $ := index . 0 -}}
{{- $name := index . 1 -}}
{{- $s := $.Values.scheduling -}}
{{- $data := or (lt (len .) 3) (index . 2) -}}
{{- if $s.priorityClass.create }}
priorityClassName: {{ $s.priorityClass.name }}
{{- end }}
{{- if $data }}
{{- with $s.data.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $s.data.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}
affinity:
  podAntiAffinity:
    {{- if eq $s.antiAffinity "required" }}
    requiredDuringSchedulingIgnoredDuringExecution:
      - topologyKey: kubernetes.io/hostname
        labelSelector:
          matchLabels:
            app.kubernetes.io/name: {{ $name }}
    {{- else }}
    preferredDuringSchedulingIgnoredDuringExecution:
      - weight: 100
        podAffinityTerm:
          topologyKey: kubernetes.io/hostname
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: {{ $name }}
    {{- end }}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        app.kubernetes.io/name: {{ $name }}
{{- end }}

{{/* GOMEMLIMIT = 80% of a k8s memory limit ("512Mi", "2Gi") -> "<n>MiB". */}}
{{- define "argus.goMemLimit" -}}
{{- $m := toString . -}}
{{- $mi := 0 -}}
{{- if hasSuffix "Gi" $m }}{{ $mi = mul (trimSuffix "Gi" $m | int) 1024 }}
{{- else if hasSuffix "Mi" $m }}{{ $mi = trimSuffix "Mi" $m | int }}
{{- else }}{{ fail (printf "memory limit %q must end in Mi or Gi" $m) }}{{ end -}}
{{- div (mul $mi 80) 100 }}MiB
{{- end }}

{{- /* Ingress controller namespace(s); [] = any namespace. */}}
{{- define "argus.np.ingressFrom" -}}
{{- if .Values.networkPolicy.ingressNamespaces }}
- namespaceSelector:
    matchExpressions:
      - key: kubernetes.io/metadata.name
        operator: In
        values: {{ toJson .Values.networkPolicy.ingressNamespaces }}
{{- else }}
- namespaceSelector: {}
{{- end }}
{{- end }}

{{- /* ClickHouse native DSN for Go clients: (list $ "<password expr>" "<db or empty>").
TLS (tls.internal.enabled): 9440 + secure=true; CA via SSL_CERT_DIR (argus.caEnv). */}}
{{- define "argus.chDsn" -}}
{{- $ctx := index . 0 -}}
{{- $tls := $ctx.Values.tls.internal.enabled -}}
tcp://default:{{ index . 1 }}@clickhouse-argus-clickhouse.{{ $ctx.Release.Namespace }}.svc.cluster.local:{{ ternary 9440 9000 $tls }}{{ with index . 2 }}/{{ . }}{{ end }}{{ if $tls }}?secure=true{{ end }}
{{- end }}

{{- /* Go clients trust the internal CA on top of system roots. */}}
{{- define "argus.caEnv" -}}
{{- if .Values.tls.internal.enabled -}}
- name: SSL_CERT_DIR
  value: /etc/ssl/certs:/etc/argus-ca
{{- end }}
{{- end }}
{{- define "argus.caMount" -}}
{{- if .Values.tls.internal.enabled -}}
- name: argus-ca
  mountPath: /etc/argus-ca
  readOnly: true
{{- end }}
{{- end }}
{{- define "argus.caVolume" -}}
{{- if .Values.tls.internal.enabled -}}
- name: argus-ca
  secret:
    secretName: argus-tls
    items: [{key: ca.crt, path: ca.crt}]
{{- end }}
{{- end }}

{{- /* clickhouse-client config: TLS to 9440, CA + hostname verified. */}}
{{- define "argus.chClientConfig" -}}
<config>
  <secure>true</secure>
  <port>9440</port>
  <openSSL>
    <client>
      <caConfig>/etc/argus-ca/ca.crt</caConfig>
      <loadDefaultCAFile>false</loadDefaultCAFile>
      <verificationMode>strict</verificationMode>
      <extendedVerification>true</extendedVerification>
      <disableProtocols>sslv2,sslv3,tlsv1,tlsv1_1</disableProtocols>
      <invalidCertificateHandler><name>RejectCertificateHandler</name></invalidCertificateHandler>
    </client>
  </openSSL>
</config>
{{- end }}
