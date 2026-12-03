# Per-Environment Deployment Plan — DEV / STAGING / PROD

Supersedes the shared-hub model in [`multi-cluster-onboarding-plan.md`](multi-cluster-onboarding-plan.md).
Source estate: `eastus2.md` (IcePanel export).

## Locked decisions

| # | Decision |
|---|---|
| D1 | **One independent Argus per env.** No shared hub, no telemetry crossing env boundaries. Prod holds gov data + live PII. |
| D2 | Argus runs **inside each env's existing AKS**, namespace `argus-system`, beside app namespaces. |
| D3 | Single AKS per env in scope. Private prod spoke `DHSAZ-KUB-ATP` **out of scope** → no hub/agent mode. |
| D4 | Argus **replaces Splunk** (in-cluster `splunk` OTel collectors). |
| D5 | **No LLM** (AIOps NL-query / summaries off). |
| D6 | IaC: **Terraform** (new repo/state) for Azure resources; **helmfile** for in-cluster. |
| D7 | Compliance regime unconfirmed → design for strictest (CJIS + HIPAA + IRS 1075 class controls). |
| D8 | Encryption at rest: **platform-managed keys now**, CMK later (no design blocker). |
| D9 | Access: **named users only**, very few per env, via Okta app assignment. |
| D10 | Alerts → **Microsoft Teams + email**, per-env destinations. |
| D11 | In scope too: non-AKS compute (Container Apps, App Service, Functions) + Azure PaaS logs/metrics. |
| D12 | ClickHouse node pool: **dedicated (tainted) in PROD**; shared nodes + guardrails in DEV/STAGING. |
| D13 | Rollout order: **DEV → STAGING → PROD**. |

## Target architecture (per env, identical shape)

```
            ┌──────────────────────── env AKS (private) ─────────────────────────┐
 app pods ──┤ OTLP ─► argus-node-collector (DS) ─► argus-gateway-collector       │
 Beyla eBPF─┤                                       │ k8sattributes             │
 filelog   ─┤                                       │ redaction (ALL signals)   │
 k8s events─┤                                       │ env stamp                 │
            │                                       ▼                           │
            │                     ClickHouse HA (hot: Premium SSD PVC)          │
            │                       │ cold: Azure Blob (workload identity)      │
            │                       ▼                                           │
            │                     SigNoz ◄── oauth2-proxy ◄── Keycloak ◄── Okta │
            │                       │ alerts → Teams / email                    │
            └───────────────────────┼───────────────────────────────────────────┘
  ILB + private DNS (OTLP 4317/4318, TLS + token) ◄── Container Apps / App Service / Functions (VNet-integrated)
  Event Hub (private endpoint) ◄── diagnostic settings: Postgres, Redis, AppGW WAF, KV, ACS
  Azure Monitor API ◄── azure_monitor receiver (Monitoring Reader, workload identity)
```

Nothing leaves the env. Each env: own Key Vault, storage account, Event Hub, identities, Okta app.

## Retention

| Signal | DEV | STAGING | PROD |
|---|---|---|---|
| Logs | 7d | 14d | 30d hot → 90d total (Blob cold) |
| Traces | 3d | 7d | 7d hot → 30d total |
| Metrics raw | 7d | 14d | 15d |
| Metrics 1h rollup | 30d | 90d | 13 months |

Audit/security logs (k8s audit, Entra/Okta sign-ins, KV access, **Argus access log**) do **not** go to Argus — Log Analytics, ≥1y.

## Gaps vs. current repo (verified)

| Gap | Where |
|---|---|
| Hardcoded secrets (`clickhouse.password: argus123`, `secrets.*`) | `charts/argus/values.yaml` |
| Tenant users with plaintext passwords | `deploy/tenancy/tenant-policies.sql` |
| Metrics pipeline skips `transform/redaction` | `charts/argus/templates/otel.yaml` (gateway metrics pipeline) |
| LLM always deployed | `charts/argus/templates/llm.yaml` |
| Cold tier = SeaweedFS, 2Gi PVCs, `latest` images | `templates/storage.yaml`, `templates/clickhouse.yaml`, `values.yaml` |
| Ingress class hardcoded `traefik` (envs use `traefik-dev` / `traefik-prod`) | `values.yaml` `ingress.className` |
| SigNoz UI not behind SSO (port-forward + admin password) | `templates/sso.yaml`, `templates/ingress.yaml` |
| Mock IdP (HS256 shared secret) | `deploy/sso/idp_mock.py` |
| Paging → ServiceNow mock only; Alertmanager disabled | `templates/paging.yaml`, `deploy/helm/values/kube-prometheus-stack-values.yaml.gotmpl` |
| No `deployment.environment` / `k8s.cluster.name` stamping | `templates/otel.yaml` |
| No k8s events receiver | `templates/otel.yaml` |
| Node collector mounts `/var/lib/docker/containers` (AKS = containerd; `/var/log/pods` is enough) | `templates/otel.yaml` |
| No NetworkPolicy, no backups, no TLS on in-cluster OTLP/ClickHouse | — |
| No Azure IaC | — |

---

## Phase 0 — Chart hardening (no cluster needed)

**Goal:** chart is safe to put on a real cluster.

- Secrets: remove defaults from `values.yaml`; read from Key Vault via Secrets Store CSI (`SecretProviderClass` per secret). `helm template` fails if a required secret ref is missing.
- Tenancy: drop the demo tenant users; single-env cluster → only `admin` + `readonly` ClickHouse users, passwords from KV, `sha256_password`.
- Redaction on **all three** pipelines (traces, logs, metrics attributes). Add patterns relevant to DHS data (DOB, MRN/case IDs, email, phone) — list to confirm with data owners.
- Toggles: `llm.enabled: false` (default), `rum.enabled`, `paging.servicenow.enabled`, `storage.s3Enabled`.
- `environment` + `cluster.name` values → `resource` processor stamps `deployment.environment`, `k8s.cluster.name`.
- `k8sobjects` receiver (events) in gateway.
- Pin `clickhouse-keeper` + `seaweedfs` tags; drop docker hostPath.
- `ingress.className` + `ingress.host` per env.

**Test:** `helm lint`; `helm template` with dev values → no `argus123`, no `llm` Deployment, redaction processor present in all pipelines (grep); `scripts/test-redaction*.sh` extended with metrics + new patterns.

## Phase 1 — Azure storage in chart ✅

- `storage.cold.type`: `seaweedfs` (local) | `azure` (Blob, workload identity, SA `clickhouse`) | `none`. Prod = azure, dev/staging = none (override `ARGUS_COLD_TIER`).
- ClickHouse policy **`tiered`** (volumes `default`/`cold`) — name SigNoz's retention code expects; legacy `tiered_hot_cold` kept. Azure `move_factor` 0.1 (spill to Blob at 90% hot).
- StorageClass `argus-premium` (Premium_ZRS, Retain, expandable) for ClickHouse / Keeper / Pyroscope. Hot disk: dev 64Gi, staging 128Gi, prod 512Gi (`ARGUS_CH_DISK_SIZE`). Pyroscope hostPath PV now local-only.
- Retention: `argus-retention` CronJob (6h) + Job per release, idempotent ALTERs on 36 SigNoz tables incl. ones SigNoz UI skips (`signoz_spans`, `durationSort`, `signoz_index_v2`, `*tag_attributes*`, `attributes_metadata` — hold attribute values). Git wins over UI changes. Rollup = SigNoz 30m aggregates (not 1h).
- Logs use SigNoz per-row `_retention_days` columns → new defaults apply to new rows only.
- Real envs: OTel `clickhouse` exporter off (`otel.rawClickhouseExport.enabled=false`) — no second PII copy in `default.otel_*`.
- Separate UAMIs: KV sync (`ARGUS_KV_CLIENT_ID`) vs ClickHouse Blob (`ARGUS_CH_CLIENT_ID`, "Storage Blob Data Contributor", FIC subject `system:serviceaccount:<ns>:clickhouse`). Bad federation → ClickHouse fails to start (verified offline).

**Test:** `scripts/test-chart-render.sh` (85 checks); `scripts/test-retention-render.sh` (real ClickHouse + SigNoz migrator: tables exist, TTLs, idempotent, cold move + delete).

## Phase 2 — Resource guardrails (shared nodes) ✅

- Prod: ClickHouse 2 replicas (1 shard, ReplicatedMergeTree) Guaranteed 4 CPU / 16Gi (`ARGUS_CH_CPU` / `ARGUS_CH_MEMORY`), Keeper 3 × 1 CPU / 2Gi Guaranteed. Dev/staging: 1 + 1, burstable.
- `cluster` alias lists all replicas with `internal_replication` (Distributed writes land once). Per-query cap `max_memory_usage` (prod 4 GiB); mark cache 1 GiB prod.
- PriorityClass `argus-critical` (100000, `preemptionPolicy: Never` — never evicts app pods) on ClickHouse, Keeper, gateway.
- Anti-affinity on hostname (prod required, else preferred) + soft zone spread. PDBs: operator-managed (`pdbMaxUnavailable: 1`) for CH/Keeper; gateway PDB when replicas > 1.
- Optional data pool: `ARGUS_DATA_NODEPOOL` (nodeSelector `kubernetes.azure.com/agentpool`) + `ARGUS_DATA_TAINT` — ClickHouse/Keeper only.
- Gateway: dev 1 / staging+prod 2 replicas, `memory_limiter` 80/20 % of limit, GOMEMLIMIT 80 % of limit; StatefulSet + PVC `file_storage` queue (prod 20Gi) with unbounded retry so SigNoz outages don't drop data.

**Test:** `scripts/test-chart-render.sh` (99 checks); `scripts/test-ha-render.sh` (2 replicas + keeper in docker: replicated schema, single write per Distributed insert, replica outage catch-up, retention ON CLUSTER identical). Gateway config passes `otelcol validate`.

**Needs:** prod ≥ 3 nodes (keeper hard anti-affinity) with ≥ 4 CPU / 16Gi free each for ClickHouse.

## Phase 3 — Access (Okta → SigNoz) ✅

- Okta is SAML-only → `sso.mode: okta`: Okta SAML → Keycloak realm `argus` (broker, straight redirect to Okta, no Keycloak login page) → oauth2-proxy (OIDC, PKCE, `--allowed-group` = Okta groups) → SigNoz.
- SigNoz SAML/OIDC SSO needs a paid Enterprise license (verified in v0.145 source) → people pass the Okta gate, then log in to SigNoz with their own invited account (per-user roles + audit). Decision: free path, two logins.
- SigNoz root admin from config (`ARGUS_SIGNOZ_ADMIN_EMAIL`, KV `signoz-root-password`) — also closes open self-signup. Analytics + stats reporter explicitly off (v0.145 keys; old env vars were no-ops).
- Ingress (real envs on): `/` → oauth2-proxy, `/auth/realms/argus/` + `/auth/resources/` → Keycloak. Keycloak admin console + master realm not routed. NetworkPolicy: SigNoz only from its namespace.
- Keycloak DB: Azure PostgreSQL (`ARGUS_KC_DB_HOST`, TLS verify-full); local = dev-file. Realm imported on first start only (later realm edits: admin console or delete realm). Single replica (logins pause during restart; existing sessions unaffected).
- Secrets (KV): `keycloak-admin-password`, `keycloak-client-secret`, `keycloak-db-password`, `oauth2-cookie-secret` (32 chars), `signoz-root-password`.
- Per-user access log in oauth2-proxy (email per request). Keycloak login/admin events on.
- Okta team request: [`okta-app-request.md`](okta-app-request.md).

**Test:** `scripts/test-chart-render.sh` (129 checks); `scripts/test-auth-flow.sh` (Keycloak + fake-Okta SAML realm + chart-rendered oauth2-proxy: no session → redirect, allowed group → 200, other group → 403, per-user log).

## Phase 4 — Alerting → Teams + email ✅

- SigNoz alert engine. `argus-alert-sync` Job (per release, root admin): channels `argus-teams` (msteamsv2, KV `teams-webhook-url`) + `argus-email` (SMTP relay via `SIGNOZ_ALERTMANAGER_SIGNOZ_GLOBAL_SMTP__*`, KV `smtp-password`), rule pack `deploy/alerting/baseline-rules.json`. Idempotent; rules labelled `managed_by=argus-sync` removed from the pack are deleted. `TEST_CHANNELS=1` sends a test notification.
- Routing (all envs, same recipients `ARGUS_ALERT_EMAILS`): warning → Teams, critical → Teams + email.
- Baseline pack (10, replaces always-firing demo rules in real envs): pod crashloop, node not ready, node pressure, deployment unavailable, statefulset not ready (ClickHouse/Keeper), job failed (retention/sync), PVC > 70/85 %, node filesystem < 15/8 %, gateway export failing, gateway dropping data.
- Pipeline fixes found here: kube-state-metrics scrape + k8s events moved off the (now 2-replica) gateway to single-replica `argus-cluster` collector (no duplicate series/events); node-exporter was deployed but never scraped → per-node scrape; kubeletstats `volume` group for PVC usage; gateway self-metrics on :8888.
- Deferred: ingress 5xx (Traefik metrics not scraped), DB connection errors (app-specific) — add once app/Traefik metrics are in.

**Test:** `scripts/test-chart-render.sh` (157); `scripts/test-alerting-flow.sh` (real SigNoz + ClickHouse + maildev + fake Teams: all rules accepted, Teams + email delivered, routing stored, idempotent, prune). Collector configs pass `otelcol validate`.

## Phase 5 — Terraform (`infra/terraform`, applied by hand) ✅

- `modules/argus-env` + roots `envs/{dev,staging,prod}`; state: `azurerm` backend in an existing storage account (`backend.hcl`, git-ignored). Resources in the existing RG; existing PE subnet + private DNS zones. Helm not in Terraform — `terraform output deploy_env` feeds `deploy.sh`.
- Creates: Key Vault (RBAC, purge protection, private) with every chart secret (written via ARM/azapi — no data-plane access needed; values in state), UAMI + federated credential for `argus-secrets-sync`; PostgreSQL flexible for Keycloak (private; prod zone-redundant HA); prod: ZRS keyless storage account + `argus-cold` + ClickHouse UAMI/FIC/Blob role; optional tainted `argusdata` node pool.
- Plan fails unless AKS has OIDC issuer, workload identity, Key Vault CSI add-on.
- Deferred to Phase 6/7: Event Hub, diagnostic settings, OTLP ILB/NSG, audit Log Analytics, KV diagnostic logs.

**Test:** `terraform validate` (module + 3 roots), `tflint`, `terraform test` with mocked providers (4 runs: dev/prod resource sets, private-only flags, FIC subjects, secret names vs chart, AKS pre-check failures).

## Phase 6 — Non-AKS + PaaS ingestion ✅

- Apps outside AKS (Container Apps, App Service, Functions; same VNet): internal Azure LB `argus-otlp-external` (4319 gRPC / 4320 HTTP) → gateway receiver `otlp/external` with bearer token (KV `otlp-ingest-token`), optional TLS (`ARGUS_OTLP_TLS_SECRET`). Separate pipelines: env stamp + redaction, no k8s enrichment, no `k8s.cluster.name`. Guide: [`otlp-for-app-teams.md`](otlp-for-app-teams.md).
- PaaS logs (PostgreSQL, Redis, AppGW WAF, Key Vault, ACS, App Service/Functions console, Container Apps env): diagnostic settings (all log categories) → private Event Hub → `azure_event_hub` receiver in single-replica `argus-cluster` (statefulset, on-disk checkpoint).
- Platform metrics: `azure_monitor` receiver (services list in values), same collector.
- Keyless: `argus-cluster-collector` SA + UAMI (workload identity) with Event Hubs Data Receiver + Monitoring Reader. SAS rule exists only because diagnostic settings require one.
- Azure-sourced records tagged `argus.source=azure` → gateway no longer stamps `k8s.cluster.name` on them.
- Terraform: Event Hub namespace + hub + consumer group (private endpoint, trusted services), diagnostic settings from `diagnostic_resource_ids`, collector UAMI/FIC/roles, `otlp-ingest-token`, optional private DNS A record for the LB.

**Test:** `scripts/test-chart-render.sh` (183); `scripts/test-otlp-external.sh` (real collector: 401 without/with wrong token, valid token accepted + redacted + env-only stamp, in-cluster gets cluster name, Azure-sourced doesn't); gateway + cluster configs (Event Hub, Azure Monitor, azure_auth) pass `otelcol validate`; `terraform test` 5/5.

## Phase 7 — Security & resilience

- NetworkPolicy ✅ (ingress only): namespace default-deny (operators too); namespace pods talk except data tier; ClickHouse only from SigNoz, SigNoz collector, migrator, retention, operator (+ gateway if raw export) and peers; Keeper only from ClickHouse/operator/peers; OTLP 4317/4318 from every namespace; external OTLP from `ARGUS_OTLP_ALLOWED_CIDRS` (Terraform `otlp_allowed_cidrs` = env ACA/App Service subnets; default RFC1918); oauth2-proxy/Keycloak from `ARGUS_INGRESS_NAMESPACE` (Terraform default `traefik`); OTel operator webhook 9443 open (API server). Egress open (DNS, Azure, Okta, SMTP, Teams). Live-tested on k3s (kube-router) 18/18 probes; not yet on AKS's engine.
- Internal TLS ✅ (Argus-internal hops; apps keep plaintext OTLP 4317/4318): Terraform `tls.tf` = private CA (10y) + one internal cert (2y, SANs `*.<ns>.svc[.cluster.local]` + replica short names) → KV `argus-tls-*` → CSI Secret `argus-tls`. ClickHouse 9440 for all clients (Go: `secure=true` + `SSL_CERT_DIR` CA; clickhouse-client: CA + hostname verify), replica alias over TLS, NetworkPolicy: clients 9440 only, 8123 operator/SigNoz, 9000/9009 peers. Collectors → gateway `:4327` TLS, gateway → SigNoz collector TLS. Plaintext left: Keeper 2181, replication 9009, operator HTTP 8123. SigNoz schema migrator: TLS without verification (`skip_verify`) — it dials every replica by pod IP from `system.clusters`, which a static cert can't name. Break-glass `ARGUS_INTERNAL_TLS=off`. Live-tested on k3d (2 replicas): migrator, retention, SigNoz, collectors → gateway → SigNoz → ClickHouse all over TLS, cross-replica queries on 9440, no TLS errors.
- Backups ✅ (all envs): Terraform `backup.tf` = separate keyless private account per env, versioned, version-level immutability (unlocked) = retention (dev 7 / staging 14 / prod 35 GZRS), lifecycle delete +7d; ClickHouse UAMI now in every env. Chart `backup.yaml`: daily `argus-backup` CronJob on replica 0 → plain-layout disk `azure_backup` (workload identity), full when none in 6d else incremental on that full, `argus_ops.backup_log`; alert `ArgusBackupStale` (36h). Runbook `docs/runbooks/clickhouse-backup-restore.md`. Test `scripts/test-backup-restore.sh` (chart script + Azurite: full/incr, fresh-server restore, failure logged) 9/9; workload-identity auth to Blob not testable offline. SigNoz DB (sqlite PVC): daily `argus-signoz-snapshot` CronJob → CSI VolumeSnapshot (`csi-azuredisk-vsc`), keeps `ARGUS_BACKUP_RETENTION_DAYS`, deletes failed ones; live-tested on k3d with simulated snapshotter (create/wait/prune/fail).
- Defender for Containers: subscription-wide, not in Terraform; check command in `infra/terraform/README.md`.
- CI ✅ `.github/workflows/ci.yaml` (offline, no Azure creds): `helm lint` (default + TLS/netpol), `scripts/test-chart-render.sh` (all envs), docker suites (redaction, retention, HA, backup/restore), `terraform fmt`/`validate` (3 envs)/module tests. `terraform plan` stays manual (needs Azure + state access).

## Phase 8 — Rollout per env (DEV → STAGING → PROD)

1. `terraform apply` env stack.
2. Import pinned images to env ACR (`deploy/images.txt`).
3. `./deploy.sh --context <env-aks> --env <env>` (new `--env` flag selects helmfile environment).
4. Verify: pods healthy, data landing, tiering, auth, alerts (phase tests).
5. **Parallel run with Splunk ≥ 2 weeks**: compare log volume per namespace, alert parity.
6. Remove `splunk` namespace + Splunk HEC/SignalFx egress.
7. PROD only: change window, dedicated node pool first, watch gateway memory + ClickHouse disk for 1h.

## Phase 9 — Docs cleanup

- Mark `multi-cluster-onboarding-plan.md` superseded; rewrite README "Multi-Cluster Topology".
- Remove stale README security warning (issue #2 closed) or replace with current posture.
- ADRs: per-env isolation, Keycloak SAML bridge, Event Hub PaaS ingestion, Splunk replacement.
- Runbooks: onboarding a non-AKS app, granting a user access, restore drill.

---

## Unresolved questions

1. Okta OIDC supported? (pending — decides Keycloak yes/no)
2. Event Hub private endpoint allowed per env? (pending)
3. SMTP relay host for email alerts?
4. Teams channel per env — owner/webhook creator?
5. Extra PII patterns: DHS ID formats (case #, MRN, client ID)?
6. AKS: OIDC issuer, workload identity, CSI addon already on?
7. Who owns Okta app assignment per env?
8. Splunk saved searches/dashboards to port — list?
