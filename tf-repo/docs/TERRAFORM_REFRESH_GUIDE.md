# terraform refresh in Multi-Subscription Azure — Complete Guide

## What `terraform refresh` Actually Does

`terraform refresh` calls the Azure Resource Manager API for **every resource in your state file** and updates the state to match what actually exists in Azure. It does NOT change infrastructure.

```
terraform refresh
    │
    ├─► For each resource in state:
    │     GET https://management.azure.com/subscriptions/<RESOURCE_SUB>/...
    │     Compare Azure response with state
    │     Update state if different
    │
    └─► Write updated state → Azure Blob Storage (STATE_SUB)
```

## The Multi-Sub Auth Problem

In cross-subscription setup, Terraform uses ONE Service Principal but hits TWO subscription endpoints:

| Context | Subscription | API Called | Auth Required |
|---------|-------------|------------|---------------|
| Provider (resources) | Project Sub A | `management.azure.com/subscriptions/A/...` | Contributor on Sub A |
| Backend (state) | Platform Sub B | `blob.core.windows.net` | Storage Blob Data Contributor on SA |

**The wrong way (causes 404s on refresh):**
```bash
# Pipeline sets ARM_SUBSCRIPTION_ID to the STATE sub
export ARM_SUBSCRIPTION_ID="platform-sub-id"   # ← WRONG for refresh
terraform refresh
# Terraform looks for AKS in platform-sub → 404 → plans to destroy it
```

**The right way:**
```bash
# ARM_SUBSCRIPTION_ID must be the RESOURCE sub (for the provider)
export ARM_SUBSCRIPTION_ID="project-sub-id"     # ← Correct

# State sub is passed separately via backend-config
terraform init -reconfigure \
  -backend-config="subscription_id=platform-sub-id"

terraform refresh -var="resource_subscription_id=project-sub-id"
```

## Safe Post-Incident Refresh Pattern

Never run bare `terraform refresh` after an incident. Use targeted refresh:

```bash
# 1. Identify the drifted resources
terraform plan -refresh-only -detailed-exitcode 2>&1 | grep "# " | head -20

# 2. Refresh only those resources
terraform apply -refresh-only \
  -target=azurerm_kubernetes_cluster.main \
  -target=azurerm_kubernetes_node_pool.system

# 3. Verify state is now accurate
terraform plan  # Should show minimal/no changes

# 4. Only then re-run full pipeline
```

## Azure DevOps Pipeline — Correct Multi-Sub Init

```yaml
- task: AzureCLI@2
  displayName: 'Terraform Init — Multi-Sub'
  env:
    ARM_CLIENT_ID:      $(ARM_CLIENT_ID)
    ARM_CLIENT_SECRET:  $(ARM_CLIENT_SECRET)
    ARM_TENANT_ID:      $(ARM_TENANT_ID)
    ARM_SUBSCRIPTION_ID: $(RESOURCE_SUB_ID)   # ← Project sub, NOT state sub
  inputs:
    scriptType: bash
    inlineScript: |
      terraform init -reconfigure \
        -backend-config="subscription_id=$(STATE_SUB_ID)" \
        -backend-config="storage_account_name=$(TF_SA_NAME)" \
        -backend-config="container_name=$(TF_CONTAINER)" \
        -backend-config="key=$(TF_STATE_KEY)"

- task: AzureCLI@2
  displayName: 'Terraform Refresh (targeted)'
  env:
    ARM_CLIENT_ID:      $(ARM_CLIENT_ID)
    ARM_CLIENT_SECRET:  $(ARM_CLIENT_SECRET)
    ARM_TENANT_ID:      $(ARM_TENANT_ID)
    ARM_SUBSCRIPTION_ID: $(RESOURCE_SUB_ID)   # ← Same: project sub
  inputs:
    scriptType: bash
    inlineScript: |
      terraform plan -refresh-only -out=refresh.tfplan
      # Review output before applying
      terraform apply refresh.tfplan
```
