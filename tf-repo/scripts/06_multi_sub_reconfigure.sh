#!/usr/bin/env bash
# =============================================================================
# 06_multi_sub_reconfigure.sh — Reconfigure Backend Across Subscriptions
#
# THE REAL PRODUCTION PROBLEM:
#   - Subscription A = Where your AKS/VMs/SQL/networking resources LIVE
#   - Subscription B = Where your centralized Terraform state Storage Account LIVES
#   - Service Principal authenticates to BOTH using different role assignments
#   - terraform refresh needs to talk to BOTH subscriptions simultaneously
#
# Use when:
#   - Moving project between subscriptions
#   - State storage migrated to new storage account
#   - SP credentials rotated
#   - Backend config lost / corrupted
#   - "Error: Failed to get existing workspaces" in CI/CD
#
# Usage:
#   ./06_multi_sub_reconfigure.sh \
#     --resource-sub-id <sub-id>       # Where resources live
#     --state-sub-id <sub-id>          # Where state storage lives
#     --sa-name <storage_account>      # State storage account name
#     --container <container>          # State container name
#     --state-key <key>                # State blob key/path
#     --rg-name <resource_group>       # Resource group name
#     --tf-dir <path>                  # Terraform working directory
#     [--migrate]                      # Actually migrate (vs dry-run)
# =============================================================================

set -euo pipefail
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

# ─── Parse arguments ──────────────────────────────────────────────────────────
RESOURCE_SUB_ID=""
STATE_SUB_ID=""
SA_NAME=""
CONTAINER=""
STATE_KEY=""
RG_NAME=""
TF_DIR="."
DO_MIGRATE=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --resource-sub-id) RESOURCE_SUB_ID="$2"; shift 2 ;;
    --state-sub-id)    STATE_SUB_ID="$2";    shift 2 ;;
    --sa-name)         SA_NAME="$2";         shift 2 ;;
    --container)       CONTAINER="$2";       shift 2 ;;
    --state-key)       STATE_KEY="$2";       shift 2 ;;
    --rg-name)         RG_NAME="$2";         shift 2 ;;
    --tf-dir)          TF_DIR="$2";          shift 2 ;;
    --migrate)         DO_MIGRATE=true;       shift   ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

[[ -z "$RESOURCE_SUB_ID" ]] && { echo "${RED}Missing --resource-sub-id${NC}"; exit 1; }
[[ -z "$STATE_SUB_ID"    ]] && { echo "${RED}Missing --state-sub-id${NC}";    exit 1; }
[[ -z "$SA_NAME"         ]] && { echo "${RED}Missing --sa-name${NC}";         exit 1; }
[[ -z "$CONTAINER"       ]] && { echo "${RED}Missing --container${NC}";       exit 1; }
[[ -z "$STATE_KEY"       ]] && { echo "${RED}Missing --state-key${NC}";       exit 1; }

echo -e "\n${BOLD}================================================================${NC}"
echo -e "${BOLD}  MULTI-SUBSCRIPTION BACKEND RECONFIGURATION${NC}"
echo -e "${BOLD}  $(date '+%Y-%m-%d %H:%M:%S')${NC}"
echo -e "${BOLD}================================================================${NC}"

echo -e "\n${CYAN}Architecture being configured:${NC}"
echo -e "  ┌─ RESOURCE SUBSCRIPTION ─────────────────────────────┐"
echo -e "  │  ID  : ${YELLOW}$RESOURCE_SUB_ID${NC}"
echo -e "  │  RG  : ${YELLOW}${RG_NAME:-'(not specified)'}${NC}"
echo -e "  │  Contains: AKS, VMs, SQL, Networking, etc.           │"
echo -e "  └──────────────────────────────────────────────────────┘"
echo -e "         ↓ Terraform provider.azurerm uses this sub"
echo -e "  ┌─ STATE SUBSCRIPTION ────────────────────────────────┐"
echo -e "  │  ID  : ${YELLOW}$STATE_SUB_ID${NC}"
echo -e "  │  SA  : ${YELLOW}$SA_NAME${NC}"
echo -e "  │  Key : ${YELLOW}$CONTAINER/$STATE_KEY${NC}"
echo -e "  │  Contains: Centralized Terraform state blobs         │"
echo -e "  └─────────────────────────────────────────────────────┘"
echo -e "         ↓ Terraform backend.azurerm uses this sub\n"

cd "$TF_DIR"

# ─── STEP 1: Validate SP/MSI has access to BOTH subscriptions ────────────────
echo -e "${BOLD}[Step 1] Validating cross-subscription access...${NC}"

SP_OID=$(az ad signed-in-user show --query "id" -o tsv 2>/dev/null || \
         az account show --query "user.name" -o tsv)
echo -e "  Current identity: ${GREEN}$SP_OID${NC}"

# Check resource subscription access
RESOURCE_SUB_ACCESS=$(az role assignment list \
  --assignee "$SP_OID" \
  --subscription "$RESOURCE_SUB_ID" \
  --query "[?roleDefinitionName=='Contributor' || roleDefinitionName=='Owner'].roleDefinitionName" \
  -o tsv 2>/dev/null || echo "")

if [[ -n "$RESOURCE_SUB_ACCESS" ]]; then
  echo -e "  ✅ Resource sub : ${GREEN}$RESOURCE_SUB_ACCESS${NC}"
else
  echo -e "  ${YELLOW}⚠️  Resource sub : No Contributor/Owner role found${NC}"
  echo -e "  ${YELLOW}   May still work if using more granular roles${NC}"
fi

# Check state subscription storage access
STATE_SA_SCOPE="/subscriptions/$STATE_SUB_ID/resourceGroups/rg-terraform-state/providers/Microsoft.Storage/storageAccounts/$SA_NAME"
STATE_SA_ACCESS=$(az role assignment list \
  --assignee "$SP_OID" \
  --scope "$STATE_SA_SCOPE" \
  --query "[?roleDefinitionName=='Storage Blob Data Contributor'].roleDefinitionName" \
  -o tsv 2>/dev/null || echo "")

if [[ -n "$STATE_SA_ACCESS" ]]; then
  echo -e "  ✅ State storage : ${GREEN}$STATE_SA_ACCESS${NC}"
else
  echo -e "  ${YELLOW}⚠️  State storage : 'Storage Blob Data Contributor' not found at SA scope${NC}"
  echo -e "  ${YELLOW}   Checking at subscription level...${NC}"
  STATE_SUB_ACCESS=$(az role assignment list \
    --assignee "$SP_OID" \
    --subscription "$STATE_SUB_ID" \
    --query "[?roleDefinitionName=='Storage Blob Data Contributor' || roleDefinitionName=='Contributor'].roleDefinitionName" \
    -o tsv 2>/dev/null || echo "")

  if [[ -n "$STATE_SUB_ACCESS" ]]; then
    echo -e "  ✅ State sub     : ${GREEN}$STATE_SUB_ACCESS${NC} (at sub level)"
  else
    echo -e "  ${RED}❌ No storage access on state subscription!${NC}"
    echo -e "  ${RED}   FIX: az role assignment create \\${NC}"
    echo -e "  ${RED}     --assignee '$SP_OID' \\${NC}"
    echo -e "  ${RED}     --role 'Storage Blob Data Contributor' \\${NC}"
    echo -e "  ${RED}     --scope '$STATE_SA_SCOPE'${NC}"
    exit 1
  fi
fi

# ─── STEP 2: Generate backend.tf with correct multi-sub config ────────────────
echo -e "\n${BOLD}[Step 2] Generating backend.tf for multi-subscription setup...${NC}"

BACKEND_FILE="backend.tf"
if [[ -f "$BACKEND_FILE" ]]; then
  cp "$BACKEND_FILE" "${BACKEND_FILE}.bak.$(date '+%Y%m%d_%H%M%S')"
  echo -e "  Existing backend.tf backed up as ${BACKEND_FILE}.bak.*"
fi

cat > "$BACKEND_FILE" << HCLEOF
# =============================================================================
# backend.tf — Multi-Subscription Terraform Backend Configuration
#
# CRITICAL DESIGN:
#   This project manages resources in subscription: $RESOURCE_SUB_ID
#   But stores its state in a DIFFERENT subscription: $STATE_SUB_ID
#
#   The 'subscription_id' in the backend block MUST point to the STATE
#   subscription (where the Storage Account lives), NOT the resource sub.
#
#   The azurerm PROVIDER in providers.tf uses the resource subscription.
#   These are two separate authentication contexts for the same SP.
# =============================================================================

terraform {
  backend "azurerm" {
    # ─── State Storage Account Location ───────────────────────────────────────
    # This is the CENTRALIZED state subscription — NOT where resources live!
    subscription_id      = "$STATE_SUB_ID"
    resource_group_name  = "rg-terraform-state"
    storage_account_name = "$SA_NAME"
    container_name       = "$CONTAINER"
    key                  = "$STATE_KEY"

    # ─── Authentication ───────────────────────────────────────────────────────
    # Prefer Azure AD auth over SAS keys — no secret rotation needed
    # Requires: Storage Blob Data Contributor on the Storage Account
    use_azuread_auth     = true

    # For CI/CD pipelines using Service Principal:
    # These are set as environment variables (ARM_CLIENT_ID, ARM_CLIENT_SECRET,
    # ARM_TENANT_ID) in Azure DevOps variable groups — NOT hardcoded here.
    # client_id         = var.client_id       ← NOT here — use env vars
    # client_secret     = var.client_secret   ← NOT here — use env vars
    # tenant_id         = var.tenant_id       ← NOT here — use env vars
  }
}
HCLEOF

echo -e "  ${GREEN}✅ backend.tf generated${NC}"
cat "$BACKEND_FILE"

# ─── STEP 3: Generate providers.tf for resource subscription ─────────────────
echo -e "\n${BOLD}[Step 3] Generating providers.tf with resource subscription...${NC}"

PROVIDERS_FILE="providers.tf"
if [[ -f "$PROVIDERS_FILE" ]]; then
  cp "$PROVIDERS_FILE" "${PROVIDERS_FILE}.bak.$(date '+%Y%m%d_%H%M%S')"
fi

cat > "$PROVIDERS_FILE" << HCLEOF
# =============================================================================
# providers.tf — Resource Subscription Provider Configuration
#
# This provider block manages resources in the TARGET subscription.
# It's DIFFERENT from the backend subscription above.
# =============================================================================

terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
  }
}

provider "azurerm" {
  features {}

  # This is the RESOURCE subscription — where AKS/VMs/SQL/networking live
  # DIFFERENT from backend.tf subscription_id (which is the state sub)
  subscription_id = var.resource_subscription_id

  # SP credentials come from env vars in CI/CD:
  # ARM_CLIENT_ID, ARM_CLIENT_SECRET, ARM_TENANT_ID
  # For MSI (Managed Identity): use_msi = true
}
HCLEOF

echo -e "  ${GREEN}✅ providers.tf generated${NC}"

# ─── STEP 4: Run terraform init -reconfigure ──────────────────────────────────
echo -e "\n${BOLD}[Step 4] Running terraform init -reconfigure...${NC}"
echo -e "\n${YELLOW}  WHY -reconfigure?${NC}"
echo -e "  In multi-sub setups, the local .terraform/terraform.tfstate"
echo -e "  caches the OLD backend config. -reconfigure forces Terraform"
echo -e "  to re-authenticate and re-point at the new/correct backend."
echo -e "  It does NOT destroy remote state — only refreshes local cache.\n"

# Set resource subscription as active for the provider
export ARM_SUBSCRIPTION_ID="$RESOURCE_SUB_ID"

if [[ "$DO_MIGRATE" == "true" ]]; then
  echo -e "  ${YELLOW}Running with -migrate-state (will migrate existing local state)${NC}"
  terraform init \
    -reconfigure \
    -migrate-state \
    -backend-config="subscription_id=$STATE_SUB_ID" \
    -backend-config="storage_account_name=$SA_NAME" \
    -backend-config="container_name=$CONTAINER" \
    -backend-config="key=$STATE_KEY" \
    2>&1 | sed 's/^/  /'
else
  terraform init \
    -reconfigure \
    -backend-config="subscription_id=$STATE_SUB_ID" \
    -backend-config="storage_account_name=$SA_NAME" \
    -backend-config="container_name=$CONTAINER" \
    -backend-config="key=$STATE_KEY" \
    2>&1 | sed 's/^/  /'
fi

echo -e "\n  ${GREEN}✅ terraform init -reconfigure complete${NC}"

# ─── STEP 5: Validate state connectivity ─────────────────────────────────────
echo -e "\n${BOLD}[Step 5] Validating state connectivity...${NC}"
STATE_LIST=$(terraform state list 2>&1 | head -5)
if echo "$STATE_LIST" | grep -q "Error\|error"; then
  echo -e "  ${RED}❌ State list failed:${NC}"
  echo "$STATE_LIST" | sed 's/^/  /'
else
  TOTAL=$(terraform state list 2>/dev/null | wc -l || echo "0")
  echo -e "  ${GREEN}✅ State is accessible — $TOTAL resources found${NC}"
fi

# ─── STEP 6: Print environment variable template for CI/CD ───────────────────
echo -e "\n${BOLD}[Step 6] Azure DevOps Variable Group template...${NC}"
cat << CIEOF

${YELLOW}Add these to your Azure DevOps Variable Group:${NC}
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Variable Name              │ Value
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
ARM_CLIENT_ID              │ <service_principal_app_id>
ARM_CLIENT_SECRET          │ <service_principal_secret> [🔒]
ARM_TENANT_ID              │ <azure_tenant_id>
ARM_SUBSCRIPTION_ID        │ $RESOURCE_SUB_ID  (resource sub)
TF_STATE_SUB_ID            │ $STATE_SUB_ID  (state sub)
TF_STATE_SA_NAME           │ $SA_NAME
TF_STATE_CONTAINER         │ $CONTAINER
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

${YELLOW}In your Azure DevOps pipeline YAML:${NC}
  - task: TerraformTaskV4@4
    inputs:
      command: init
      commandOptions: >
        -reconfigure
        -backend-config="subscription_id=\$(TF_STATE_SUB_ID)"
        -backend-config="storage_account_name=\$(TF_STATE_SA_NAME)"
        -backend-config="container_name=\$(TF_STATE_CONTAINER)"
        -backend-config="key=$STATE_KEY"
    env:
      ARM_CLIENT_ID: \$(ARM_CLIENT_ID)
      ARM_CLIENT_SECRET: \$(ARM_CLIENT_SECRET)
      ARM_TENANT_ID: \$(ARM_TENANT_ID)
      ARM_SUBSCRIPTION_ID: \$(ARM_SUBSCRIPTION_ID)
CIEOF

echo -e "\n${BOLD}================================================================${NC}"
echo -e "${BOLD}  RECONFIGURATION COMPLETE${NC}"
echo -e "${BOLD}================================================================${NC}"
echo -e "  ${GREEN}✅ Backend reconfigured for multi-subscription setup${NC}"
echo -e "  Resource sub : $RESOURCE_SUB_ID"
echo -e "  State sub    : $STATE_SUB_ID → $SA_NAME/$CONTAINER/$STATE_KEY"
echo -e "\n  Next: Run 04_validate_state.sh to verify terraform refresh works"
echo -e "${BOLD}================================================================${NC}\n"
