# Non-secret deploy inputs for `./deploy.sh --env <env>` (helmfile -e <env>).
output "deploy_env" {
  description = "ARGUS_* environment variables for the chart deploy."
  value = merge(
    {
      ARGUS_CLUSTER_NAME            = var.aks_name
      ARGUS_KV_NAME                 = azurerm_key_vault.this.name
      ARGUS_KV_TENANT_ID            = data.azurerm_client_config.current.tenant_id
      ARGUS_KV_CLIENT_ID            = azurerm_user_assigned_identity.kv_sync.client_id
      ARGUS_KC_DB_HOST              = azurerm_postgresql_flexible_server.keycloak.fqdn
      ARGUS_KC_DB_NAME              = azurerm_postgresql_flexible_server_database.keycloak.name
      ARGUS_KC_DB_USER              = azurerm_postgresql_flexible_server.keycloak.administrator_login
      ARGUS_COLD_TIER               = var.cold_storage_enabled ? "azure" : "none"
      ARGUS_COLLECTOR_CLIENT_ID     = azurerm_user_assigned_identity.collector.client_id
      ARGUS_EVENTHUB_NAMESPACE      = "${azurerm_eventhub_namespace.diag.name}.servicebus.windows.net"
      ARGUS_MONITOR_SUBSCRIPTION_ID = data.azurerm_client_config.current.subscription_id
      ARGUS_CH_CLIENT_ID            = azurerm_user_assigned_identity.clickhouse.client_id
    },
    var.backup.enabled ? {
      ARGUS_BACKUP_ACCOUNT        = azurerm_storage_account.backup[0].name
      ARGUS_BACKUP_CONTAINER      = azurerm_storage_container.backup[0].name
      ARGUS_BACKUP_RETENTION_DAYS = tostring(var.backup.retention_days)
    } : { ARGUS_BACKUP = "off" },
    var.cold_storage_enabled ? {
      ARGUS_BLOB_ACCOUNT   = azurerm_storage_account.cold[0].name
      ARGUS_BLOB_CONTAINER = azurerm_storage_container.cold[0].name
    } : {},
    var.otlp_dns == null ? {} : {
      ARGUS_OTLP_LB_IP = var.otlp_dns.ip
      ARGUS_OTLP_HOST  = trimsuffix(azurerm_private_dns_a_record.otlp[0].fqdn, ".")
    },
    length(var.otlp_allowed_cidrs) == 0 ? {} : { ARGUS_OTLP_ALLOWED_CIDRS = join(",", var.otlp_allowed_cidrs) },
    length(var.ingress_namespaces) == 0 ? {} : { ARGUS_INGRESS_NAMESPACE = join(",", var.ingress_namespaces) },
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
