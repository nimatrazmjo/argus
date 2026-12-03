#!/usr/bin/env bash
# scripts/test-backup-restore.sh — Runs the chart's real backup.sh against
# ClickHouse (chart image) + Azurite, then restores on a fresh server.
# Proves: plain-layout Azure disk, weekly-full/incremental choice, backup_log,
# restore from an incremental (full + incr) on a server with no local state,
# failure path logged + non-zero exit. Workload identity is NOT covered (Azurite
# uses an account key). Needs: docker, helm.
set -euo pipefail
# grep -q quits early -> SIGPIPE upstream -> pipefail flakes; read all input first
gq() { local in; in=$(cat); grep -q "$@" <<<"$in"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
WORK="$(mktemp -d -t argus-backup.XXXXXX)"
NET="argus-bk-$$"; AZ="argus-bk-azurite-$$"; CH="argus-bk-ch-$$"; CH2="argus-bk-ch2-$$"
IMG="$(awk '/^  serverImage:/{print $2}' charts/argus/values.yaml)"
cleanup() { docker rm -f "$AZ" "$CH" "$CH2" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT

PASS=0
ok()   { echo "  ok   $*"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $*" >&2; exit 1; }

# Azurite's well-known dev key (public, not a secret)
KEY='Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw=='
cat > "$WORK/backup.xml" <<EOF
<clickhouse>
  <storage_configuration><disks><azure_backup>
    <type>object_storage</type>
    <object_storage_type>azure_blob_storage</object_storage_type>
    <metadata_type>plain</metadata_type>
    <storage_account_url>http://$AZ:10000/devstoreaccount1</storage_account_url>
    <container_name>argus-backup</container_name>
    <account_name>devstoreaccount1</account_name>
    <account_key>$KEY</account_key>
  </azure_backup></disks></storage_configuration>
  <backups><allowed_disk>azure_backup</allowed_disk></backups>
</clickhouse>
EOF

# the script exactly as the chart renders it
helm template a charts/argus --set backup.enabled=true --set backup.azure.storageAccount=st \
  --set clickhouse.azureClientId=c -s templates/backup.yaml 2>/dev/null \
  | awk '/^  backup.sh: \|/{p=1; next} p && /^---/{exit} p && /^[^ ]/{exit} p' | sed 's/^    //' > "$WORK/backup.sh"
grep -q 'BACKUP \$dbs TO Disk' "$WORK/backup.sh" || fail "could not extract backup.sh from chart"

start_ch() { # <name>
  docker create --name "$1" --network "$NET" -e CLICKHOUSE_SKIP_USER_SETUP=1 "$IMG" >/dev/null
  docker cp "$WORK/backup.xml" "$1:/etc/clickhouse-server/config.d/backup.xml"
  docker cp "$WORK/backup.sh" "$1:/tmp/backup.sh"
  docker start "$1" >/dev/null
  for _ in $(seq 1 60); do docker exec "$1" clickhouse-client -q "SELECT 1" >/dev/null 2>&1 && return; sleep 1; done
  fail "$1 did not start"
}
q()   { docker exec "$1" clickhouse-client -q "$2"; }
run() { docker exec -e CH_HOST=localhost -e CLICKHOUSE_PASSWORD= -e DISK=azure_backup -e CH_CLUSTER= \
          -e LOG_DAYS=60 -e TIMEOUT_SECONDS=120 "$1" bash /tmp/backup.sh; }

echo "== setup ($IMG + Azurite)"
docker network create "$NET" >/dev/null
docker run -d --name "$AZ" --network "$NET" mcr.microsoft.com/azure-storage/azurite:latest \
  azurite-blob --blobHost 0.0.0.0 --skipApiVersionCheck --loose >/dev/null
start_ch "$CH"
q "$CH" "SELECT metadata_type FROM system.disks WHERE name = 'azure_backup'" | gq Plain && ok "azure_backup disk is plain" || fail "disk"

q "$CH" "CREATE DATABASE signoz_logs"
q "$CH" "CREATE TABLE signoz_logs.logs (ts DateTime, body String) ENGINE = MergeTree ORDER BY ts"
q "$CH" "INSERT INTO signoz_logs.logs SELECT now() - number, 'old' FROM numbers(100000)"

echo "== backups"
run "$CH" > "$WORK/r1" 2>&1 || { cat "$WORK/r1"; fail "first run"; }
grep -q '^backup full full/' "$WORK/r1" && ok "first run = full" || fail "first run not full"
q "$CH" "INSERT INTO signoz_logs.logs SELECT now(), 'new' FROM numbers(777)"
run "$CH" > "$WORK/r2" 2>&1 || { cat "$WORK/r2"; fail "second run"; }
grep -q '^backup incr incr/.*(base full/' "$WORK/r2" && ok "next run = incremental on the full" || fail "second run not incr"
[ "$(q "$CH" "SELECT countIf(status = 'BACKUP_CREATED') FROM argus_ops.backup_log")" = 2 ] && ok "backup_log has both runs" || fail "backup_log"
grep -q 'argus_ops' "$WORK/r1" && fail "argus_ops backed up" || ok "argus_ops/system excluded"
incr=$(q "$CH" "SELECT name FROM argus_ops.backup_log WHERE kind = 'incr' ORDER BY ts DESC LIMIT 1")

echo "== restore on a fresh server (no local state)"
start_ch "$CH2"
q "$CH2" "RESTORE DATABASE signoz_logs FROM Disk('azure_backup', '$incr')" >/dev/null
[ "$(q "$CH2" "SELECT count() FROM signoz_logs.logs")" = 100777 ] && ok "restore full + incr: all rows" || fail "row count"
[ "$(q "$CH2" "SELECT countIf(body = 'new') FROM signoz_logs.logs")" = 777 ] && ok "restore has incremental rows" || fail "incr rows"

echo "== failure path"
docker stop "$AZ" >/dev/null
if run "$CH" > "$WORK/r3" 2>&1; then cat "$WORK/r3"; fail "backup with storage down should fail"; fi
ok "storage down -> non-zero exit"
q "$CH" "SELECT status FROM argus_ops.backup_log ORDER BY ts DESC LIMIT 1" | gq BACKUP_FAILED \
  && ok "failure logged in backup_log" || { cat "$WORK/r3"; fail "failure not logged"; }

echo "PASS: $PASS checks"
