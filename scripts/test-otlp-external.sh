#!/usr/bin/env bash
# scripts/test-otlp-external.sh — External OTLP ingress + source stamping, no k8s.
#
# Renders the gateway with otel.external.enabled, runs its receivers/processors/
# extensions in otelcol-contrib (exporters -> debug, k8sattributes dropped) and checks:
#   - external OTLP without / with a wrong token -> 401
#   - valid token -> accepted, deployment.environment stamped, NO k8s.cluster.name, redacted
#   - in-cluster OTLP -> k8s.cluster.name stamped
#   - in-cluster record marked argus.source=azure -> no k8s.cluster.name
# Needs: helm, docker, curl, awk.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="$(awk '/collectorImage:/{print $2; exit}' "$ROOT/charts/argus/values.yaml")"
PI="${OTLP_TEST_PORT:-14418}"; PE="${OTLP_TEST_EXT_PORT:-14420}"; TOKEN="ext-token-$$"
NAME="argus-otlp-ext-$$"; WORK="$(mktemp -d -t argus-otlp.XXXXXX)"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

helm template argus "$ROOT/charts/argus" -n argus-system --set environment=prod --set cluster.name=aks-prod \
  --set otel.external.enabled=true --show-only templates/otel.yaml 2>/dev/null \
  | awk '/^---/{inc=0; gw=0; next} $0=="  name: argus-gateway"{gw=1} gw && /^  config:/{inc=1; next} inc && /^  [a-zA-Z]/{inc=0} inc{sub(/^    /,""); print}' \
  > "$WORK/gw.yaml"
grep -q 'otlp/external:' "$WORK/gw.yaml" || fail "render: no otlp/external"
# keep receivers/processors/extensions; swap exporters + pipelines for debug; drop k8sattributes
awk '/^exporters:/{skip=1} /^service:/{skip=1} /^[a-z]/ && !/^(exporters|service):/{skip=0} !skip' "$WORK/gw.yaml" > "$WORK/config.yaml"
cat >> "$WORK/config.yaml" <<'EOF'
exporters:
  debug:
    verbosity: detailed
service:
  extensions: [bearertokenauth/external]
  pipelines:
    logs:
      receivers: [otlp]
      processors: [resource/identity, transform/cluster, transform/redaction]
      exporters: [debug]
    logs/external:
      receivers: [otlp/external]
      processors: [resource/identity, transform/redaction]
      exporters: [debug]
EOF

docker create --name "$NAME" -e OTLP_INGEST_TOKEN="$TOKEN" -e CLICKHOUSE_PASSWORD=x \
  -p "127.0.0.1:$PI:4318" -p "127.0.0.1:$PE:4320" "$IMAGE" --config=/etc/otelcol-contrib/config.yaml >/dev/null
docker cp "$WORK/config.yaml" "$NAME:/etc/otelcol-contrib/config.yaml"
docker start "$NAME" >/dev/null
for _ in $(seq 1 30); do docker logs "$NAME" 2>&1 | grep -q "Everything is ready" && break
  docker ps -q -f name="$NAME" | grep -q . || { docker logs "$NAME" 2>&1 | tail -5; fail "collector exited"; }; sleep 1; done

log() { # <port> <service> <extra resource attr json or ""> <body> [token]
  local res='{"key":"service.name","value":{"stringValue":"'"$2"'"}}'; [ -n "$3" ] && res="$res,$3"
  curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/v1/logs" -H 'Content-Type: application/json' \
    ${5:+-H "Authorization: Bearer $5"} \
    -d '{"resourceLogs":[{"resource":{"attributes":['"$res"']},"scopeLogs":[{"logRecords":[{"timeUnixNano":"'"$(date +%s)"'000000000","body":{"stringValue":"'"$4"'"}}]}]}]}'
}
[ "$(log "$PE" ext-noauth "" hello)" = 401 ] && echo "  ok   external without token -> 401" || fail "no-token not rejected"
[ "$(log "$PE" ext-bad "" hello wrong)" = 401 ] && echo "  ok   external wrong token -> 401" || fail "bad token not rejected"
[ "$(log "$PE" ext-app "" "ssn 123-45-6789" "$TOKEN")" = 200 ] && echo "  ok   external valid token -> 200" || fail "valid token rejected"
[ "$(log "$PI" incluster-app "" hi)" = 200 ] || fail "internal post"
[ "$(log "$PI" azure-paas '{"key":"argus.source","value":{"stringValue":"azure"}}' hi)" = 200 ] || fail "azure post"

for _ in $(seq 1 30); do [ "$(docker logs "$NAME" 2>&1 | grep -c 'ResourceLog #0')" -ge 3 ] && break; sleep 1; done
OUT="$(docker logs "$NAME" 2>&1)"
block() { awk -v s="$1" '/ResourceLog #0/{b=""} {b=b"\n"$0} $0 ~ "service.name: Str\\("s"\\)"{f=1} f && /LogRecord #0/{print b; exit}' <<<"$OUT"; }
ext="$(block ext-app)"; int="$(block incluster-app)"; azr="$(block azure-paas)"
[ -n "$ext" ] && [ -n "$int" ] && [ -n "$azr" ] || { echo "$OUT" | tail -40; fail "records not exported"; }
grep -q 'deployment.environment: Str(prod)' <<<"$ext" && ! grep -q 'k8s.cluster.name' <<<"$ext" \
  && echo "  ok   external: env stamped, no k8s.cluster.name" || fail "external stamping: $ext"
grep -q '123-45-6789' <<<"$OUT" && fail "external SSN not redacted" || echo "  ok   external data redacted"
grep -q 'k8s.cluster.name: Str(aks-prod)' <<<"$int" && echo "  ok   in-cluster: k8s.cluster.name stamped" || fail "internal stamping"
! grep -q 'k8s.cluster.name' <<<"$azr" && echo "  ok   azure-sourced: no k8s.cluster.name" || fail "azure stamping"
echo "PASS: external OTLP (token auth, source stamping, redaction)"
