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
  description = "Existing private DNS zone IDs: vault (privatelink.vaultcore.azure.net), blob (privatelink.blob.core.windows.net), postgres (privatelink.postgres.database.azure.com), servicebus (privatelink.servicebus.windows.net)."
  type = object({
    vault      = string
    blob       = string
    postgres   = string
    servicebus = string # privatelink.servicebus.windows.net (Event Hub)
  })
}

variable "cold_storage_enabled" {
  description = "Create the Blob cold tier storage account. Plan: prod only."
  type        = bool
  default     = false
}

variable "backup" {
  description = "ClickHouse backups to a separate version-level immutable storage account (all envs)."
  type = object({
    enabled           = optional(bool, true)
    retention_days    = optional(number, 14) # restore window; blobs deleted at +7d
    immutability_days = optional(number)     # default = retention_days
    replication       = optional(string, "ZRS")
  })
  default = {}
  validation {
    condition     = var.backup.retention_days >= 7
    error_message = "backup.retention_days must be >= 7 (weekly full)."
  }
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

variable "diagnostic_resource_ids" {
  description = "PaaS resources whose diagnostic logs go to Argus (name => resource ID): PostgreSQL, Redis, App Gateway WAF, Key Vault, Communication Services, App Service / Functions, Container Apps environments."
  type        = map(string)
  default     = {}
}

variable "monitor_scopes" {
  description = "Scopes (RG / subscription IDs) the collector may read Azure Monitor platform metrics from. Default: this env's resource group."
  type        = list(string)
  default     = []
}

variable "eventhub_capacity" {
  description = "Event Hub namespace throughput units."
  type        = number
  default     = 1
}

variable "otlp_dns" {
  description = "Optional private DNS A record for the OTLP internal LB (apps outside AKS send here)."
  type = object({
    zone_name           = string
    zone_resource_group = string
    record              = optional(string, "otlp-argus")
    ip                  = string # also ARGUS_OTLP_LB_IP for the chart
  })
  default = null
}

variable "tls_max_clickhouse_replicas" {
  description = "ClickHouse replica short names put in the internal cert SANs (chi-argus-clickhouse-argus-cluster-0-<i>)."
  type        = number
  default     = 5
}

variable "otlp_allowed_cidrs" {
  description = "Source CIDRs allowed to send OTLP to the internal LB (Container Apps / App Service / Functions subnets). Empty = chart default (RFC1918)."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for c in var.otlp_allowed_cidrs : can(cidrhost(c, 0))])
    error_message = "otlp_allowed_cidrs must be CIDRs."
  }
}

variable "ingress_namespaces" {
  description = "Namespace(s) of the ingress controller in front of oauth2-proxy/Keycloak (NetworkPolicy). Empty = any namespace."
  type        = list(string)
  default     = ["traefik"]
}
