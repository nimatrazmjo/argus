# Azure resources for one isolated Argus environment. Nothing here is shared
# across environments. The Helm chart is deployed separately (deploy.sh /
# helmfile) using the `deploy_env` output.

data "azurerm_client_config" "current" {}

data "azurerm_kubernetes_cluster" "aks" {
  name                = var.aks_name
  resource_group_name = coalesce(var.aks_resource_group_name, var.resource_group_name)
}

# workload identity flag is not exported by the azurerm data source
data "azapi_resource" "aks" {
  type                   = "Microsoft.ContainerService/managedClusters@2024-09-01"
  resource_id            = data.azurerm_kubernetes_cluster.aks.id
  response_export_values = ["properties.securityProfile.workloadIdentity.enabled"]
}

locals {
  tags = merge({ app = "argus", env = var.env, managed-by = "terraform" }, var.tags)
  # Globally unique names need a stable suffix (kept in state).
  sfx = random_string.suffix.result
  names = {
    kv    = "kv-argus-${var.env}-${local.sfx}"
    sa    = "stargus${var.env}${local.sfx}"
    sa_bk = "stargusbk${var.env}${local.sfx}"
    pg    = "psql-argus-${var.env}-${local.sfx}"
    id_kv = "id-argus-${var.env}-kvsync"
    id_ch = "id-argus-${var.env}-clickhouse"
  }
  fic_issuer   = data.azurerm_kubernetes_cluster.aks.oidc_issuer_url
  fic_audience = ["api://AzureADTokenExchange"]
}

resource "random_string" "suffix" {
  length  = 4
  upper   = false
  special = false
}

# --- Prerequisites on the existing cluster --------------------------------

resource "terraform_data" "aks_prereqs" {
  lifecycle {
    precondition {
      condition     = data.azurerm_kubernetes_cluster.aks.oidc_issuer_enabled
      error_message = "AKS ${var.aks_name}: enable the OIDC issuer (az aks update --enable-oidc-issuer)."
    }
    precondition {
      condition     = try(data.azapi_resource.aks.output.properties.securityProfile.workloadIdentity.enabled, false)
      error_message = "AKS ${var.aks_name}: enable workload identity (az aks update --enable-workload-identity)."
    }
    precondition {
      condition     = length(data.azurerm_kubernetes_cluster.aks.key_vault_secrets_provider) > 0
      error_message = "AKS ${var.aks_name}: enable the Key Vault Secrets Store CSI add-on (az aks enable-addons -a azure-keyvault-secrets-provider)."
    }
  }
}

# --- Identities (workload identity, no keys) ------------------------------

resource "azurerm_user_assigned_identity" "kv_sync" {
  name                = local.names.id_kv
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.tags
}

resource "azurerm_federated_identity_credential" "kv_sync" {
  name                      = "argus-secrets-sync"
  user_assigned_identity_id = azurerm_user_assigned_identity.kv_sync.id
  issuer                    = local.fic_issuer
  subject                   = "system:serviceaccount:${var.namespace}:argus-secrets-sync"
  audience                  = local.fic_audience
  depends_on                = [terraform_data.aks_prereqs]
}

# ClickHouse: cold tier (prod) + backups (every env).
resource "azurerm_user_assigned_identity" "clickhouse" {
  name                = local.names.id_ch
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.tags
}

resource "azurerm_federated_identity_credential" "clickhouse" {
  name                      = "argus-clickhouse"
  user_assigned_identity_id = azurerm_user_assigned_identity.clickhouse.id
  issuer                    = local.fic_issuer
  subject                   = "system:serviceaccount:${var.namespace}:clickhouse"
  audience                  = local.fic_audience
  depends_on                = [terraform_data.aks_prereqs]
}

moved {
  from = azurerm_user_assigned_identity.clickhouse[0]
  to   = azurerm_user_assigned_identity.clickhouse
}

moved {
  from = azurerm_federated_identity_credential.clickhouse[0]
  to   = azurerm_federated_identity_credential.clickhouse
}

# --- Private endpoints ----------------------------------------------------

locals {
  private_endpoints = merge(
    {
      kv  = { id = azurerm_key_vault.this.id, subresource = "vault", zone = var.private_dns_zone_ids.vault }
      pg  = { id = azurerm_postgresql_flexible_server.keycloak.id, subresource = "postgresqlServer", zone = var.private_dns_zone_ids.postgres }
      evh = { id = azurerm_eventhub_namespace.diag.id, subresource = "namespace", zone = var.private_dns_zone_ids.servicebus }
    },
    var.cold_storage_enabled ? {
      blob = { id = azurerm_storage_account.cold[0].id, subresource = "blob", zone = var.private_dns_zone_ids.blob }
    } : {},
    var.backup.enabled ? {
      backup = { id = azurerm_storage_account.backup[0].id, subresource = "blob", zone = var.private_dns_zone_ids.blob }
    } : {}
  )
}

resource "azurerm_private_endpoint" "this" {
  for_each            = local.private_endpoints
  name                = "pe-argus-${var.env}-${each.key}"
  resource_group_name = var.resource_group_name
  location            = var.location
  subnet_id           = var.private_endpoint_subnet_id
  tags                = local.tags

  private_service_connection {
    name                           = "psc-argus-${var.env}-${each.key}"
    private_connection_resource_id = each.value.id
    subresource_names              = [each.value.subresource]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [each.value.zone]
  }
}
