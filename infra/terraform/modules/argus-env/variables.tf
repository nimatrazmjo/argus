variable "env" {
  description = "dev | staging | prod"
  type        = string
  validation {
    condition     = contains(["dev", "staging", "prod"], var.env)
    error_message = "env must be dev, staging or prod."
  }
}

variable "location" {
  type    = string
  default = "eastus2"
}

variable "resource_group_name" {
  description = "Existing resource group for this environment's Argus resources."
  type        = string
}

variable "aks_name" {
  description = "Existing AKS cluster that runs Argus."
  type        = string
}

variable "aks_resource_group_name" {
  description = "Resource group of the AKS cluster (defaults to resource_group_name)."
  type        = string
  default     = null
}

variable "namespace" {
  description = "Kubernetes namespace Argus is installed into (federated credential subjects)."
  type        = string
  default     = "argus-system"
}

variable "private_endpoint_subnet_id" {
  description = "Existing subnet for private endpoints (Key Vault, Blob, PostgreSQL)."
  type        = string
}

variable "private_dns_zone_ids" {
  description = "Existing private DNS zone IDs: vault (privatelink.vaultcore.azure.net), blob (privatelink.blob.core.windows.net), postgres (privatelink.postgres.database.azure.com)."
  type = object({
    vault    = string
    blob     = string
    postgres = string
  })
}

variable "cold_storage_enabled" {
  description = "Create the Blob cold tier (storage account + ClickHouse identity). Plan: prod only."
  type        = bool
  default     = false
}

variable "postgres" {
  description = "Keycloak database (Azure Database for PostgreSQL flexible server)."
  type = object({
    sku_name              = optional(string, "B_Standard_B1ms")
    storage_mb            = optional(number, 32768)
    version               = optional(string, "16")
    zone_redundant_ha     = optional(bool, false)
    backup_retention_days = optional(number, 14)
  })
  default = {}
}

variable "data_nodepool" {
  description = "Optional tainted AKS node pool for ClickHouse + Keeper (chart: ARGUS_DATA_NODEPOOL / ARGUS_DATA_TAINT)."
  type = object({
    enabled    = optional(bool, false)
    name       = optional(string, "argusdata")
    vm_size    = optional(string, "Standard_E8ds_v5")
    node_count = optional(number, 3)
    zones      = optional(list(string), ["1", "2", "3"])
  })
  default = {}
}

variable "teams_webhook_url" {
  description = "Teams Workflows webhook URL for alerts. Stored in Key Vault (teams-webhook-url)."
  type        = string
  sensitive   = true
}

variable "smtp_password" {
  description = "SMTP relay password for alert email. Stored in Key Vault (smtp-password)."
  type        = string
  sensitive   = true
}

variable "tags" {
  type    = map(string)
  default = {}
}
