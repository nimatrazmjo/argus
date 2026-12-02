# --- PaaS diagnostic logs -> Event Hub -> argus-cluster collector ----------

resource "azurerm_eventhub_namespace" "diag" {
  name                          = "evhns-argus-${var.env}-${local.sfx}"
  resource_group_name           = var.resource_group_name
  location                      = var.location
  sku                           = "Standard"
  capacity                      = var.eventhub_capacity
  minimum_tls_version           = "1.2"
  public_network_access_enabled = false
  # SAS stays enabled only for diagnostic settings (they require an
  # authorization rule); the collector reads with Entra (workload identity).
  local_authentication_enabled = true
  tags                         = local.tags

  network_rulesets {
    default_action                 = "Deny"
    public_network_access_enabled  = false
    trusted_service_access_enabled = true # Azure Monitor diagnostic settings
  }
}

resource "azurerm_eventhub" "diag" {
  name              = "argus-diagnostics"
  namespace_id      = azurerm_eventhub_namespace.diag.id
  partition_count   = 4
  message_retention = 1
}

resource "azurerm_eventhub_consumer_group" "argus" {
  name                = "argus"
  namespace_name      = azurerm_eventhub_namespace.diag.name
  eventhub_name       = azurerm_eventhub.diag.name
  resource_group_name = var.resource_group_name
}

# Dedicated rule for diagnostic settings (Azure requires Manage+Send+Listen);
# not the namespace root key. The collector never uses SAS.
resource "azurerm_eventhub_namespace_authorization_rule" "diag_send" {
  name                = "argus-diagnostics-send"
  namespace_name      = azurerm_eventhub_namespace.diag.name
  resource_group_name = var.resource_group_name
  listen              = true
  send                = true
  manage              = true # required by diagnostic settings
}

data "azurerm_monitor_diagnostic_categories" "src" {
  for_each    = var.diagnostic_resource_ids
  resource_id = each.value
}

resource "azurerm_monitor_diagnostic_setting" "argus" {
  for_each                       = var.diagnostic_resource_ids
  name                           = "argus"
  target_resource_id             = each.value
  eventhub_name                  = azurerm_eventhub.diag.name
  eventhub_authorization_rule_id = azurerm_eventhub_namespace_authorization_rule.diag_send.id

  # every log category the resource offers; metrics come via Azure Monitor API
  dynamic "enabled_log" {
    for_each = data.azurerm_monitor_diagnostic_categories.src[each.key].log_category_types
    content {
      category = enabled_log.value
    }
  }
}

# --- Collector identity: Event Hub receive + Azure Monitor read -------------

resource "azurerm_user_assigned_identity" "collector" {
  name                = "id-argus-${var.env}-collector"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.tags
}

resource "azurerm_federated_identity_credential" "collector" {
  name                      = "argus-cluster-collector"
  user_assigned_identity_id = azurerm_user_assigned_identity.collector.id
  issuer                    = local.fic_issuer
  subject                   = "system:serviceaccount:${var.namespace}:argus-cluster-collector"
  audience                  = local.fic_audience
  depends_on                = [terraform_data.aks_prereqs]
}

resource "azurerm_role_assignment" "collector_eventhub" {
  scope                = azurerm_eventhub.diag.id
  role_definition_name = "Azure Event Hubs Data Receiver"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "collector_monitoring" {
  for_each             = toset(length(var.monitor_scopes) > 0 ? var.monitor_scopes : ["/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/${var.resource_group_name}"])
  scope                = each.value
  role_definition_name = "Monitoring Reader"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
  principal_type       = "ServicePrincipal"
}

# --- External OTLP (Container Apps / App Service / Functions) --------------

resource "random_password" "otlp_ingest" {
  length      = 48
  special     = false
  min_upper   = 1
  min_lower   = 1
  min_numeric = 1
}

resource "azurerm_private_dns_a_record" "otlp" {
  count               = var.otlp_dns == null ? 0 : 1
  name                = var.otlp_dns.record
  zone_name           = var.otlp_dns.zone_name
  resource_group_name = var.otlp_dns.zone_resource_group
  ttl                 = 300
  records             = [var.otlp_dns.ip]
  tags                = local.tags
}
