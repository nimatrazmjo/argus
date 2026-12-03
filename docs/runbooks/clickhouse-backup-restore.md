# ClickHouse backup & restore

One Argus per env; each env backs up to its own storage account
(`stargusbk<env><sfx>`, Terraform `backup.tf`). Nothing crosses envs.

## How backups work

| | |
|---|---|
| Job | CronJob `argus-backup`, daily `41 2 * * *` UTC (`ARGUS_BACKUP_SCHEDULE`) |
| Kind | **full** if no successful full in the last 6 days, else **incremental** against that full. Restore = full + one incremental. |
| Runs on | replica 0 (`chi-argus-clickhouse-argus-cluster-0-0`); replicated data is the same on every replica |
| Target | ClickHouse disk `azure_backup` → container `argus-backup`, plain layout (real file names, no local metadata: any server can restore) |
| Auth | workload identity `clickhouse` SA → UAMI `id-argus-<env>-clickhouse` (Storage Blob Data Contributor). No keys. |
| Contents | every database except `system`, `information_schema`, `argus_ops` |
| Log | `argus_ops.backup_log` (replicated, 60-day TTL) |
| Immutability | every blob version WORM for `retention_days` (version-level, **Unlocked**) |
| Expiry | Blob lifecycle deletes at `retention_days + 7` (dev 7 → 14, staging 14 → 21, prod 35 → 42) |
| Alerts | `K8sJobFailed` (any failed run), `ArgusBackupStale` (no success in 36h, critical → Teams + email) |

Restore window = `retention_days`. Backups never hold data older than
`retention_days + 7` + the table's own TTL — PII does not outlive policy by more
than that.

## Check status

```bash
NS=argus-system
CH() { kubectl -n $NS exec chi-argus-clickhouse-argus-cluster-0-0-0 -- clickhouse-client --password "$(kubectl -n $NS get secret argus-clickhouse-secret -o jsonpath='{.data.CLICKHOUSE_PASSWORD}' | base64 -d)" -q "$1"; }
CH "SELECT ts, name, kind, base, status, formatReadableSize(bytes), error FROM argus_ops.backup_log ORDER BY ts DESC LIMIT 10 FORMAT PrettyCompact"
kubectl -n $NS get cronjob argus-backup; kubectl -n $NS logs job/<last-job>
```

Run one now: `kubectl -n $NS create job --from=cronjob/argus-backup argus-backup-manual-$(date +%s)`

## Restore

Pick a `BACKUP_CREATED` row. Restoring an `incr/...` name pulls its base full
automatically (base must still exist — within the restore window it does).

**Side-by-side (preferred, no downtime)** — restore into new names, inspect, then swap:

```bash
B="incr/20261203T024100Z"
CH "RESTORE DATABASE signoz_logs AS signoz_logs_restore FROM Disk('azure_backup', '$B')"
CH "SELECT count() FROM signoz_logs_restore.logs_v2"
```

Replicated tables restore with new ZooKeeper paths under `AS`; drop the
`_restore` databases when done (`DROP DATABASE signoz_logs_restore ON CLUSTER cluster SYNC`).

**In place (data loss / cluster rebuilt)**:

1. Stop writers: `kubectl -n $NS scale deploy/signoz-otel-collector --replicas=0` (gateway keeps buffering on its persistent queue).
2. Per database: `CH "DROP DATABASE <db> ON CLUSTER cluster SYNC"` then
   `CH "RESTORE DATABASE <db> ON CLUSTER cluster FROM Disk('azure_backup', '$B')"`.
3. Scale `signoz-otel-collector` back; `kubectl -n $NS create job --from=cronjob/argus-retention argus-retention-after-restore` re-applies TTLs.
4. Nothing else: the next run takes an incremental against the existing full
   (or a full if `backup_log` was lost with the cluster).

## Restore drill (quarterly, every env)

1. Pick the newest `incr/` from `backup_log`.
2. Side-by-side restore `signoz_logs`, `signoz_traces`, `signoz_metrics` with `AS <db>_drill`.
3. Compare `count()` of a few tables with the live ones for the backup's day.
4. Drop the `_drill` databases. Record date, backup name, duration, row counts.

Offline proof of the mechanics (chart script, Azurite, fresh-server restore):
`scripts/test-backup-restore.sh`.

## Lock immutability (after the first successful drill)

Version-level immutability is created **Unlocked** (can still be shortened).
Locking is irreversible — not even subscription owners can delete versions
before they expire:

```bash
az storage account update -g <rg> -n stargusbk<env><sfx> --immutability-state Locked
```

Then set `immutability_policy.state = "Locked"` in `backup.tf` so Terraform matches.

## SigNoz DB (users, dashboards, channels, saved views)

CronJob `argus-signoz-snapshot`, daily `17 3 * * *` UTC: CSI VolumeSnapshot of
PVC `signoz-storage` (class `csi-azuredisk-vsc`, incremental Azure Disk
snapshots), keeps the newest `ARGUS_BACKUP_RETENTION_DAYS` (default 14) ready
snapshots. Crash-consistent; sqlite recovers as after a power loss. Alert rules
are re-synced from git (`deploy/alerting/baseline-rules.json`) anyway.
`ARGUS_SIGNOZ_SNAPSHOT=off` disables it. Covered by `ArgusBackupStale`.

```bash
kubectl -n $NS get volumesnapshot -l app.kubernetes.io/name=argus-signoz-snapshot
```

Restore (SigNoz down for a few minutes):

```bash
SNAP=signoz-db-20261203t031700z
SIZE=$(kubectl -n $NS get pvc signoz-storage -o jsonpath='{.spec.resources.requests.storage}')
SC=$(kubectl -n $NS get pvc signoz-storage -o jsonpath='{.spec.storageClassName}')
kubectl -n $NS scale deploy/signoz --replicas=0
kubectl -n $NS delete pvc signoz-storage --wait
kubectl -n $NS apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: signoz-storage
  labels: {app.kubernetes.io/name: signoz, app.kubernetes.io/managed-by: Helm}
  annotations: {meta.helm.sh/release-name: argus, meta.helm.sh/release-namespace: $NS}
spec:
  storageClassName: $SC
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: $SIZE}}
  dataSource: {apiGroup: snapshot.storage.k8s.io, kind: VolumeSnapshot, name: $SNAP}
EOF
kubectl -n $NS scale deploy/signoz --replicas=1
```

Helm labels/annotations let the next `deploy.sh` adopt the PVC.

## Not backed up

- Keycloak: realm is rebuilt from the chart; its PostgreSQL has Azure PITR
  (`postgres.backup_retention_days`).
- Keeper: rebuilt from ClickHouse on restore.
