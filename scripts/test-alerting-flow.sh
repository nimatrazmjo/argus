#!/usr/bin/env bash
# scripts/test-alerting-flow.sh — Alert channels + rule pack against real SigNoz, no k8s.
#
# ClickHouse (+keeper) -> SigNoz migrator -> SigNoz (chart image, root user, SMTP
# to maildev) + a fake Teams webhook. Runs deploy/alerting/sync_rules.py with the
# baseline pack and checks:
#   - all rules accepted by the SigNoz API, routed warning->Teams, critical->Teams+email
#   - Teams test notification reaches the webhook; email test reaches maildev
#   - second run idempotent; a rule removed from the pack is deleted
# Needs: helm, docker, python3, awk, curl.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
val() { awk -v k="$1:" '$1==k{print $2; exit}' "$ROOT/charts/argus/values.yaml"; }
CH_IMG="$(val serverImage)"; MIG_IMG="$(val otelCollectorImage)"; SZ_IMG="$(awk '/^signoz:/{f=1} f&&/image:/{print $2; exit}' "$ROOT/charts/argus/values.yaml")"
MAILDEV_IMG=maildev/maildev:2.1.0; PY_IMG=python:3.12-alpine
PORT="${ALERT_TEST_PORT:-18080}"; MPORT="${ALERT_TEST_MAIL_PORT:-11080}"
NET="argus-alert-$$"; CH="argus-alert-ch-$$"; SZ="argus-alert-sz-$$"; MD="argus-alert-md-$$"; TS="argus-alert-teams-$$"
WORK="$(mktemp -d -t argus-alert.XXXXXX)"
cleanup() { docker rm -f "$CH" "$SZ" "$MD" "$TS" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
[ -n "${KEEP:-}" ] || trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ADMIN=admin@agency.test; ADMIN_PW='Root-pass-1234!'; RCPT=ops@agency.test

# 1. ClickHouse + keeper, SigNoz schema
cat > "$WORK/lab.xml" <<'EOF'
<clickhouse>
  <keeper_server>
    <tcp_port>2181</tcp_port><server_id>1</server_id>
    <log_storage_path>/var/lib/clickhouse/coordination/log</log_storage_path>
    <snapshot_storage_path>/var/lib/clickhouse/coordination/snapshots</snapshot_storage_path>
    <raft_configuration><server><id>1</id><hostname>localhost</hostname><port>9234</port></server></raft_configuration>
  </keeper_server>
  <zookeeper><node><host>localhost</host><port>2181</port></node></zookeeper>
  <macros><shard>0</shard><replica>r0</replica></macros>
  <remote_servers><cluster><shard><replica><host>localhost</host><port>9000</port></replica></shard></cluster></remote_servers>
</clickhouse>
EOF
docker network create "$NET" >/dev/null
docker create --name "$CH" --network "$NET" -e CLICKHOUSE_PASSWORD=t "$CH_IMG" >/dev/null
docker cp "$WORK/lab.xml" "$CH:/etc/clickhouse-server/config.d/lab.xml"
docker start "$CH" >/dev/null
for _ in $(seq 1 60); do docker exec "$CH" clickhouse-client --password t -q 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
for step in "bootstrap" "sync up" "async up"; do
  ok=0; for _ in 1 2 3; do
    # shellcheck disable=SC2086
    docker run --rm --network "$NET" "$MIG_IMG" migrate $step --clickhouse-dsn="tcp://default:t@$CH:9000" \
      --clickhouse-cluster=cluster --clickhouse-replication=true >"$WORK/mig.log" 2>&1 && { ok=1; break; }
  done
  [ $ok = 1 ] || { tail -5 "$WORK/mig.log"; fail "migrate $step"; }
done

# 2. maildev + fake Teams webhook
docker run -d --name "$MD" --network "$NET" -p "127.0.0.1:$MPORT:1080" "$MAILDEV_IMG" >/dev/null
cat > "$WORK/sink.py" <<'EOF'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        print("TEAMS_POST", self.path, body.replace("\n", " ")[:2000], flush=True)
        self.send_response(200); self.end_headers(); self.wfile.write(b"1")
    def log_message(self, *a): pass
http.server.HTTPServer(("0.0.0.0", 8000), H).serve_forever()
EOF
docker create --name "$TS" --network "$NET" "$PY_IMG" python3 -u /sink.py >/dev/null
docker cp "$WORK/sink.py" "$TS:/sink.py"; docker start "$TS" >/dev/null

# 3. SigNoz (env as in templates/signoz.yaml for a real env)
docker run -d --name "$SZ" --network "$NET" -p "127.0.0.1:$PORT:8080" --tmpfs /var/lib/signoz:rw,mode=1777 \
  -e SIGNOZ_TELEMETRYSTORE_CLICKHOUSE_DSN="tcp://default:t@$CH:9000" -e SIGNOZ_TELEMETRYSTORE_CLICKHOUSE_CLUSTER=cluster \
  -e SIGNOZ_ANALYTICS_ENABLED=false -e SIGNOZ_STATSREPORTER_ENABLED=false \
  -e SIGNOZ_USER_ROOT_ENABLED=true -e SIGNOZ_USER_ROOT_EMAIL="$ADMIN" -e SIGNOZ_USER_ROOT_PASSWORD="$ADMIN_PW" \
  -e SIGNOZ_ALERTMANAGER_SIGNOZ_GLOBAL_SMTP__SMARTHOST="$MD:1025" -e SIGNOZ_ALERTMANAGER_SIGNOZ_GLOBAL_SMTP__FROM=argus@agency.test \
  -e SIGNOZ_ALERTMANAGER_SIGNOZ_GLOBAL_SMTP__REQUIRE__TLS=false \
  "$SZ_IMG" >/dev/null
for _ in $(seq 1 120); do curl -sf "http://127.0.0.1:$PORT/api/v1/version" >/dev/null 2>&1 && break; sleep 2; done
curl -sf "http://127.0.0.1:$PORT/api/v1/version" >/dev/null || { docker logs "$SZ" 2>&1 | tail -15; fail "signoz not up"; }
echo "  ok   signoz up (root user, SMTP configured)"

# 4. sync (run 1 with channel tests)
sync() { SIGNOZ_HOST="http://127.0.0.1:$PORT" SIGNOZ_ADMIN_EMAIL="$ADMIN" SIGNOZ_ADMIN_PASSWORD="$ADMIN_PW" \
  TEAMS_WEBHOOK_URL="http://$TS:8000/hook" ALERT_EMAILS="$RCPT" WAIT_SECONDS=60 RULES_PATH="$1" "${@:2}" \
  python3 -I "$ROOT/deploy/alerting/sync_rules.py"; }
N=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["rules"]))' "$ROOT/deploy/alerting/baseline-rules.json")
out=$(TEST_CHANNELS=1 sync "$ROOT/deploy/alerting/baseline-rules.json" 2>&1) || { echo "$out"; fail "sync run 1"; }
echo "$out" | grep -q "SUCCESS: $N rules, channels=\['argus-email', 'argus-teams'\]" || { echo "$out"; fail "sync summary"; }
[ "$(echo "$out" | grep -c ': created$')" -eq $((N + 2)) ] && echo "  ok   $N rules + 2 channels created (API accepted every rule)" || { echo "$out"; fail "create counts"; }

# 5. deliveries
for _ in $(seq 1 30); do docker logs "$TS" 2>&1 | grep -q TEAMS_POST && break; sleep 2; done
docker logs "$TS" 2>&1 | grep -q 'TEAMS_POST /hook' && echo "  ok   Teams webhook received test notification" || fail "no Teams POST"
for _ in $(seq 1 30); do curl -s "http://127.0.0.1:$MPORT/email" | grep -q "$RCPT" && break; sleep 2; done
curl -s "http://127.0.0.1:$MPORT/email" | grep -q "$RCPT" && echo "  ok   email delivered to $RCPT via SMTP" || fail "no email"

# 6. routing as stored in SigNoz
python3 -I - "$PORT" "$ADMIN" "$ADMIN_PW" <<'EOF' || fail "routing check"
import json, sys, urllib.request, urllib.parse
port, email, pw = sys.argv[1:4]; base = f"http://127.0.0.1:{port}"
def req(p, d=None, t=None):
    h = {"Content-Type": "application/json"}
    if t: h["Authorization"] = f"Bearer {t}"
    r = urllib.request.Request(base + p, data=json.dumps(d).encode() if d else None, headers=h, method="POST" if d else "GET")
    return json.load(urllib.request.urlopen(r))
org = req(f"/api/v2/sessions/context?email={urllib.parse.quote(email)}")["data"]["orgs"][0]["id"]
tok = req("/api/v2/sessions/email_password", {"email": email, "password": pw, "orgId": org})["data"]["accessToken"]
data = req("/api/v2/rules", t=tok)["data"]; rules = data if isinstance(data, list) else data["rules"]
bad = []
for r in rules:
    for th in r["condition"]["thresholds"]["spec"]:
        want = ["argus-teams"] if th["name"] == "warning" else ["argus-teams", "argus-email"]
        if sorted(th.get("channels", [])) != sorted(want):
            bad.append((r["alert"], th["name"], th.get("channels")))
assert not bad, bad
print("  ok   routing: warning -> Teams, critical -> Teams + email")
EOF

# 7. idempotent + prune
out=$(sync "$ROOT/deploy/alerting/baseline-rules.json" 2>&1) || { echo "$out"; fail "sync run 2"; }
! echo "$out" | grep -q ': created$' && echo "  ok   second run: updates only" || { echo "$out"; fail "run 2 created duplicates"; }
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); d["rules"]=d["rules"][1:]; json.dump(d,open(sys.argv[2],"w"))' \
  "$ROOT/deploy/alerting/baseline-rules.json" "$WORK/pruned.json"
out=$(sync "$WORK/pruned.json" 2>&1) || { echo "$out"; fail "sync run 3"; }
echo "$out" | grep -q 'deleted (removed from pack)' && echo "  ok   rule removed from pack is deleted" || { echo "$out"; fail "prune"; }
echo "PASS: alerting (rules accepted, Teams + email delivered, routing, idempotent, prune)"
