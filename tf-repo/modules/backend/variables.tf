variable "state_subscription_id" {
  type        = string
  description = "Subscription ID where the central state storage account will live"
}

variable "environment" {
  type        = string
  description = "Short environment name (prod, nonprod, dev)"
  default     = "prod"
}

variable "suffix" {
  type        = string
  description = "Short unique suffix for storage account name (must be alphanumeric, lowercase)"
  default     = "001"
}

variable "location" {
  type        = string
  description = "Azure region for the storage account"
  default     = "eastus"
}

variable "subscription_aliases" {
  type        = list(string)
  description = "List of subscription aliases — one container per subscription"
  # Example: ["prod-001", "prod-002", "nonprod-001", "shared-services"]
}

variable "subscription_service_principals" {
  type        = map(string)
  description = "Map of subscription_alias → service_principal_object_id for role assignments"
  # Example: { "prod-001" = "xxxxxxxx-...", "prod-002" = "yyyyyyyy-..." }
}

variable "allowed_ip_ranges" {
  type        = list(string)
  description = "IP ranges allowed to access the state storage account (e.g. build agents)"
  default     = []
}

variable "allowed_subnet_ids" {
  type        = list(string)
  description = "Subnet IDs allowed to access state storage (e.g. self-hosted build agents VNet)"
  default     = []
}

variable "log_analytics_workspace_id" {
  type        = string
  description = "Log Analytics workspace ID for diagnostic logging"
  default     = ""
}
