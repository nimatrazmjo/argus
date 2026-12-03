#!/usr/bin/env bash
# scripts/test-retention-render.sh — Live retention test, no k8s.
#
# Starts ClickHouse (chart image, embedded keeper, policy `tiered` with a local
# `cold` volume), runs the real SigNoz schema migrator, renders the chart's
# argus-retention ConfigMap with prod-like values, applies it twice and checks:
#   - every listed table exists in the migrated schema (catches SigNoz drift)
#   - TTLs / cold moves / log retention defaults match values
#   - second run is a no-op (idempotent)
# Needs: helm, docker, awk.
set -euo pipefail
# grep -q quits early -> SIGPIPE upstream -> pipefail flakes; read all input first
gq() { local in; in=$(cat); grep -q "$@" <<<"$in"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
val() { awk -v k="$1:" '$1==k{print $2; exit}' "$ROOT/charts/argus/values.yaml"; }
CH_IMG="$(val serverImage)"
MIG_IMG="$(val otelCollectorImage)"
NET="argus-ret-$$"; CH="argus-ret-ch-$$"
WORK="$(mktemp -d -t argus-ret.XXXXXX)"
cleanup() { docker rm -f "$CH" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
[ -n "${KEEP:-}" ] || trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
q() { docker exec "$CH" clickhouse-client --password t --format TSVRaw --query "$1"; }

# prod-like: logs 90d/cold 30d, traces 30d/cold 7d, metrics 15d, rollup 395d/cold 30d
SETS=(--set retention.logs.days=90 --set retention.logs.coldAfterDays=30
      --set retention.traces.days=30 --set retention.traces.coldAfterDays=7
      --set retention.metrics.days=15 --set retention.metrics.coldAfterDays=0
      --set retention.metricsRollup.days=395 --set retention.metricsRollup.coldAfterDays=30)

# 1. render ConfigMap files
helm template argus "$ROOT/charts/argus" "${SETS[@]}" --show-only templates/retention.yaml 2>/dev/null \
  | awk -v dir="$WORK" '
      /^kind: ConfigMap/{cm=1}
      /^---/{cm=0}
      cm && /^  [a-z.]+: \|$/{f=dir "/" substr($1,1,length($1)-1); next}
      cm && f && /^    /{sub(/^    /,""); print > f; next}
      cm && /^  [^ ]/{f=""}'
for f in tables.tsv columns.tsv apply.sh; do [ -s "$WORK/$f" ] || fail "render: $f missing"; done

# 2. ClickHouse + keeper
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
  <storage_configuration>
    <disks><cold_local><type>local</type><path>/var/lib/clickhouse/cold/</path></cold_local></disks>
    <policies><tiered><volumes><default><disk>default</disk></default><cold><disk>cold_local</disk></cold></volumes></tiered></policies>
  </storage_configuration>
</clickhouse>
EOF
docker network create "$NET" >/dev/null
docker create --name "$CH" --network "$NET" -e CLICKHOUSE_PASSWORD=t "$CH_IMG" >/dev/null
docker cp "$WORK/lab.xml" "$CH:/etc/clickhouse-server/config.d/lab.xml"
docker start "$CH" >/dev/null
for _ in $(seq 1 60); do q 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
q 'SELECT 1' >/dev/null || fail "clickhouse not up"

# 3. SigNoz migrator (same args as templates/signoz-schema-migrator.yaml)
for step in "bootstrap" "sync up" "async up"; do
  # shellcheck disable=SC2086
  ok=0; for _ in 1 2 3; do   # migrator is retried in-cluster too (backoffLimit)
    docker run --rm --network "$NET" "$MIG_IMG" migrate $step \
      --clickhouse-dsn="tcp://default:t@$CH:9000" --clickhouse-cluster=cluster \
      --clickhouse-replication=true >"$WORK/mig.log" 2>&1 && { ok=1; break; }
  done
  [ $ok = 1 ] || { tail -5 "$WORK/mig.log"; fail "migrate $step"; }
done

# 4. every listed table must exist
missing=$(while IFS=$'\t' read -r db t _ _; do
  [ "$(q "EXISTS TABLE $db.$t")" = 1 ] || echo "$db.$t"; done < "$WORK/tables.tsv")
[ -z "$missing" ] || fail "tables in retention.yaml not in SigNoz schema: $missing"

# 5. apply twice
docker exec "$CH" mkdir -p /etc/argus-retention
for f in tables.tsv columns.tsv apply.sh; do docker cp "$WORK/$f" "$CH:/etc/argus-retention/$f"; done
run() { docker exec -e CH_HOST=localhost -e CLICKHOUSE_PASSWORD=t "$CH" bash /etc/argus-retention/apply.sh; }
out1="$(run)" || { echo "$out1"; fail "apply run 1"; }
echo "$out1" | tail -1
out2="$(run)" || { echo "$out2"; fail "apply run 2"; }
echo "$out2" | gq 'retention: 0 change(s), fail=0' || { echo "$out2"; fail "second run not a no-op"; }

# 6. assert live state
ttl() { q "SELECT engine_full FROM system.tables WHERE database='$1' AND name='$2'"; }
expect() { ttl "$1" "$2" | gq -F -- "$3" || fail "$1.$2: want '$3' in: $(ttl "$1" "$2" | grep -o 'TTL.*')"; }
expect signoz_traces signoz_index_v3 "toIntervalSecond(2592000), toDateTime(timestamp) + toIntervalSecond(604800) TO VOLUME 'cold'"
expect signoz_traces signoz_spans    "toIntervalSecond(2592000), toDateTime(timestamp) + toIntervalSecond(604800) TO VOLUME 'cold'"
expect signoz_traces signoz_index_v3 "storage_policy = 'tiered'"
expect signoz_traces span_attributes "toDateTime(timestamp) + toIntervalSecond(2592000)"
expect signoz_metrics samples_v4     "toDateTime(unix_milli / 1000) + toIntervalSecond(1296000)"
expect signoz_metrics samples_v4_agg_30m "toIntervalSecond(34128000), toDateTime(unix_milli / 1000) + toIntervalSecond(2592000) TO VOLUME 'cold'"
expect signoz_metrics time_series_v4 "toDateTime(unix_milli / 1000) + toIntervalSecond(34128000)"
expect signoz_logs logs_v2 "toIntervalDay(_retention_days_cold) TO VOLUME 'cold'"
expect signoz_logs logs_v2 "storage_policy = 'tiered'"
expect signoz_logs tag_attributes_v2 "toIntervalSecond(7776000)"
for t in logs_v2 distributed_logs_v2 logs_v2_resource distributed_logs_v2_resource; do
  [ "$(q "SELECT default_expression FROM system.columns WHERE database='signoz_logs' AND table='$t' AND name='_retention_days'")" = 90 ] || fail "$t _retention_days"
  [ "$(q "SELECT default_expression FROM system.columns WHERE database='signoz_logs' AND table='$t' AND name='_retention_days_cold'")" = 30 ] || fail "$t _retention_days_cold"
done
# metrics raw: no cold move, policy untouched
ttl signoz_metrics samples_v4 | gq "TO VOLUME" && fail "samples_v4 should not tier"

# 7. data actually moves: old trace row lands on cold, older one is deleted
q "INSERT INTO signoz_logs.logs_v2 (ts_bucket_start, resource_fingerprint, timestamp, id, body)
   VALUES (toUInt64(toUnixTimestamp(now() - INTERVAL 40 DAY)), 'r', toUInt64(toUnixTimestamp(now() - INTERVAL 40 DAY)) * 1000000000, 'cold1', 'x'),
          (toUInt64(toUnixTimestamp(now() - INTERVAL 1 DAY)),  'r', toUInt64(toUnixTimestamp(now() - INTERVAL 1 DAY))  * 1000000000, 'hot1',  'y'),
          (toUInt64(toUnixTimestamp(now() - INTERVAL 100 DAY)),'r', toUInt64(toUnixTimestamp(now() - INTERVAL 100 DAY))* 1000000000, 'gone1', 'z')"
q "OPTIMIZE TABLE signoz_logs.logs_v2 FINAL" >/dev/null 2>&1 || true
q "SYSTEM START MOVES signoz_logs.logs_v2" >/dev/null 2>&1 || true
for _ in $(seq 1 30); do
  on_cold=$(q "SELECT count() FROM system.parts WHERE database='signoz_logs' AND table='logs_v2' AND active AND disk_name='cold_local'")
  [ "$on_cold" -ge 1 ] && break; sleep 2
done
[ "$on_cold" -ge 1 ] || fail "no logs_v2 part moved to cold volume"
[ "$(q "SELECT count() FROM signoz_logs.logs_v2 WHERE id='gone1'")" = 0 ] || fail "100d-old log not deleted"
[ "$(q "SELECT count() FROM signoz_logs.logs_v2 WHERE id='hot1'")" = 1 ] || fail "1d-old log missing"

echo "PASS: retention ($(wc -l < "$WORK/tables.tsv" | tr -d ' ') tables, idempotent, cold move + delete verified)"
