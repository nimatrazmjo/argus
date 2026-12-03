# Argus — prod. Applied by hand:
#   terraform init -backend-config=backend.hcl
#   terraform apply            # inputs: terraform.tfvars (+ TF_VAR_teams_webhook_url / TF_VAR_smtp_password)
#   terraform output -json deploy_env   # -> ARGUS_* for ./deploy.sh --env prod

terraform {
  required_version = ">= 1.9"
  # Existing storage account; settings in backend.hcl (not committed).
  backend "azurerm" {}
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = "~> 4.60" }
    azapi   = { source = "Azure/azapi", version = "~> 2.5" }
    random  = { source = "hashicorp/random", version = "~> 3.7" }
    tls     = { source = "hashicorp/tls", version = "~> 4.1" }
  }
}

provider "azurerm" {
  subscription_id     = var.subscription_id
  storage_use_azuread = true
  features {
    key_vault {
      purge_soft_delete_on_destroy = false
    }
  }
}

provider "azapi" {
  subscription_id = var.subscription_id
}

module "argus" {
  source                     = "../../modules/argus-env"
  env                        = "prod"
  location                   = var.location
  resource_group_name        = var.resource_group_name
  aks_name                   = var.aks_name
  aks_resource_group_name    = var.aks_resource_group_name
  private_endpoint_subnet_id = var.private_endpoint_subnet_id
  private_dns_zone_ids       = var.private_dns_zone_ids
  cold_storage_enabled       = true
  postgres                   = { sku_name = "GP_Standard_D2ds_v5", zone_redundant_ha = true, backup_retention_days = 35 }
  backup                     = { retention_days = 35, replication = "GZRS" }
  data_nodepool              = { enabled = var.data_nodepool_enabled }
  diagnostic_resource_ids    = var.diagnostic_resource_ids
  monitor_scopes             = var.monitor_scopes
  otlp_dns                   = var.otlp_dns
  otlp_allowed_cidrs         = var.otlp_allowed_cidrs
  ingress_namespaces         = var.ingress_namespaces
  teams_webhook_url          = var.teams_webhook_url
  smtp_password              = var.smtp_password
}

output "deploy_env" {
  value = module.argus.deploy_env
}
