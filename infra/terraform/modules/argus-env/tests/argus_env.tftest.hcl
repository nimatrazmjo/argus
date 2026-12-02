# Offline plan tests (mocked providers): `terraform test` in modules/argus-env.

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = { tenant_id = "00000000-0000-0000-0000-00000000aaaa" }
  }
  mock_data "azurerm_kubernetes_cluster" {
    defaults = {
      id                         = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.ContainerService/managedClusters/aks"
      oidc_issuer_enabled        = true
      oidc_issuer_url            = "https://eastus2.oic.prod-aks.azure.com/tenant/issuer/"
      key_vault_secrets_provider = [{ secret_rotation_enabled = true, secret_rotation_interval = "2m", secret_identity = [] }]
    }
  }
  mock_resource "azurerm_key_vault" {
    defaults = { id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.KeyVault/vaults/kv" }
  }
  mock_resource "azurerm_storage_account" {
    defaults = { id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/sa" }
  }
  mock_resource "azurerm_postgresql_flexible_server" {
    defaults = { id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg", fqdn = "pg.postgres.database.azure.com" }
  }
  mock_resource "azurerm_eventhub_namespace" {
    defaults = { id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.EventHub/namespaces/evh" }
  }
  mock_resource "azurerm_eventhub" {
    defaults = { id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.EventHub/namespaces/evh/eventhubs/argus-diagnostics" }
  }
  mock_resource "azurerm_eventhub_namespace_authorization_rule" {
    defaults = { id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.EventHub/namespaces/evh/authorizationRules/argus-diagnostics-send" }
  }
  mock_data "azurerm_monitor_diagnostic_categories" {
    defaults = { log_category_types = ["PostgreSQLLogs", "PostgreSQLFlexSessions"], metrics = ["AllMetrics"] }
  }
  mock_resource "azurerm_private_dns_a_record" {
    defaults = { fqdn = "otlp-argus.internal.agency.test." }
  }
  mock_resource "azurerm_user_assigned_identity" {
    defaults = { id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id", principal_id = "11111111-1111-1111-1111-111111111111", client_id = "22222222-2222-2222-2222-222222222222" }
  }
}

mock_provider "azapi" {
  mock_data "azapi_resource" {
    defaults = { output = { properties = { securityProfile = { workloadIdentity = { enabled = true } } } } }
  }
}

mock_provider "random" {
  mock_resource "random_string" {
    defaults = { result = "a1b2" } # real: 4 chars; keeps names within Azure limits
  }
}

variables {
  resource_group_name        = "rg-argus"
  aks_name                   = "aks-test"
  private_endpoint_subnet_id = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.Network/virtualNetworks/v/subnets/pe"
  private_dns_zone_ids = {
    vault    = "/subscriptions/s/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
    blob     = "/subscriptions/s/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"
    postgres = "/subscriptions/s/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.postgres.database.azure.com"
    servicebus = "/subscriptions/s/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.servicebus.windows.net"
  }
  teams_webhook_url = "https://example.webhook/teams"
  smtp_password     = "smtp-secret"
}

run "dev_hot_only" {
  command = apply
  variables {
    env = "dev"
  }
  assert {
    condition     = length(azurerm_storage_account.cold) == 0 && length(azurerm_user_assigned_identity.clickhouse) == 0
    error_message = "dev must not create the Blob cold tier"
  }
  assert {
    condition     = toset(keys(azurerm_private_endpoint.this)) == toset(["kv", "pg", "evh"])
    error_message = "dev private endpoints: kv + pg + evh"
  }
  assert {
    condition     = azurerm_federated_identity_credential.kv_sync.subject == "system:serviceaccount:argus-system:argus-secrets-sync"
    error_message = "kv sync FIC subject must match the chart ServiceAccount"
  }
  assert {
    condition     = output.deploy_env["ARGUS_COLD_TIER"] == "none" && !contains(keys(output.deploy_env), "ARGUS_BLOB_ACCOUNT")
    error_message = "dev deploy_env must select no cold tier"
  }
  assert {
    condition = toset(keys(azapi_resource.secret)) == toset([
      "clickhouse-password", "clickhouse-readonly-password", "jwt-secret", "paging-webhook-token",
      "keycloak-admin-password", "keycloak-client-secret", "keycloak-db-password",
      "oauth2-cookie-secret", "signoz-root-password", "teams-webhook-url", "smtp-password", "otlp-ingest-token",
    ])
    error_message = "Key Vault secrets must match charts/argus/values.yaml secrets.keyvault.objects"
  }
  assert {
    condition     = random_password.generated["oauth2-cookie-secret"].length == 32 && !random_password.generated["oauth2-cookie-secret"].special
    error_message = "oauth2-proxy cookie secret must be exactly 32 chars"
  }
  assert {
    condition     = azurerm_key_vault.this.public_network_access_enabled == false && azurerm_key_vault.this.purge_protection_enabled
    error_message = "Key Vault must be private with purge protection"
  }
  assert {
    condition     = azurerm_postgresql_flexible_server.keycloak.public_network_access_enabled == false
    error_message = "PostgreSQL must be private"
  }
}

run "prod_cold_tier_and_pool" {
  command = apply
  variables {
    env                  = "prod"
    cold_storage_enabled = true
    postgres             = { sku_name = "GP_Standard_D2ds_v5", zone_redundant_ha = true }
    data_nodepool        = { enabled = true }
  }
  assert {
    condition     = azurerm_storage_account.cold[0].shared_access_key_enabled == false && azurerm_storage_account.cold[0].public_network_access_enabled == false
    error_message = "cold storage must be private, keyless"
  }
  assert {
    condition     = azurerm_storage_account.cold[0].account_replication_type == "ZRS"
    error_message = "cold storage must be ZRS"
  }
  assert {
    condition     = azurerm_federated_identity_credential.clickhouse[0].subject == "system:serviceaccount:argus-system:clickhouse"
    error_message = "ClickHouse FIC subject must match the chart ServiceAccount"
  }
  assert {
    condition     = azurerm_role_assignment.clickhouse_blob[0].role_definition_name == "Storage Blob Data Contributor"
    error_message = "ClickHouse needs Blob data access"
  }
  assert {
    condition     = toset(keys(azurerm_private_endpoint.this)) == toset(["kv", "pg", "evh", "blob"])
    error_message = "prod private endpoints: kv + pg + evh + blob"
  }
  assert {
    condition     = output.deploy_env["ARGUS_COLD_TIER"] == "azure" && output.deploy_env["ARGUS_DATA_TAINT"] == "workload=argus:NoSchedule"
    error_message = "prod deploy_env must carry cold tier + data pool"
  }
  assert {
    condition     = length(azurerm_postgresql_flexible_server.keycloak.high_availability) == 1
    error_message = "prod PostgreSQL must be zone-redundant HA"
  }
}

run "rejects_cluster_without_workload_identity" {
  command = plan
  variables {
    env = "dev"
  }
  override_data {
    target = data.azapi_resource.aks
    values = { output = { properties = { securityProfile = { workloadIdentity = { enabled = false } } } } }
  }
  expect_failures = [terraform_data.aks_prereqs]
}

run "rejects_cluster_without_csi_addon" {
  command = plan
  variables {
    env = "dev"
  }
  override_data {
    target = data.azurerm_kubernetes_cluster.aks
    values = {
      id                         = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.ContainerService/managedClusters/aks"
      oidc_issuer_enabled        = true
      oidc_issuer_url            = "https://issuer/"
      key_vault_secrets_provider = []
    }
  }
  expect_failures = [terraform_data.aks_prereqs]
}

run "paas_ingest" {
  command = apply
  variables {
    env                     = "staging"
    diagnostic_resource_ids = { postgres = "/subscriptions/s/resourceGroups/app/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg1", redis = "/subscriptions/s/resourceGroups/app/providers/Microsoft.Cache/redis/r1" }
    monitor_scopes          = ["/subscriptions/s/resourceGroups/app"]
    otlp_dns                = { zone_name = "internal.agency.test", zone_resource_group = "dns", ip = "10.1.2.3" }
  }
  assert {
    condition     = azurerm_eventhub_namespace.diag.public_network_access_enabled == false && azurerm_eventhub_namespace.diag.network_rulesets[0].trusted_service_access_enabled
    error_message = "Event Hub must be private, reachable by Azure Monitor (trusted services)"
  }
  assert {
    condition     = length(azurerm_monitor_diagnostic_setting.argus) == 2 && length(azurerm_monitor_diagnostic_setting.argus["postgres"].enabled_log) == 2
    error_message = "diagnostic setting per resource with every log category"
  }
  assert {
    condition     = azurerm_federated_identity_credential.collector.subject == "system:serviceaccount:argus-system:argus-cluster-collector"
    error_message = "collector FIC subject must match the chart ServiceAccount"
  }
  assert {
    condition     = azurerm_role_assignment.collector_eventhub.role_definition_name == "Azure Event Hubs Data Receiver" && keys(azurerm_role_assignment.collector_monitoring) == ["/subscriptions/s/resourceGroups/app"]
    error_message = "collector roles: Event Hub receive + Monitoring Reader on given scopes"
  }
  assert {
    condition     = output.deploy_env["ARGUS_OTLP_LB_IP"] == "10.1.2.3" && output.deploy_env["ARGUS_OTLP_HOST"] == "otlp-argus.internal.agency.test"
    error_message = "deploy_env must carry the OTLP LB IP + host"
  }
  assert {
    condition     = endswith(output.deploy_env["ARGUS_EVENTHUB_NAMESPACE"], ".servicebus.windows.net")
    error_message = "deploy_env Event Hub namespace FQDN"
  }
}
