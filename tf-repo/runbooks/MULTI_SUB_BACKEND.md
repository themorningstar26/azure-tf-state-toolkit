# Multi-Subscription Terraform Backend — Production Guide

## The Core Problem

In MNC environments, you have:

```
Subscription A  →  Where resources LIVE (AKS, SQL, VMs, networking)
Subscription B  →  Where STATE is STORED (Central Storage Account)
```

The Service Principal / Managed Identity needs:
- **Subscription A**: `Contributor` (or custom RBAC) — to CREATE/UPDATE/DELETE resources
- **Subscription B**: `Storage Blob Data Contributor` — to READ/WRITE state blobs

These are **two different authentication scopes** that Terraform handles simultaneously.

---

## How `terraform refresh` Works in Multi-Sub Setup

When you run `terraform refresh`:

```
terraform refresh
      │
      ├─► Backend auth (ARM_TENANT_ID + ARM_CLIENT_ID + ARM_CLIENT_SECRET)
      │   └─► Reads state from: Storage Account in Subscription B
      │       Calls: Azure Storage Blob API
      │       Uses:  subscription_id from backend block
      │
      └─► Provider auth (ARM_SUBSCRIPTION_ID)
          └─► Calls Azure Resource Manager APIs for Subscription A
              GET /subscriptions/A/resourceGroups/rg-prod/providers/Microsoft.ContainerService/managedClusters/aks-prod
              GET /subscriptions/A/resourceGroups/rg-prod/providers/Microsoft.Sql/servers/sql-prod
              ...updates state with real values...
              Writes updated state back → Storage Account in Subscription B
```

**The key insight:** The `subscription_id` in `backend "azurerm" {}` and the `subscription_id` in `provider "azurerm" {}` are DIFFERENT and both valid simultaneously.

---

## Correct Configuration

### `backend.tf`
```hcl
terraform {
  backend "azurerm" {
    # Points to the STATE subscription (Subscription B)
    subscription_id      = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
    resource_group_name  = "rg-terraform-state"
    storage_account_name = "sttfstateprod001"
    container_name       = "sub-prod-001"
    key                  = "aks-cluster/prod/terraform.tfstate"
    use_azuread_auth     = true  # No SAS keys
  }
}
```

### `providers.tf`
```hcl
provider "azurerm" {
  features {}
  # Points to the RESOURCE subscription (Subscription A)
  subscription_id = var.resource_subscription_id
}
```

### CI/CD Environment Variables
```bash
# For the PROVIDER (resource management)
ARM_SUBSCRIPTION_ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"  # Resource sub

# For BOTH backend + provider (shared SP credentials)
ARM_CLIENT_ID     = "<sp-app-id>"
ARM_CLIENT_SECRET = "<sp-secret>"  # From Key Vault
ARM_TENANT_ID     = "<tenant-id>"

# State sub passed via -backend-config in init
TF_STATE_SUB_ID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
```

---

## Common Errors & Fixes

### Error: `AuthorizationFailed` during terraform init
```
Error: Failed to get existing workspaces: 
  storage: service returned error: StatusCode=403, ErrorCode=AuthorizationFailure
```
**Cause:** SP doesn't have `Storage Blob Data Contributor` on the state Storage Account.
```bash
az role assignment create \
  --assignee <sp-object-id> \
  --role "Storage Blob Data Contributor" \
  --scope "/subscriptions/<STATE_SUB>/resourceGroups/rg-terraform-state/providers/Microsoft.Storage/storageAccounts/sttfstateprod001"
```

### Error: `InvalidSubscriptionId` during terraform refresh
```
Error: retrieving AKS Cluster: 
  GET https://management.azure.com/subscriptions/BBBBB.../resourceGroups/...
  StatusCode=404
```
**Cause:** Terraform is trying to find AKS in the STATE subscription (B) instead of the RESOURCE subscription (A).
**Fix:** Ensure `ARM_SUBSCRIPTION_ID` env var = resource subscription, NOT state subscription.

### Error: `Backend configuration changed`
```
Error: Backend configuration changed
The configuration of the backend has changed since last init.
  old: subscription_id = "aaaaaaaa-..."
  new: subscription_id = "bbbbbbbb-..."
```
**Fix:**
```bash
terraform init -reconfigure
```
The `-reconfigure` flag tells Terraform to accept the new backend without trying to migrate state.

### Error: `Serial too low`
```
Error: Failed to save state: failed to upload state: 
  BlobContentMD5Mismatch / SerialTooLow
```
**Cause:** Two processes tried to update state simultaneously, or you're pushing an old state file.
**Fix:**
```bash
# Pull current state, increment serial, re-push
terraform state pull > /tmp/current.tfstate
python3 -c "
import json
s = json.load(open('/tmp/current.tfstate'))
s['serial'] += 1
json.dump(s, open('/tmp/current.tfstate','w'), indent=2)
"
terraform state push /tmp/current.tfstate
```

---

## Azure DevOps Pipeline Template

```yaml
# azure-pipelines.yml
# Multi-subscription Terraform pipeline
parameters:
  - name: environment
    type: string
    values: [dev, staging, prod]

variables:
  - group: terraform-shared-credentials      # ARM_CLIENT_ID, ARM_CLIENT_SECRET, ARM_TENANT_ID
  - group: terraform-${{ parameters.environment }}-config  # RESOURCE_SUB_ID, STATE_SUB_ID, etc.

stages:
  - stage: terraform_plan
    jobs:
      - job: plan
        pool:
          vmImage: ubuntu-latest
        steps:
          - task: TerraformInstaller@1
            inputs:
              terraformVersion: 'latest'

          - task: AzureCLI@2
            displayName: 'Terraform Init (Multi-Sub)'
            inputs:
              azureSubscription: 'sp-terraform-state-sub'  # Service connection for STATE sub
              scriptType: bash
              scriptLocation: inlineScript
              inlineScript: |
                export ARM_CLIENT_ID=$(ARM_CLIENT_ID)
                export ARM_CLIENT_SECRET=$(ARM_CLIENT_SECRET)
                export ARM_TENANT_ID=$(ARM_TENANT_ID)
                export ARM_SUBSCRIPTION_ID=$(RESOURCE_SUB_ID)  # Resource sub for provider

                terraform init \
                  -reconfigure \
                  -backend-config="subscription_id=$(STATE_SUB_ID)" \
                  -backend-config="storage_account_name=$(TF_STATE_SA_NAME)" \
                  -backend-config="container_name=sub-$(SUBSCRIPTION_ALIAS)" \
                  -backend-config="key=$(TF_STATE_KEY)"

          - task: AzureCLI@2
            displayName: 'Terraform Plan'
            inputs:
              azureSubscription: 'sp-terraform-resource-sub'  # Service connection for RESOURCE sub
              scriptType: bash
              scriptLocation: inlineScript
              inlineScript: |
                export ARM_CLIENT_ID=$(ARM_CLIENT_ID)
                export ARM_CLIENT_SECRET=$(ARM_CLIENT_SECRET)
                export ARM_TENANT_ID=$(ARM_TENANT_ID)
                export ARM_SUBSCRIPTION_ID=$(RESOURCE_SUB_ID)

                terraform plan \
                  -out=tfplan \
                  -var="resource_subscription_id=$(RESOURCE_SUB_ID)"

          - publish: tfplan
            artifact: tfplan
```
