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
  type = object({ vault = string, blob = string, postgres = string })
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
