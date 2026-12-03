#!/usr/bin/env bash
# scripts/test-redaction-render.sh — Offline redaction test (no cluster).
#
# Renders the chart, extracts the gateway's resource/identity + transform/redaction
# processors, runs them in a local otelcol-contrib container, sends traces, metrics
# and logs carrying PII, and fails if any PII string reaches the exporter output.
# Needs: helm, docker, curl, awk.
set -euo pipefail
# grep -q quits early -> SIGPIPE upstream -> pipefail flakes; read all input first
gq() { local in; in=$(cat); grep -q "$@" <<<"$in"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="$(awk '/collectorImage:/{print $2; exit}' "$ROOT/charts/argus/values.yaml")"
PORT="${REDACT_TEST_PORT:-14318}"
NAME="argus-redact-test-$$"
WORK="$(mktemp -d -t argus-redact.XXXXXX)"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Render gateway config
helm template argus "$ROOT/charts/argus" -n argus-system \
  --set environment=test-env --set cluster.name=test-cluster \
  --show-only templates/otel.yaml 2>/dev/null \
  | awk '
      /^---/{inc=0; next}
      /^  name: argus-gateway$/{gw=1}
      /^  name: /&&!/argus-gateway$/{gw=0}
      gw && /^  config:/{inc=1; next}
      inc && /^  [a-zA-Z]/{inc=0}
      inc{sub(/^    /,""); print}' > "$WORK/gateway.yaml"
[ -s "$WORK/gateway.yaml" ] || fail "could not extract gateway config"

extract() { awk -v k="  $1:" '$0==k{p=1;print;next} p && /^  [a-z]/{p=0} p' "$WORK/gateway.yaml"; }

{
  printf 'receivers:\n  otlp:\n    protocols:\n      http:\n        endpoint: 0.0.0.0:4318\nprocessors:\n'
  extract "resource/identity"
  extract "transform/cluster"
  extract "transform/redaction"
  cat <<'EOF'
exporters:
  debug:
    verbosity: detailed
service:
  pipelines:
    traces:  {receivers: [otlp], processors: [resource/identity, transform/cluster, transform/redaction], exporters: [debug]}
    metrics: {receivers: [otlp], processors: [resource/identity, transform/cluster, transform/redaction], exporters: [debug]}
    logs:    {receivers: [otlp], processors: [resource/identity, transform/cluster, transform/redaction], exporters: [debug]}
EOF
} > "$WORK/config.yaml"

# 2. Run collector (docker cp: works when the docker VM can't see host temp dirs)
docker create --name "$NAME" -p "127.0.0.1:${PORT}:4318" "$IMAGE" \
  --config=/etc/otelcol-contrib/config.yaml >/dev/null
docker cp "$WORK/config.yaml" "$NAME:/etc/otelcol-contrib/config.yaml"
docker start "$NAME" >/dev/null
for _ in $(seq 1 30); do
  docker logs "$NAME" 2>&1 | gq "Everything is ready" && break
  docker ps -q -f name="$NAME" | gq . || { docker logs "$NAME" 2>&1 | tail -5; fail "collector exited"; }
  sleep 1
done

# 3. Send PII
NOW="$(date +%s)000000000"
RES='{"attributes":[{"key":"service.name","value":{"stringValue":"pii-test"}},{"key":"owner","value":{"stringValue":"jane.doe@county.us"}},{"key":"client.ssn","value":{"stringValue":"987-65-4321"}}]}'
post() { curl -sf -o /dev/null "http://127.0.0.1:${PORT}/v1/$1" -H 'Content-Type: application/json' -d "$2" || fail "POST $1"; }

post metrics '{"resourceMetrics":[{"resource":'"$RES"',"scopeMetrics":[{"metrics":[{"name":"req","gauge":{"dataPoints":[{"asInt":"1","timeUnixNano":"'"$NOW"'","attributes":[
  {"key":"client","value":{"stringValue":"ssn 123-45-6789"}},
  {"key":"contact","value":{"stringValue":"call (412) 555-0199 or bob@x.org"}},
  {"key":"card","value":{"stringValue":"4111 1111 1111 1111"}},
  {"key":"password","value":{"stringValue":"hunter2"}}]}]}}]}]}]}'
post logs '{"resourceLogs":[{"resource":'"$RES"',"scopeLogs":[{"logRecords":[{"timeUnixNano":"'"$NOW"'",
  "body":{"stringValue":"user 123-45-6789 mail a.b@c.gov phone 412-555-0199 token=s3cr3tvalue"},
  "attributes":[{"key":"secret","value":{"stringValue":"hunter2"}}]}]}]}]}'
post traces '{"resourceSpans":[{"resource":'"$RES"',"scopeSpans":[{"spans":[{"traceId":"5b8efff798038103d269b633813fc60c","spanId":"eee19b7ec3c1b174","name":"GET","kind":2,"startTimeUnixNano":"'"$NOW"'","endTimeUnixNano":"'"$NOW"'",
  "attributes":[{"key":"http.url","value":{"stringValue":"/x?email=z@y.com&ssn=123-45-6789"}},{"key":"card","value":{"stringValue":"4111-1111-1111-1111"}}]}]}]}]}'

for _ in $(seq 1 30); do   # wait until all 3 signals are flushed (slow hosts)
  [ "$(docker logs "$NAME" 2>&1 | grep -c "k8s.cluster.name: Str(test-cluster)")" -ge 3 ] && break; sleep 1
done
OUT="$(docker logs "$NAME" 2>&1 | grep -v 'parser_collection.go')"

# 4. Assert
LEAKS='123-45-6789|987-65-4321|jane\.doe@county|bob@x\.org|a\.b@c\.gov|z@y\.com|555-0199|4111.1111.1111.1111|hunter2|s3cr3tvalue'
if echo "$OUT" | gq -E "$LEAKS"; then
  echo "$OUT" | grep -E "$LEAKS" >&2
  fail "PII reached exporter"
fi
for tag in REDACTED_SSN REDACTED_EMAIL REDACTED_PHONE REDACTED_PAN; do
  echo "$OUT" | gq "$tag" || fail "no $tag in output (pipeline not exercised?)"
done
echo "$OUT" | gq 'deployment.environment: Str(test-env)' || fail "deployment.environment not stamped"
echo "$OUT" | gq 'k8s.cluster.name: Str(test-cluster)'    || fail "k8s.cluster.name not stamped"
[ "$(echo "$OUT" | grep -c 'deployment.environment: Str(test-env)')" -ge 3 ] || fail "env stamp missing on some signal"

echo "PASS: redaction (traces, metrics, logs, resource) + env stamping"
