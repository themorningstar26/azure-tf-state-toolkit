# Copy this to terraform.tfvars (never commit terraform.tfvars)

state_subscription_id = "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
environment           = "prod"
suffix                = "001"
location              = "eastus"

subscription_aliases = [
  "prod-001",
  "prod-002",
  "nonprod-001",
  "shared-services"
]

# Map of alias → Service Principal object ID
subscription_service_principals = {
  "prod-001"       = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
  "prod-002"       = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
  "nonprod-001"    = "cccccccc-cccc-cccc-cccc-cccccccccccc"
  "shared-services"= "dddddddd-dddd-dddd-dddd-dddddddddddd"
}

# CIDRs of your Azure DevOps self-hosted build agents
allowed_ip_ranges = [
  "10.0.1.0/24"
]

log_analytics_workspace_id = "/subscriptions/xxx/resourceGroups/rg-monitoring/providers/Microsoft.OperationalInsights/workspaces/law-platform"
