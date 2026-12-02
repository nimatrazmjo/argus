# Non-secret deploy inputs for `./deploy.sh --env <env>` (helmfile -e <env>).
output "deploy_env" {
  description = "ARGUS_* environment variables for the chart deploy."
  value = merge(
    {
      ARGUS_CLUSTER_NAME = var.aks_name
      ARGUS_KV_NAME      = azurerm_key_vault.this.name
      ARGUS_KV_TENANT_ID = data.azurerm_client_config.current.tenant_id
      ARGUS_KV_CLIENT_ID = azurerm_user_assigned_identity.kv_sync.client_id
      ARGUS_KC_DB_HOST   = azurerm_postgresql_flexible_server.keycloak.fqdn
      ARGUS_KC_DB_NAME   = azurerm_postgresql_flexible_server_database.keycloak.name
      ARGUS_KC_DB_USER   = azurerm_postgresql_flexible_server.keycloak.administrator_login
      ARGUS_COLD_TIER    = var.cold_storage_enabled ? "azure" : "none"
    },
    var.cold_storage_enabled ? {
      ARGUS_BLOB_ACCOUNT   = azurerm_storage_account.cold[0].name
      ARGUS_BLOB_CONTAINER = azurerm_storage_container.cold[0].name
      ARGUS_CH_CLIENT_ID   = azurerm_user_assigned_identity.clickhouse[0].client_id
    } : {},
    var.data_nodepool.enabled ? {
      ARGUS_DATA_NODEPOOL = var.data_nodepool.name
      ARGUS_DATA_TAINT    = "workload=argus:NoSchedule"
    } : {}
  )
}

output "key_vault_secret_names" {
  description = "Secrets created in Key Vault (values in state only)."
  value       = sort(keys(local.generated))
}
