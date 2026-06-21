# =============================================================================
# modules/backend/main.tf
# Creates the centralized Terraform State Storage Account + containers
# Supports: Multiple subscriptions → single storage account pattern
# =============================================================================

terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
  }
}

# Deploy to the DEDICATED state subscription
provider "azurerm" {
  features {}
  subscription_id = var.state_subscription_id
}

# ─── Resource Group ───────────────────────────────────────────────────────────
resource "azurerm_resource_group" "state" {
  name     = "rg-terraform-state"
  location = var.location
  tags     = local.tags
}

# ─── Storage Account (central state store) ───────────────────────────────────
resource "azurerm_storage_account" "state" {
  name                            = "sttfstate${var.environment}${var.suffix}"
  resource_group_name             = azurerm_resource_group.state.name
  location                        = azurerm_resource_group.state.location
  account_tier                    = "Standard"
  account_replication_type        = "GRS"        # Geo-redundant — critical for state!
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false        # Force AAD auth only — no SAS keys!
  #enable_https_traffic_only       = true
  tags                            = local.tags

  # ─── Blob versioning for state recovery ──────────────────────────────────
  blob_properties {
    versioning_enabled = true                    # Critical — enables state rollback!

    delete_retention_policy {
      days = 30
    }

    container_delete_retention_policy {
      days = 30
    }
  }

  # ─── Network rules — restrict to specific IPs / VNets ────────────────────
  network_rules {
    default_action             = "Deny"
    ip_rules                   = var.allowed_ip_ranges
    virtual_network_subnet_ids = var.allowed_subnet_ids
    bypass                     = ["AzureServices"]
  }
}

# ─── Per-subscription containers ─────────────────────────────────────────────
resource "azurerm_storage_container" "subscription_containers" {
  for_each              = toset(var.subscription_aliases)
  name                  = "sub-${each.value}"
  storage_account_name  = azurerm_storage_account.state.name
  container_access_type = "private"               # Never public!
}

# ─── Diagnostic settings (audit who touched state) ───────────────────────────
resource "azurerm_monitor_diagnostic_setting" "state_sa" {
  name                       = "diag-terraform-state"
  target_resource_id         = azurerm_storage_account.state.id
  log_analytics_workspace_id = var.log_analytics_workspace_id

  metric {
    category = "Transaction"
    enabled  = true
  }
}

# ─── Role assignments for each subscription's Service Principal ───────────────
# Each subscription's SP/MSI gets Storage Blob Data Contributor on ITS container
resource "azurerm_role_assignment" "sp_state_access" {
  for_each             = var.subscription_service_principals
  scope                = "${azurerm_storage_account.state.id}/blobServices/default/containers/sub-${each.key}"
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = each.value
}

locals {
  tags = {
    purpose     = "terraform-state"
    managed_by  = "terraform"
    team        = "platform-devops"
    criticality = "high"
  }
}
