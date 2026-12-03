#!/usr/bin/env bash
# scripts/test-ha-render.sh — 2-replica ClickHouse test, no k8s.
#
# Runs a keeper + two ClickHouse servers named like the operator's pods, with the
# chart's rendered cluster_alias.xml (clickhouse.replicas=2), then:
#   - runs the SigNoz migrator (replicated tables on both replicas)
#   - writes one log via the Distributed table -> exactly 1 row on each replica
#   - stops replica 0, writes via replica 1, restarts 0 -> it catches up
#   - applies argus-retention once -> TTL identical on both replicas
# Needs: helm, docker, awk.
set -euo pipefail
# grep -q quits early -> SIGPIPE upstream -> pipefail flakes; read all input first
gq() { local in; in=$(cat); grep -q "$@" <<<"$in"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
val() { awk -v k="$1:" '$1==k{print $2; exit}' "$ROOT/charts/argus/values.yaml"; }
CH_IMG="$(val serverImage)"; K_IMG="$(val keeperImage)"; MIG_IMG="$(val otelCollectorImage)"
NET="argus-ha-$$"
R0=chi-argus-clickhouse-argus-cluster-0-0; R1=chi-argus-clickhouse-argus-cluster-0-1
K=chk-argus-keeper-keeper-cluster-0-0
WORK="$(mktemp -d -t argus-ha.XXXXXX)"
cleanup() { docker rm -f "$R0" "$R1" "$K" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
[ -n "${KEEP:-}" ] || trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
q() { local h="$1"; shift; docker exec "$h" clickhouse-client --password t --format TSVRaw --query "$1"; }

# 1. render cluster_alias.xml + retention files from the chart
helm template argus "$ROOT/charts/argus" --set clickhouse.replicas=2 --set clickhouse.keeper.replicas=3 \
  --show-only templates/clickhouse.yaml 2>/dev/null \
  | awk '/^      cluster_alias.xml: \|/{p=1;next} p && /^      [^ ]/{p=0} p && /^    [a-z]/{p=0} p{sub(/^        /,""); print}' > "$WORK/cluster_alias.xml"
grep -q "$R1" "$WORK/cluster_alias.xml" || fail "render: replica 1 missing from cluster_alias.xml"
grep -q '<internal_replication>true' "$WORK/cluster_alias.xml" || fail "render: internal_replication"
helm template argus "$ROOT/charts/argus" --show-only templates/retention.yaml 2>/dev/null \
  | awk -v dir="$WORK" '/^kind: ConfigMap/{cm=1} /^---/{cm=0}
      cm && /^  [a-z.]+: \|$/{f=dir "/" substr($1,1,length($1)-1); next}
      cm && f && /^    /{sub(/^    /,""); print > f; next} cm && /^  [^ ]/{f=""}'

# 2. keeper + 2 replicas
docker network create "$NET" >/dev/null
cat > "$WORK/keeper.xml" <<EOF
<clickhouse>
  <listen_host>0.0.0.0</listen_host>
  <logger><level>warning</level><console>true</console></logger>
  <keeper_server>
    <tcp_port>9181</tcp_port><server_id>1</server_id>
    <log_storage_path>/var/lib/clickhouse-keeper/log</log_storage_path>
    <snapshot_storage_path>/var/lib/clickhouse-keeper/snapshots</snapshot_storage_path>
    <four_letter_word_white_list>ruok</four_letter_word_white_list>
    <raft_configuration><server><id>1</id><hostname>localhost</hostname><port>9234</port></server></raft_configuration>
  </keeper_server>
</clickhouse>
EOF
docker create --name "$K" --network "$NET" "$K_IMG" >/dev/null
docker cp "$WORK/keeper.xml" "$K:/etc/clickhouse-keeper/keeper_config.xml"
docker start "$K" >/dev/null
for _ in $(seq 1 30); do docker exec "$K" bash -c "echo ruok | nc -w1 127.0.0.1 9181" 2>/dev/null | gq imok && break; sleep 2; done
for i in 0 1; do
  h="chi-argus-clickhouse-argus-cluster-0-$i"
  cat > "$WORK/node$i.xml" <<EOF
<clickhouse>
  <listen_host>0.0.0.0</listen_host>
  <interserver_http_host>$h</interserver_http_host>
  <zookeeper><node><host>$K</host><port>9181</port></node></zookeeper>
  <macros><shard>0</shard><replica>$h</replica></macros>
</clickhouse>
EOF
  docker create --name "$h" --network "$NET" -e CLICKHOUSE_PASSWORD=t "$CH_IMG" >/dev/null
  docker cp "$WORK/node$i.xml" "$h:/etc/clickhouse-server/config.d/node.xml"
  docker cp "$WORK/cluster_alias.xml" "$h:/etc/clickhouse-server/config.d/cluster_alias.xml"
  docker start "$h" >/dev/null
done
for h in "$R0" "$R1"; do
  for _ in $(seq 1 60); do q "$h" 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
  [ "$(q "$h" "SELECT count() FROM system.clusters WHERE cluster='cluster'")" = 2 ] || fail "$h: cluster 'cluster' != 2 replicas"
done

# 3. SigNoz migrator (same args as the chart Job)
for step in "bootstrap" "sync up" "async up"; do
  ok=0; for _ in 1 2 3; do
    # shellcheck disable=SC2086
    docker run --rm --network "$NET" "$MIG_IMG" migrate $step \
      --clickhouse-dsn="tcp://default:t@$R0:9000" --clickhouse-cluster=cluster \
      --clickhouse-replication=true >"$WORK/mig.log" 2>&1 && { ok=1; break; }
  done
  [ $ok = 1 ] || { tail -5 "$WORK/mig.log"; fail "migrate $step"; }
done
for h in "$R0" "$R1"; do
  [ "$(q "$h" "SELECT engine FROM system.tables WHERE database='signoz_logs' AND name='logs_v2'")" = ReplicatedMergeTree ] \
    || fail "$h: logs_v2 not replicated"
done
echo "  ok   migrator: replicated schema on both replicas"

# 4. one Distributed write -> one row per replica (internal_replication)
ins() { q "$1" "INSERT INTO signoz_logs.distributed_logs_v2 (ts_bucket_start, resource_fingerprint, timestamp, id, body)
  SETTINGS insert_distributed_sync = 1 VALUES (toUInt64(toUnixTimestamp(now())), 'r', toUInt64(toUnixTimestamp(now())) * 1000000000, '$2', 'x')"; }
ins "$R0" ha1
for h in "$R0" "$R1"; do
  q "$h" "SYSTEM SYNC REPLICA signoz_logs.logs_v2" >/dev/null
  n=$(q "$h" "SELECT count() FROM signoz_logs.logs_v2 WHERE id='ha1'")
  [ "$n" = 1 ] || fail "$h: ha1 count=$n (want 1; 2 = internal_replication off)"
done
echo "  ok   distributed write lands once, replicated to both"

# 5. replica 0 down -> write via 1 -> 0 catches up
docker stop "$R0" >/dev/null
q "$R1" "INSERT INTO signoz_logs.logs_v2 (ts_bucket_start, resource_fingerprint, timestamp, id, body)
  VALUES (toUInt64(toUnixTimestamp(now())), 'r', toUInt64(toUnixTimestamp(now())) * 1000000000, 'ha2', 'y')"
docker start "$R0" >/dev/null
for _ in $(seq 1 60); do q "$R0" 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
q "$R0" "SYSTEM SYNC REPLICA signoz_logs.logs_v2" >/dev/null
[ "$(q "$R0" "SELECT count() FROM signoz_logs.logs_v2 WHERE id='ha2'")" = 1 ] || fail "replica 0 did not catch up"
echo "  ok   replica outage: write accepted, replica catches up"

# 6. retention via ON CLUSTER reaches both replicas
docker exec "$R0" mkdir -p /etc/argus-retention
for f in tables.tsv columns.tsv apply.sh; do docker cp "$WORK/$f" "$R0:/etc/argus-retention/$f"; done
docker exec -e CH_HOST=localhost -e CLICKHOUSE_PASSWORD=t "$R0" bash /etc/argus-retention/apply.sh | tail -1
for t in signoz_traces.signoz_index_v3 signoz_metrics.samples_v4 signoz_logs.tag_attributes_v2; do
  a=$(q "$R0" "SELECT engine_full FROM system.tables WHERE concat(database,'.',name)='$t'" | sed -n 's/.* TTL \(.*\) SETTINGS .*/\1/p')
  b=$(q "$R1" "SELECT engine_full FROM system.tables WHERE concat(database,'.',name)='$t'" | sed -n 's/.* TTL \(.*\) SETTINGS .*/\1/p')
  [ -n "$a" ] && [ "$a" = "$b" ] || fail "$t TTL differs across replicas: '$a' vs '$b'"
done
for t in logs_v2 distributed_logs_v2; do
  [ "$(q "$R1" "SELECT default_expression FROM system.columns WHERE database='signoz_logs' AND table='$t' AND name='_retention_days'")" = 15 ] \
    || fail "replica 1 $t _retention_days"
done
echo "  ok   retention identical on both replicas"
echo "PASS: HA (2 replicas, internal_replication, outage catch-up, retention ON CLUSTER)"
