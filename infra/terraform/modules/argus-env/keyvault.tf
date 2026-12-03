# Key Vault: RBAC, purge protection, private only. Secrets are written through
# ARM (azapi, management plane) so `terraform apply` needs no network path to
# the private vault. Secret values live in Terraform state — keep the state
# storage account private and access-controlled.

resource "azurerm_key_vault" "this" {
  name                          = local.names.kv
  resource_group_name           = var.resource_group_name
  location                      = var.location
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  purge_protection_enabled      = true
  soft_delete_retention_days    = 90
  public_network_access_enabled = false
  tags                          = local.tags

  network_acls {
    default_action = "Deny"
    bypass         = "None"
  }
}

resource "azurerm_role_assignment" "kv_sync_secrets_user" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.kv_sync.principal_id
  principal_type       = "ServicePrincipal"
}

# Generated secrets (names match charts/argus/values.yaml secrets.keyvault.objects).
locals {
  generated = {
    # alphanumeric: embedded in DSN/URLs by the chart
    clickhouse-password          = { length = 40, special = false }
    clickhouse-readonly-password = { length = 40, special = false }
    jwt-secret                   = { length = 48, special = false }
    paging-webhook-token         = { length = 40, special = false }
    keycloak-admin-password      = { length = 32, special = false }
    keycloak-client-secret       = { length = 40, special = false }
    oauth2-cookie-secret         = { length = 32, special = false } # exactly 32 bytes
    signoz-root-password         = { length = 32, special = true }  # SigNoz: upper+lower+digit+symbol
  }
}

resource "random_password" "generated" {
  for_each         = local.generated
  length           = each.value.length
  special          = each.value.special
  override_special = "-_!@#%"
  min_upper        = 1
  min_lower        = 1
  min_numeric      = 1
  min_special      = each.value.special ? 1 : 0
}

locals {
  secret_values = merge(
    { for k, v in random_password.generated : k => v.result },
    {
      keycloak-db-password = random_password.pg_admin.result
      otlp-ingest-token    = random_password.otlp_ingest.result
      teams-webhook-url    = var.teams_webhook_url
      smtp-password        = var.smtp_password
      # internal TLS (tls.tf); names = chart secrets.keyvault.objects.tls*
      argus-tls-ca-crt = tls_self_signed_cert.ca.cert_pem
      argus-tls-crt    = tls_locally_signed_cert.internal.cert_pem
      argus-tls-key    = tls_private_key.internal.private_key_pem
    }
  )
}

resource "azapi_resource" "secret" {
  for_each  = nonsensitive(toset(keys(local.secret_values)))
  type      = "Microsoft.KeyVault/vaults/secrets@2023-07-01"
  name      = each.key
  parent_id = azurerm_key_vault.this.id
  body = {
    properties = {
      value       = local.secret_values[each.key]
      contentType = "text/plain"
    }
  }
  sensitive_body_version = { "properties.value" = sha256(local.secret_values[each.key]) }
  response_export_values = []
}
