#!/usr/bin/env bash
# scripts/test-chart-render.sh — Render-only checks for the per-env chart (no cluster).
# Needs: helm, helmfile.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
WORK="$(mktemp -d -t argus-render.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
ok()   { echo "  ok   $*"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $*" >&2; exit 1; }
has()  { grep -Eq -- "$2" "$1"; }

render() { # <env> <out>
  local env="$1" out="$2"
  if [ "$env" = default ]; then
    helmfile -l name=argus template 2>/dev/null > "$out"
  else
    ARGUS_CLUSTER_NAME="$env-aks" ARGUS_INGRESS_HOST="argus-$env.test" \
    ARGUS_CH_ALLOWED_CIDRS="10.10.0.0/16,10.20.0.0/16" ARGUS_INGRESS_CLASS="traefik-$env" \
    ARGUS_KV_NAME="kv-$env" ARGUS_KV_TENANT_ID="tenant" ARGUS_KV_CLIENT_ID="client" \
      helmfile -e "$env" -l name=argus template 2>/dev/null > "$out"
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
  has "$out" '^kind: Ingress' && fail "$env: ingress on before real IdP" || ok "$env: ingress off"
  has "$out" '- 10.20.0.0/16' && ok "$env: ClickHouse networks from ARGUS_CH_ALLOWED_CIDRS" || fail "$env: CIDRs"
  has "$out" '"::/0"|- ::/0' && fail "$env: ::/0 despite ARGUS_CH_ALLOWED_CIDRS" || ok "$env: CIDR override replaces ::/0"
done
# default (no ARGUS_CH_ALLOWED_CIDRS) = all pods
out="$WORK/prod-nocidr.yaml"
( unset ARGUS_CH_ALLOWED_CIDRS; ARGUS_CLUSTER_NAME=p ARGUS_INGRESS_HOST=h ARGUS_KV_NAME=k ARGUS_KV_TENANT_ID=t ARGUS_KV_CLIENT_ID=c \
  helmfile -e prod -l name=argus template 2>/dev/null > "$out" )
has "$out" '- ::/0' && ok "prod: CIDRs default to all pods" || fail "prod: CIDR default"
for env in default prod; do
  f="$WORK/$env.yaml"
  grep -A6 'name: chi-service' "$f" | grep -q 'type: ClusterIP' && ok "$env: ClickHouse Service ClusterIP" || fail "$env: ClickHouse Service type"
done

echo "== local env"
out="$WORK/default.yaml"
[ "$(grep -c '^kind: Secret$' "$out")" -ge 4 ] && ok "local: generated Secrets" || fail "local: Secrets"
has "$out" '^  name: argus-idp$' && ok "local: demo surface on" || fail "local: demo surface"

echo "== guards"
helm template a charts/argus --set storage.s3Enabled=false >/dev/null 2>&1 \
  && fail "s3Enabled=false should fail until phase 1" || ok "s3Enabled=false refused"
helm template a charts/argus --set secrets.mode=keyvault >/dev/null 2>&1 \
  && fail "keyvault mode without ids should fail" || ok "keyvault mode requires ids"
helm template a charts/argus --set secrets.mode=bogus >/dev/null 2>&1 \
  && fail "bad secrets.mode should fail" || ok "bad secrets.mode refused"
helm template a charts/argus --set paging.enabled=true >/dev/null 2>&1 \
  && fail "paging without ServiceNow URL should fail" || ok "paging requires ServiceNow URL"
( unset ARGUS_CLUSTER_NAME; helmfile -e prod -l name=argus template >/dev/null 2>&1 ) \
  && fail "prod without ARGUS_* vars should fail" || ok "prod requires ARGUS_* vars"

echo "PASS: $PASS checks"
