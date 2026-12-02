# --- Cold tier: Blob (ClickHouse azure_blob_storage disk) -----------------

resource "azurerm_storage_account" "cold" {
  count                           = var.cold_storage_enabled ? 1 : 0
  name                            = local.names.sa
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "ZRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  public_network_access_enabled   = false
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false # workload identity only
  default_to_oauth_authentication = true
  tags                            = local.tags

  blob_properties {
    # No lifecycle delete rule: ClickHouse TTLs own object deletion.
    delete_retention_policy {
      days = 7
    }
    container_delete_retention_policy {
      days = 7
    }
  }

  network_rules {
    default_action = "Deny"
    bypass         = ["None"]
  }
}

resource "azurerm_storage_container" "cold" {
  count                 = var.cold_storage_enabled ? 1 : 0
  name                  = "argus-cold"
  storage_account_id    = azurerm_storage_account.cold[0].id # ARM, no data-plane access needed
  container_access_type = "private"
}

resource "azurerm_role_assignment" "clickhouse_blob" {
  count                = var.cold_storage_enabled ? 1 : 0
  scope                = azurerm_storage_account.cold[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.clickhouse[0].principal_id
  principal_type       = "ServicePrincipal"
}

# --- Keycloak database ----------------------------------------------------

resource "random_password" "pg_admin" {
  length      = 40
  special     = false
  min_upper   = 1
  min_lower   = 1
  min_numeric = 1
}

resource "azurerm_postgresql_flexible_server" "keycloak" {
  name                          = local.names.pg
  resource_group_name           = var.resource_group_name
  location                      = var.location
  version                       = var.postgres.version
  sku_name                      = var.postgres.sku_name
  storage_mb                    = var.postgres.storage_mb
  backup_retention_days         = var.postgres.backup_retention_days
  public_network_access_enabled = false
  administrator_login           = "keycloak"
  administrator_password        = random_password.pg_admin.result
  tags                          = local.tags

  authentication {
    password_auth_enabled         = true
    active_directory_auth_enabled = false
  }

  dynamic "high_availability" {
    for_each = var.postgres.zone_redundant_ha ? [1] : []
    content {
      mode = "ZoneRedundant"
    }
  }

  lifecycle {
    ignore_changes = [zone, high_availability[0].standby_availability_zone]
  }
}

resource "azurerm_postgresql_flexible_server_database" "keycloak" {
  name      = "keycloak"
  server_id = azurerm_postgresql_flexible_server.keycloak.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}

# --- Optional dedicated node pool (ClickHouse + Keeper) -------------------

resource "azurerm_kubernetes_cluster_node_pool" "data" {
  count                 = var.data_nodepool.enabled ? 1 : 0
  name                  = var.data_nodepool.name
  kubernetes_cluster_id = data.azurerm_kubernetes_cluster.aks.id
  vm_size               = var.data_nodepool.vm_size
  node_count            = var.data_nodepool.node_count
  zones                 = var.data_nodepool.zones
  mode                  = "User"
  node_taints           = ["workload=argus:NoSchedule"]
  node_labels           = { "argus.io/pool" = "data" }
  tags                  = local.tags
}
