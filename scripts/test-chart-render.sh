#!/usr/bin/env bash
# scripts/test-chart-render.sh — Render-only checks for the per-env chart (no cluster).
# Needs: helm, helmfile.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
WORK="$(mktemp -d -t argus-render.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
# phase 3 (Okta gate) inputs shared by every real-env render
export ARGUS_OKTA_SSO_URL=https://okta.test/app/x/sso/saml ARGUS_OKTA_ISSUER=http://www.okta.com/x \
  ARGUS_OKTA_METADATA_URL=https://okta.test/app/x/sso/saml/metadata ARGUS_OKTA_GROUPS="argus-admins, argus-viewers" \
  ARGUS_KC_DB_HOST=pg.test.postgres.database.azure.com ARGUS_SIGNOZ_ADMIN_EMAIL=admin@agency.test \
  ARGUS_ALERT_EMAILS="ops@agency.test, oncall@agency.test" ARGUS_SMTP_HOST=smtp.agency.test ARGUS_SMTP_FROM=argus@agency.test ARGUS_SMTP_USER=argus \
  ARGUS_COLLECTOR_CLIENT_ID=coll-client ARGUS_BACKUP_ACCOUNT=stbk ARGUS_EVENTHUB_NAMESPACE=evh-test.servicebus.windows.net ARGUS_MONITOR_SUBSCRIPTION_ID=sub-test

PASS=0
ok()   { echo "  ok   $*"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $*" >&2; exit 1; }
has()  { grep -Eq -- "$2" "$1"; }

render() { # <env> <out>
  local env="$1" out="$2"
  if [ "$env" = default ]; then
    helmfile -l name=argus template --skip-deps 2>/dev/null > "$out"
  else
    ARGUS_CLUSTER_NAME="$env-aks" ARGUS_INGRESS_HOST="argus-$env.test" \
    ARGUS_CH_ALLOWED_CIDRS="10.10.0.0/16,10.20.0.0/16" ARGUS_INGRESS_CLASS="traefik-$env" \
    ARGUS_KV_NAME="kv-$env" ARGUS_KV_TENANT_ID="tenant" ARGUS_KV_CLIENT_ID="client" \
    ARGUS_BLOB_ACCOUNT="st" ARGUS_CH_CLIENT_ID="ch-client" \
      helmfile -e "$env" -l name=argus template --skip-deps 2>/dev/null > "$out"
  fi
  [ -s "$out" ] || fail "$env: empty render"
}

echo "== lint"
helm lint charts/argus >/dev/null 2>&1 && ok "helm lint" || fail "helm lint"

echo "== all envs"
for env in default dev staging prod; do
  out="$WORK/$env.yaml"; render "$env" "$out"
  has "$out" 'argus123|argus-agency-piv-cac|argus-rum-ingest-token-default|argus-paging-webhook-token-32b' \
    && fail "$env: repo default secret rendered" || ok "$env: no repo default secrets"
  has "$out" 'image: .*:latest' && fail "$env: :latest image" || ok "$env: images pinned"
  want_env=$([ "$env" = default ] && echo local || echo "$env")
  has "$out" "key: deployment.environment, value: \"$want_env\"" && ok "$env: env stamp = $want_env" || fail "$env: env stamp"
  # metrics pipeline must include redaction
  grep -A2 '^        metrics:$' "$out" | grep -q 'transform/redaction' && ok "$env: metrics redacted" || fail "$env: metrics not redacted"
  has "$out" 'k8sobjects' && ok "$env: k8s events receiver" || fail "$env: no k8s events"
  has "$out" 'varlibdockercontainers' && fail "$env: docker hostPath" || ok "$env: no docker hostPath"
done

echo "== real envs (dev/staging/prod)"
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  has "$out" '^kind: Secret$' && fail "$env: plain Secret rendered" || ok "$env: no plain Secrets"
  has "$out" '^kind: SecretProviderClass' && ok "$env: Key Vault SecretProviderClass" || fail "$env: no SecretProviderClass"
  for c in argus-aiops-llm argus-rum-collector argus-paging-gateway argus-servicenow-mock argus-correlation-engine argus-idp; do
    has "$out" "^  name: $c\$" && fail "$env: $c rendered" || true
  done
  ok "$env: llm/rum/paging/mock/correlation/mock-idp off"
  has "$out" "name: argus-sso-gateway\$" && fail "$env: demo sso gateway rendered" || ok "$env: no demo sso gateway"
  has "$out" '- 10.20.0.0/16' && ok "$env: ClickHouse networks from ARGUS_CH_ALLOWED_CIDRS" || fail "$env: CIDRs"
  has "$out" '"::/0"|- ::/0' && fail "$env: ::/0 despite ARGUS_CH_ALLOWED_CIDRS" || ok "$env: CIDR override replaces ::/0"
done
# default (no ARGUS_CH_ALLOWED_CIDRS) = all pods
out="$WORK/prod-nocidr.yaml"
( unset ARGUS_CH_ALLOWED_CIDRS; ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c ARGUS_BLOB_ACCOUNT=s ARGUS_CH_CLIENT_ID=x \
  helmfile -e prod -l name=argus template --skip-deps 2>/dev/null > "$out" )
has "$out" '- ::/0' && ok "prod: CIDRs default to all pods" || fail "prod: CIDR default"
for env in default prod; do
  f="$WORK/$env.yaml"
  grep -A6 'name: chi-service' "$f" | grep -q 'type: ClusterIP' && ok "$env: ClickHouse Service ClusterIP" || fail "$env: ClickHouse Service type"
done

echo "== storage / retention (phase 1)"
cfg() { awk "/^  tables.tsv:/,/^  columns.tsv:/" "$1"; }
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  has "$out" "^kind: StorageClass" && ok "$env: StorageClass" || fail "$env: StorageClass"
  [ "$(grep -c "storageClassName: argus-premium" "$out")" -ge 3 ] && ok "$env: PVCs on argus-premium" || fail "$env: PVC class"
  has "$out" "hostPath:" && grep -B3 "hostPath:" "$out" | grep -q pyroscope && fail "$env: pyroscope hostPath" || ok "$env: no pyroscope hostPath"
  has "$out" "^  name: argus-s3\$" && fail "$env: SeaweedFS rendered" || ok "$env: no SeaweedFS"
  has "$out" "^kind: CronJob" && has "$out" "name: argus-retention-r" && ok "$env: retention CronJob + Job" || fail "$env: retention"
  grep -A3 "^        traces:\$" "$out" | grep -q "exporters: \[otlp/signoz\]" && ok "$env: no raw default.otel_* copy" || fail "$env: raw export on"
done
# retention values per env (seconds): traces dev 3d, staging 7d, prod 30d->cold 7d
cfg "$WORK/dev.yaml"     | grep -q "signoz_index_v3	0	toDateTime(timestamp) + toIntervalSecond(259200)\$" && ok "dev: traces 3d" || fail "dev traces"
cfg "$WORK/staging.yaml" | grep -q "signoz_index_v3	0	toDateTime(timestamp) + toIntervalSecond(604800)\$" && ok "staging: traces 7d" || fail "staging traces"
cfg "$WORK/prod.yaml"    | grep -q "signoz_index_v3	1	toDateTime(timestamp) + toIntervalSecond(2592000), toDateTime(timestamp) + toIntervalSecond(604800) TO VOLUME .cold." && ok "prod: traces 30d, cold 7d" || fail "prod traces"
cfg "$WORK/prod.yaml"    | grep -q "samples_v4_agg_30m	1	toDateTime(unix_milli / 1000) + toIntervalSecond(34128000)" && ok "prod: rollup 395d" || fail "prod rollup"
grep -q "_retention_days	90" "$WORK/prod.yaml" && grep -q "_retention_days_cold	30" "$WORK/prod.yaml" && ok "prod: logs 90d, cold 30d" || fail "prod logs"
grep -q "_retention_days	7\$" "$WORK/dev.yaml" && ok "dev: logs 7d" || fail "dev logs"
has "$WORK/prod.yaml" "<use_workload_identity>true" && has "$WORK/prod.yaml" "serviceAccountName: clickhouse" && ok "prod: Blob cold tier via workload identity" || fail "prod azure cold"
has "$WORK/prod.yaml" "storage: 512Gi" && ok "prod: 512Gi hot disk" || fail "prod disk"
has "$WORK/dev.yaml" "storage.xml" && fail "dev: cold tier rendered" || ok "dev: no cold tier"
has "$WORK/default.yaml" "<tiered>" && has "$WORK/default.yaml" "<tiered_hot_cold>" && ok "local: tiered + tiered_hot_cold policies" || fail "local policies"

echo "== HA / guardrails (phase 2)"
P="$WORK/prod.yaml"; D="$WORK/dev.yaml"
has "$P" "^          replicasCount: 2\$" && ok "prod: 2 ClickHouse replicas" || fail "prod CH replicas"
has "$P" "^          replicasCount: 3\$" && ok "prod: 3 keepers" || fail "prod keepers"
[ "$(grep -c "chk-argus-keeper-keeper-cluster-0-[0-2]\$" "$P")" = 3 ] && ok "prod: CHI points at 3 keepers" || fail "prod keeper hosts"
has "$P" "<host>chi-argus-clickhouse-argus-cluster-0-1</host>" && has "$P" "<internal_replication>true" && ok "prod: cluster alias 2 replicas, internal_replication" || fail "prod cluster alias"
[ "$(grep -c "pdbMaxUnavailable: 1" "$P")" = 2 ] && ok "prod: operator PDBs maxUnavailable 1" || fail "prod pdb"
awk "/- name: clickhouse\$/{p=1} p&&/resources:/{for(i=0;i<7;i++){getline; print}; exit}" "$P" | tr -d " \n" | grep -q "limits:cpu:\"4\"memory:16Girequests:cpu:\"4\"memory:16Gi" && ok "prod: ClickHouse Guaranteed 4 CPU / 16Gi" || fail "prod CH resources"
[ "$(grep -c "requiredDuringSchedulingIgnoredDuringExecution" "$P")" -ge 3 ] && ok "prod: hard node anti-affinity (CH, keeper, gateway)" || fail "prod anti-affinity"
has "$P" "preemptionPolicy: Never" && [ "$(grep -c "priorityClassName: argus-critical" "$P")" = 4 ] && ok "prod: non-preempting PriorityClass on 4 workloads (CH, keeper, gateway, cluster collector)" || fail "prod priority"
has "$P" "mode: statefulset" && has "$P" "storage: file_storage/queue" && ok "prod: gateway persistent queue" || fail "prod gateway queue"
has "$P" "default/max_memory_usage: \"4294967296\"" && ok "prod: per-query memory cap" || fail "prod query cap"
has "$D" "^          replicasCount: 1\$" && ! has "$D" "requiredDuringScheduling" && ok "dev: single replica, soft anti-affinity" || fail "dev HA"
NP="$WORK/np.yaml"
ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c ARGUS_BLOB_ACCOUNT=s ARGUS_CH_CLIENT_ID=x \
  ARGUS_DATA_NODEPOOL=argusdata ARGUS_DATA_TAINT=workload=argus:NoSchedule helmfile -e prod -l name=argus template --skip-deps 2>/dev/null > "$NP"
[ "$(grep -c "kubernetes.azure.com/agentpool: argusdata" "$NP")" = 2 ] && has "$NP" "value: argus" && ok "prod: data pool nodeSelector + toleration (CH, keeper only)" || fail "data pool"
helm template a charts/argus --set clickhouse.keeper.replicas=2 >/dev/null 2>&1 && fail "even keeper count should fail" || ok "even keeper count refused"
helm template a charts/argus --set otel.gateway.resources.limits.memory=1G >/dev/null 2>&1 && fail "bad memory unit should fail" || ok "gateway memory unit enforced"

echo "== access (phase 3)"
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  ing=$(awk "/^kind: Ingress/,/^---/" "$out" | grep -v "^ *#")
  echo "$ing" | grep -q "name: argus-oauth2-proxy" && echo "$ing" | grep -q "path: /auth/realms/argus/" && ok "$env: ingress -> oauth2-proxy + argus realm" || fail "$env: ingress routes"
  echo "$ing" | grep -qE "name: signoz\$|path: /auth/?\$|/auth/admin|realms/master" && fail "$env: ingress exposes SigNoz/Keycloak admin" || ok "$env: SigNoz + Keycloak admin not routed"
  has "$out" "allowed-group=argus-viewers" && has "$out" "allowed-group=argus-admins" && ok "$env: Okta group gate" || fail "$env: groups"
  has "$out" "name: SIGNOZ_USER_ROOT_ENABLED" && ok "$env: SigNoz root admin (signup closed)" || fail "$env: root user"
  has "$out" "name: SIGNOZ_STATSREPORTER_ENABLED" && has "$out" "name: SIGNOZ_ANALYTICS_ENABLED" && ok "$env: SigNoz phone-home off" || fail "$env: analytics"
  has "$out" "sslmode=verify-full" && ok "$env: Keycloak DB TLS verify-full" || fail "$env: kc db tls"
  has "$out" "key: SIGNOZ_ROOT_PASSWORD }" && has "$out" "key: OAUTH2_COOKIE_SECRET }" && ok "$env: auth secrets from Key Vault" || fail "$env: auth secrets kv"
  has "$out" "cookie-secure=true" && ok "$env: secure cookie" || fail "$env: cookie"
done
helm template a charts/argus --set sso.mode=bogus >/dev/null 2>&1 && fail "bad sso.mode should fail" || ok "bad sso.mode refused"
helm template a charts/argus --set sso.mode=okta --set sso.okta.ssoUrl=a --set sso.okta.issuer=b --set sso.okta.metadataUrl=c >/dev/null 2>&1 && fail "okta without groups should fail" || ok "okta requires allowedGroups"
( unset ARGUS_OKTA_GROUPS; ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c ARGUS_BLOB_ACCOUNT=s ARGUS_CH_CLIENT_ID=x \
  helmfile -e prod -l name=argus template --skip-deps >/dev/null 2>&1 ) && fail "prod without ARGUS_OKTA_GROUPS should fail" || ok "prod requires ARGUS_OKTA_GROUPS"

echo "== alerting + collectors (phase 4)"
gwcfg() { awk "/^  name: argus-gateway\$/,/^---/" "$1"; }
clcfg() { awk "/^  name: argus-cluster\$/,/^---/" "$1"; }
for env in default dev staging prod; do
  out="$WORK/$env.yaml"
  gwcfg "$out" | grep -qE "kube-state-metrics|k8sobjects" && fail "$env: cluster-scoped receivers on scaled gateway" || ok "$env: gateway has no cluster-scoped receivers"
  clcfg "$out" | grep -q "replicas: 1" && clcfg "$out" | grep -q "job_name: kube-state-metrics" && clcfg "$out" | grep -q "k8sobjects:" && ok "$env: single cluster collector (KSM, events, gateway metrics)" || fail "$env: cluster collector"
  has "$out" "receivers: \[kubeletstats, prometheus/node-exporter\]" && ok "$env: node-exporter scraped per node" || fail "$env: node-exporter"
done
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  has "$out" "name: argus-alert-sync-r" && ok "$env: alert sync Job" || fail "$env: alert sync"
  has "$out" "SMTP__SMARTHOST" && has "$out" "SMTP__AUTH__PASSWORD" && ok "$env: SigNoz SMTP + auth" || fail "$env: smtp"
  has "$out" "key: TEAMS_WEBHOOK_URL }" && has "$out" "key: SMTP_PASSWORD }" && ok "$env: Teams URL + SMTP password from Key Vault" || fail "$env: alerting kv"
  has "$out" "value: \"ops@agency.test,oncall@agency.test\"" && ok "$env: recipients" || fail "$env: recipients"
done
python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); assert all(t[\"channels\"]==([\"argus-teams\"] if t[\"name\"]==\"warning\" else [\"argus-teams\",\"argus-email\"]) for r in d[\"rules\"] for t in r[\"condition\"][\"thresholds\"][\"spec\"])" deploy/alerting/baseline-rules.json && ok "rule pack: warning -> Teams, critical -> Teams + email" || fail "rule routing"
has deploy/alerting/baseline-rules.json "or vector\(" && fail "rule pack has always-firing query" || ok "rule pack: no always-firing queries"
helm template a charts/argus --set alerting.sync.enabled=true >/dev/null 2>&1 && fail "sync without root user should fail" || ok "alert sync requires root user"
helm template a charts/argus --set alerting.sync.enabled=true --set signoz.rootUser.enabled=true --set signoz.rootUser.email=a@b.c --set "alerting.email.to={x@y.z}" >/dev/null 2>&1 && fail "emails without SMTP should fail" || ok "email recipients require SMTP host"

echo "== non-AKS + PaaS (phase 6)"
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  svc=$(awk "/^  name: argus-otlp-external\$/,/^---/" "$out")
  grep -q "azure-load-balancer-internal: \"true\"" <<<"$svc" && grep -q "type: LoadBalancer" <<<"$svc" && ok "$env: OTLP internal LB" || fail "$env: otlp lb"
  has "$out" "auth: \{authenticator: bearertokenauth/external\}" && has "$out" "key: OTLP_INGEST_TOKEN }" && ok "$env: external OTLP requires KV token" || fail "$env: otlp auth"
  gwcfg "$out" | grep -A2 "logs/external:" | grep -q "otlp/external" && ! gwcfg "$out" | grep -A2 "logs/external:" | grep -q k8sattributes && ok "$env: external pipelines (no k8s enrichment)" || fail "$env: ext pipelines"
  gwcfg "$out" | grep -A3 "logs/external:" | grep -q "transform/redaction" && ok "$env: external data redacted" || fail "$env: ext redaction"
  clcfg "$out" | grep -q "azure_event_hub:" && clcfg "$out" | grep -q "storage: file_storage/checkpoint" && ok "$env: Event Hub receiver + checkpoint" || fail "$env: eventhub"
  clcfg "$out" | grep -q "azure_monitor:" && clcfg "$out" | grep -q "authenticator: azure_auth" && ok "$env: Azure Monitor via workload identity" || fail "$env: azure monitor"
  clcfg "$out" | grep -qE "connection:|client_secret" && fail "$env: Azure secret in collector config" || ok "$env: keyless Azure auth"
  has "$out" "azure.workload.identity/client-id: \"coll-client\"" && ok "$env: cluster collector identity" || fail "$env: collector wi"
done
has "$WORK/default.yaml" "argus-otlp-external" && fail "local: external LB rendered" || ok "local: no external LB"
helm template a charts/argus --set otel.azure.eventHub.enabled=true >/dev/null 2>&1 && fail "eventhub without identity should fail" || ok "Azure sources require identity"

echo "== network policy (phase 7)"
np() { awk -v n="$2" '/^kind: NetworkPolicy/{p=0} /^kind: NetworkPolicy/{buf=$0; getline; buf=buf"\n"$0; getline; if ($0 ~ "name: "n"$") p=1; if(p) print buf; next} p && /^---/{exit} p' "$1"; }
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  np "$out" argus-default-deny-ingress | grep -q 'podSelector: {}' && ok "$env: namespace default-deny" || fail "$env: default-deny"
  np "$out" argus-allow-namespace | grep -A3 'operator: NotIn' | grep -q 'argus-clickhouse' && ok "$env: data tier excluded from namespace allow" || fail "$env: namespace allow"
  ch=$(np "$out" argus-clickhouse)
  for c in signoz signoz-otel-collector signoz-schema-migrator argus-retention altinity-clickhouse-operator; do
    echo "$ch" | grep -q "app.kubernetes.io/name: $c\$" || fail "$env: ClickHouse client $c not allowed"
  done
  echo "$ch" | grep -qE 'namespaceSelector|ipBlock|argus-gateway' && fail "$env: ClickHouse open beyond clients" || ok "$env: ClickHouse only from its clients"
  np "$out" argus-keeper | grep -q 'namespaceSelector' && fail "$env: keeper open" || ok "$env: keeper only from ClickHouse/operator/peers"
  np "$out" argus-otlp-in-cluster | grep -q "argus-system.argus-gateway" && ok "$env: OTLP from all namespaces to gateway" || fail "$env: otlp in-cluster"
  np "$out" argus-otlp-external | grep -q 'cidr: "\?10.0.0.0/8' && ok "$env: external OTLP RFC1918 only" || fail "$env: otlp external cidrs"
  np "$out" argus-ingress-controller | grep -q 'kubernetes.io/metadata.name' && fail "$env: ingress ns set without ARGUS_INGRESS_NAMESPACE" || ok "$env: ingress from any ns by default"
  np "$out" argus-otel-operator-webhook | grep -q 'port: 9443' && ok "$env: operator webhook reachable" || fail "$env: webhook"
done
out="$WORK/prod-ingns.yaml"
ARGUS_INGRESS_NAMESPACE="traefik-prod, traefik" ARGUS_OTLP_ALLOWED_CIDRS="10.50.0.0/16" ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c ARGUS_BLOB_ACCOUNT=s ARGUS_CH_CLIENT_ID=x \
  helmfile -e prod -l name=argus template --skip-deps 2>/dev/null > "$out"
np "$out" argus-ingress-controller | grep -A4 'kubernetes.io/metadata.name' | grep -q 'traefik-prod' && ok "prod: ingress only from ARGUS_INGRESS_NAMESPACE" || fail "prod: ingress ns"
np "$out" argus-otlp-external | grep -q '10.50.0.0/16' && ! np "$out" argus-otlp-external | grep -q '172.16' && ok "prod: ARGUS_OTLP_ALLOWED_CIDRS replaces default" || fail "prod: otlp cidrs"
has "$WORK/default.yaml" '^kind: NetworkPolicy' && fail "local: NetworkPolicy rendered" || ok "local: no NetworkPolicy"
helm template a charts/argus --set networkPolicy.enabled=true --set otel.rawClickhouseExport.enabled=true 2>/dev/null \
  | awk '/name: argus-clickhouse$/,/^---/' | grep -q 'argus-system.argus-gateway\|a.argus-gateway\|default.argus-gateway' && ok "raw export: gateway may reach ClickHouse" || fail "raw export gateway"

echo "== backups (phase 7)"
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  has "$out" '^  name: argus-backup$' && ok "$env: backup CronJob" || fail "$env: no backup CronJob"
  has "$out" '<metadata_type>plain</metadata_type>' && has "$out" 'https://stbk.blob.core.windows.net' && ok "$env: plain azure_backup disk on backup account" || fail "$env: backup disk"
  has "$out" '<allowed_disk>azure_backup</allowed_disk>' && ok "$env: backup disk allowed" || fail "$env: allowed_disk"
  awk '/name: clickhouse-template/,/containers:/' "$out" | grep -q 'serviceAccountName: clickhouse' && ok "$env: ClickHouse workload identity" || fail "$env: CH identity"
  np "$out" argus-clickhouse | grep -q 'app.kubernetes.io/name: argus-backup$' && ok "$env: backup job may reach ClickHouse" || fail "$env: backup netpol"
done
has "$WORK/default.yaml" 'name: argus-backup$' && fail "local: backup rendered" || ok "local: no backup"
out="$WORK/dev-nobackup.yaml"
( unset ARGUS_BACKUP_ACCOUNT; ARGUS_BACKUP=off ARGUS_BACKUP_RETENTION_DAYS=7 ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c ARGUS_CH_CLIENT_ID=x \
  helmfile -e dev -l name=argus template --skip-deps 2>/dev/null > "$out" )
[ -s "$out" ] && ! has "$out" 'name: argus-backup$' && ! has "$out" 'azure_backup' && ok "ARGUS_BACKUP=off disables backup (no account needed)" || fail "ARGUS_BACKUP=off"
( unset ARGUS_BACKUP_ACCOUNT; ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c ARGUS_CH_CLIENT_ID=x \
  helmfile -e dev -l name=argus template --skip-deps >/dev/null 2>&1 ) && fail "dev without ARGUS_BACKUP_ACCOUNT should fail" || ok "backup requires ARGUS_BACKUP_ACCOUNT"
helm template a charts/argus --set backup.enabled=true --set backup.azure.storageAccount=s >/dev/null 2>&1 \
  && fail "backup without identity should fail" || ok "backup requires clickhouse.azureClientId"
python3 -I -c "import json,sys; r=[x for x in json.load(open(sys.argv[1]))['rules'] if x['alert']=='ArgusBackupStale']; assert r and 'argus-backup' in r[0]['condition']['compositeQuery']['queries'][0]['spec']['query']" deploy/alerting/baseline-rules.json \
  && ok "ArgusBackupStale alert" || fail "stale backup alert"
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  has "$out" '^  name: argus-signoz-snapshot$' && has "$out" 'value: "csi-azuredisk-vsc"' && ok "$env: SigNoz DB snapshot CronJob" || fail "$env: signoz snapshot"
done
grep -A1 'name: KEEP' "$WORK/dev.yaml" | grep -q '"14"' && grep -A1 'name: KEEP' "$WORK/dev-nobackup.yaml" | grep -q '"7"' && ok "snapshot keep = ARGUS_BACKUP_RETENTION_DAYS (default 14)" || fail "snapshot keep"
has "$WORK/default.yaml" 'argus-signoz-snapshot' && fail "local: snapshot rendered" || ok "local: no SigNoz snapshot"
has "$WORK/dev-nobackup.yaml" 'name: argus-signoz-snapshot$' && ok "snapshot independent of ARGUS_BACKUP" || fail "snapshot tied to backup"
grep -q 'argus-signoz-snapshot' deploy/alerting/baseline-rules.json && ok "stale alert covers SigNoz snapshot" || fail "snapshot alert"

echo "== internal TLS (phase 7)"
for env in dev staging prod; do
  out="$WORK/$env.yaml"
  has "$out" 'secretName: argus-tls$' && has "$out" 'objectName: argus-tls-key' && ok "$env: argus-tls from Key Vault" || fail "$env: tls secret"
  has "$out" '<tcp_port_secure>9440</tcp_port_secure>' && has "$out" '<extendedVerification>true</extendedVerification>' && ok "$env: ClickHouse 9440, hostname verified" || fail "$env: ch tls"
  grep -q 'svc.cluster.local:9000' "$out" && fail "$env: plaintext ClickHouse DSN left" || ok "$env: no plaintext ClickHouse DSNs"
  [ "$(grep -c 'svc.cluster.local:9440.*secure=true' "$out")" -ge 10 ] && ok "$env: Go clients secure=true" || fail "$env: secure DSNs"
  has "$out" 'value: /etc/ssl/certs:/etc/argus-ca' && ok "$env: Go trusts CA + system roots" || fail "$env: SSL_CERT_DIR"
  [ "$(grep -c 'skip_verify=true' "$out")" = 4 ] && [ "$(awk '/^kind: Job/,/^---/' "$out" | grep -c 'skip_verify=true')" = 4 ] && ok "$env: skip_verify only in migrator (pod-IP dials)" || fail "$env: skip_verify scope"
  has "$out" 'argus-gateway-collector.argus-system.svc.cluster.local:4327' && ! has "$out" 'argus-gateway-collector.argus-system.svc.cluster.local:4317"' && ok "$env: collectors -> gateway over TLS" || fail "$env: internal otlp"
  awk '/otlp\/signoz:/,/timeout:/' "$out" | grep -q 'ca_file: /etc/argus-tls/ca.crt' && ok "$env: gateway -> SigNoz over TLS" || fail "$env: signoz tls"
  awk '/<replica>/,/<\/replica>/' "$out" | grep -q '<secure>1</secure>' && ok "$env: replica alias over TLS" || fail "$env: cluster alias"
  np "$out" argus-clickhouse | awk '/- from:/{n++} n==1' | grep -qE 'port: (8123|9000)' && fail "$env: clients can reach plaintext ports" || ok "$env: clients only 9440"
done
has "$WORK/default.yaml" '9440' && fail "local: TLS on by default" || ok "local: TLS off by default"
helm template a charts/argus --set tls.internal.enabled=true >/dev/null 2>&1 && fail "TLS + raw export should fail" || ok "TLS refuses raw ClickHouse export"
helm template a charts/argus --set tls.internal.enabled=true --set otel.rawClickhouseExport.enabled=false 2>/dev/null > "$WORK/local-tls.yaml"
grep -A8 '^kind: Secret' "$WORK/local-tls.yaml" | grep -q 'name: argus-tls' && ok "local TLS: chart CA Secret" || fail "local tls secret"

echo "== local env"
out="$WORK/default.yaml"
[ "$(grep -c '^kind: Secret$' "$out")" -ge 4 ] && ok "local: generated Secrets" || fail "local: Secrets"
has "$out" '^  name: argus-idp$' && ok "local: demo surface on" || fail "local: demo surface"

echo "== guards"
helm template a charts/argus --set storage.cold.type=bogus >/dev/null 2>&1 \
  && fail "bad cold.type should fail" || ok "bad cold.type refused"
helm template a charts/argus --set storage.cold.type=azure >/dev/null 2>&1 \
  && fail "azure cold without account should fail" || ok "azure cold requires account/identity"
helm template a charts/argus --set storage.cold.type=none --set retention.logs.coldAfterDays=3 >/dev/null 2>&1 \
  && fail "coldAfterDays with no cold tier should fail" || ok "coldAfterDays needs cold tier"
helm template a charts/argus --set retention.traces.days=5 --set retention.traces.coldAfterDays=5 >/dev/null 2>&1 \
  && fail "coldAfterDays >= days should fail" || ok "coldAfterDays < days enforced"
( unset ARGUS_BLOB_ACCOUNT; ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c ARGUS_CH_CLIENT_ID=x \
  helmfile -e prod -l name=argus template --skip-deps >/dev/null 2>&1 ) && fail "prod without ARGUS_BLOB_ACCOUNT should fail" || ok "prod requires ARGUS_BLOB_ACCOUNT"
helm template a charts/argus --set secrets.mode=keyvault >/dev/null 2>&1 \
  && fail "keyvault mode without ids should fail" || ok "keyvault mode requires ids"
helm template a charts/argus --set secrets.mode=bogus >/dev/null 2>&1 \
  && fail "bad secrets.mode should fail" || ok "bad secrets.mode refused"
helm template a charts/argus --set paging.enabled=true >/dev/null 2>&1 \
  && fail "paging without ServiceNow URL should fail" || ok "paging requires ServiceNow URL"
( unset ARGUS_CLUSTER_NAME; helmfile -e prod -l name=argus template --skip-deps >/dev/null 2>&1 ) \
  && fail "prod without ARGUS_* vars should fail" || ok "prod requires ARGUS_* vars"

echo "PASS: $PASS checks"
