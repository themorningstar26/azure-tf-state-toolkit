output "storage_account_name" {
  value       = azurerm_storage_account.state.name
  description = "Name of the central state storage account"
}

output "storage_account_id" {
  value       = azurerm_storage_account.state.id
  description = "Resource ID of the central state storage account"
}

output "resource_group_name" {
  value       = azurerm_resource_group.state.name
}

output "container_names" {
  value       = { for k, v in azurerm_storage_container.subscription_containers : k => v.name }
  description = "Map of subscription alias → container name"
}

output "backend_config_template" {
  description = "Copy-paste backend config for each project"
  value = <<-EOT
    # Add to your project's backend.tf:
    terraform {
      backend "azurerm" {
        subscription_id      = "<STATE_SUBSCRIPTION_ID>"
        resource_group_name  = "${azurerm_resource_group.state.name}"
        storage_account_name = "${azurerm_storage_account.state.name}"
        container_name       = "sub-<YOUR_SUBSCRIPTION_ALIAS>"
        key                  = "<project-name>/<environment>/terraform.tfstate"
        use_azuread_auth     = true
      }
    }
  EOT
}
