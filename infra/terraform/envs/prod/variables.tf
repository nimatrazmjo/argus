variable "subscription_id" { type = string }
variable "location" {
  type    = string
  default = "eastus2"
}
variable "resource_group_name" { type = string }
variable "aks_name" { type = string }
variable "aks_resource_group_name" {
  type    = string
  default = null
}
variable "private_endpoint_subnet_id" { type = string }
variable "private_dns_zone_ids" {
  type = object({ vault = string, blob = string, postgres = string, servicebus = string })
}
variable "teams_webhook_url" {
  type      = string
  sensitive = true
}
variable "smtp_password" {
  type      = string
  sensitive = true
}
variable "data_nodepool_enabled" {
  description = "Dedicated tainted node pool for ClickHouse + Keeper."
  type        = bool
  default     = false
}
variable "diagnostic_resource_ids" {
  description = "PaaS resources (name => id) whose diagnostic logs go to Argus."
  type        = map(string)
  default     = {}
}
variable "monitor_scopes" {
  description = "RG/subscription IDs for Azure Monitor platform metrics (default: this RG)."
  type        = list(string)
  default     = []
}
variable "otlp_dns" {
  description = "Optional private DNS A record for the OTLP internal LB."
  type = object({
    zone_name           = string
    zone_resource_group = string
    record              = optional(string, "otlp-argus")
    ip                  = string
  })
  default = null
}
variable "otlp_allowed_cidrs" {
  description = "Subnets of non-AKS apps (Container Apps / App Service / Functions) allowed to send OTLP."
  type        = list(string)
  default     = []
}
variable "ingress_namespaces" {
  description = "Ingress controller namespace(s)."
  type        = list(string)
  default     = ["traefik"]
}
