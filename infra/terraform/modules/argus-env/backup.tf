# --- ClickHouse backups: separate, version-level immutable account --------
# Own account (not the cold tier) so losing or compromising one does not take
# the other. Every blob version is WORM for `immutability_days`; ClickHouse
# can still delete its lock files (deleting a current version only demotes it
# to a protected previous version). Lifecycle deletes after retention + 7d so
# the newest weekly full outlives every incremental built on it.

locals {
  backup_immutability_days = coalesce(var.backup.immutability_days, var.backup.retention_days)
  backup_delete_after_days = var.backup.retention_days + 7
}

resource "azurerm_storage_account" "backup" {
  count                           = var.backup.enabled ? 1 : 0
  name                            = local.names.sa_bk
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.backup.replication
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  public_network_access_enabled   = false
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false # workload identity only
  default_to_oauth_authentication = true
  tags                            = local.tags

  blob_properties {
    versioning_enabled = true # required by version-level immutability
    delete_retention_policy {
      days = 7
    }
    container_delete_retention_policy {
      days = 7
    }
  }

  # Unlocked: can be shortened/removed. Lock by hand once restore drills pass
  # (az storage account blob-service-properties ... irreversible).
  immutability_policy {
    state                         = "Unlocked"
    period_since_creation_in_days = local.backup_immutability_days
    allow_protected_append_writes = false
  }

  network_rules {
    default_action = "Deny"
    bypass         = ["None"]
  }

  lifecycle {
    precondition {
      condition     = local.backup_immutability_days <= local.backup_delete_after_days
      error_message = "backup.immutability_days must be <= retention_days + 7 (lifecycle could not delete)."
    }
  }
}

resource "azurerm_storage_container" "backup" {
  count                 = var.backup.enabled ? 1 : 0
  name                  = "argus-backup"
  storage_account_id    = azurerm_storage_account.backup[0].id
  container_access_type = "private"
}

resource "azurerm_storage_management_policy" "backup" {
  count              = var.backup.enabled ? 1 : 0
  storage_account_id = azurerm_storage_account.backup[0].id

  rule {
    name    = "expire-backups"
    enabled = true
    filters {
      blob_types   = ["blockBlob"]
      prefix_match = ["argus-backup/"]
    }
    actions {
      base_blob {
        delete_after_days_since_creation_greater_than = local.backup_delete_after_days
      }
      version {
        delete_after_days_since_creation = local.backup_delete_after_days
      }
    }
  }
}

resource "azurerm_role_assignment" "clickhouse_backup" {
  count                = var.backup.enabled ? 1 : 0
  scope                = azurerm_storage_account.backup[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.clickhouse.principal_id
  principal_type       = "ServicePrincipal"
}
