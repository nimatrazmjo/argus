# Argus — Terraform (per environment, applied by hand)

One root per environment (`envs/dev`, `envs/staging`, `envs/prod`) using
`modules/argus-env`. Nothing is shared between environments. The Helm chart is
**not** deployed by Terraform — `deploy.sh` / helmfile consume the `deploy_env`
output.

## What it creates (in the existing resource group)

| | dev | staging | prod |
|---|---|---|---|
| Key Vault (RBAC, purge protection, private endpoint) + all chart secrets | ✅ | ✅ | ✅ |
| UAMI `kvsync` + federated credential → `argus-secrets-sync` SA | ✅ | ✅ | ✅ |
| PostgreSQL flexible (Keycloak), private endpoint | B1ms | B2s | D2ds_v5, zone-redundant HA |
| UAMI `clickhouse` + federated credential → `clickhouse` SA | ✅ | ✅ | ✅ |
| Cold-tier storage account (ZRS, keyless) + `argus-cold` | – | – | ✅ |
| Backup storage account (keyless, private, versioned, version-level immutable **unlocked**) + `argus-backup` + lifecycle delete | ZRS, 7d | ZRS, 14d | GZRS, 35d |
| Tainted node pool `argusdata` (ClickHouse + Keeper) | – | – | opt-in |
| Event Hub (private) + diagnostic settings on `diagnostic_resource_ids` | ✅ | ✅ | ✅ |
| UAMI `collector` (Event Hubs Data Receiver, Monitoring Reader) | ✅ | ✅ | ✅ |
| `otlp-ingest-token` + optional private DNS record for the OTLP LB | ✅ | ✅ | ✅ |
| Internal TLS: private CA + internal cert → KV `argus-tls-*` (`tls.tf`) | ✅ | ✅ | ✅ |

Existing inputs: resource group, AKS cluster, private-endpoint subnet, private
DNS zones (`privatelink.vaultcore.azure.net`, `privatelink.blob.core.windows.net`, `privatelink.servicebus.windows.net`,
`privatelink.postgres.database.azure.com`).

Pre-checks fail the plan unless the AKS cluster has the OIDC issuer, workload
identity and the Key Vault Secrets Store CSI add-on.

## Run

```bash
cd envs/prod
cp backend.hcl.example backend.hcl            # existing state storage account
cp terraform.tfvars.example terraform.tfvars  # ids of existing resources
export TF_VAR_teams_webhook_url='https://...' TF_VAR_smtp_password='...'

terraform init -backend-config=backend.hcl
terraform plan -out tfplan
terraform apply tfplan

# chart deploy inputs
eval "$(terraform output -json deploy_env | python3 -c 'import json,sys; [print(f"export {k}={v!r}") for k,v in json.load(sys.stdin).items()]')"
```

Then set the remaining (non-Terraform) chart inputs — `ARGUS_INGRESS_HOST`,
`ARGUS_OKTA_*`, `ARGUS_SIGNOZ_ADMIN_EMAIL`, `ARGUS_ALERT_EMAILS`, `ARGUS_SMTP_*` —
and run `./deploy.sh --env prod`.

## Notes

- `otlp_allowed_cidrs` (tfvars, not committed — repo is public): the Container
  Apps infra subnet and App Service/Functions VNet-integration subnets of the
  env (`Microsoft.App/environments` / `Microsoft.Web/serverFarms` delegations).
  Empty = any RFC1918 source. `ingress_namespaces` defaults to `traefik`.

- Secrets are written via ARM (`azapi`), so apply needs no network path to the
  private Key Vault. **Secret values are in Terraform state**: the state account
  must be private, Entra-auth only, and readable by the Argus operators only.
- Rotating a secret: `terraform apply -replace='module.argus.random_password.generated["<name>"]'`,
  then restart the consuming pods (CSI sync).
- Keycloak uses the PostgreSQL admin login (`keycloak`); TLS `verify-full`.
- Internal cert (2y) re-issues on any `apply` within 60 days of expiry —
  apply at least monthly, then pods pick it up via CSI rotation (ClickHouse and
  collectors reload certs). CA rotation: `-replace=module.argus.tls_private_key.ca`
  then restart all Argus pods.
- Backups: blob versions are WORM for `backup.retention_days`, deleted by
  lifecycle at +7d. Lock immutability by hand after the first restore drill
  (irreversible): `docs/runbooks/clickhouse-backup-restore.md`.
- Defender for Containers is subscription-wide and not managed here. Check:
  `az security pricing show -n Containers --query pricingTier` (want `Standard`).

## Tests (offline)

```bash
cd modules/argus-env && terraform init -backend=false && terraform test
```
Mocked providers: dev/prod resource sets, private-only settings, FIC subjects,
secret names vs the chart, and the AKS pre-checks.
