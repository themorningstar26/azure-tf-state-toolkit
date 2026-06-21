#!/usr/bin/env bash
# =============================================================================
# 04_validate_state.sh — Validate State & Run terraform refresh
# Handles: Multi-subscription setup (resource sub ≠ state sub)
# Usage: ./04_validate_state.sh <tf_working_dir> <resource_subscription_id> <state_subscription_id>
# =============================================================================

set -euo pipefail
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; NC='\033[0m'; BOLD='\033[1m'

TF_DIR="${1:?'Missing terraform working directory'}"
RESOURCE_SUB_ID="${2:?'Missing resource subscription ID (where resources live)'}"
STATE_SUB_ID="${3:?'Missing state subscription ID (where state storage lives)'}"

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  STATE VALIDATION + TERRAFORM REFRESH${NC}"
echo -e "${BOLD}  $(date '+%Y-%m-%d %H:%M:%S')${NC}"
echo -e "${BOLD}========================================================${NC}"
echo -e "  TF Working Dir    : ${YELLOW}$TF_DIR${NC}"
echo -e "  Resource Sub      : ${YELLOW}$RESOURCE_SUB_ID${NC} (where AKS/VMs/SQL live)"
echo -e "  State Sub         : ${YELLOW}$STATE_SUB_ID${NC} (where Storage Account lives)"

cd "$TF_DIR" || { echo -e "${RED}❌ Cannot enter directory: $TF_DIR${NC}"; exit 1; }

# ─── KEY CONCEPT: Multi-Subscription Auth ─────────────────────────────────────
# In Azure, terraform needs TWO different subscription contexts:
#   1. The STATE subscription — to read/write the .tfstate blob
#   2. The RESOURCE subscription — to manage actual Azure resources
#
# The azurerm backend block uses 'subscription_id' for state storage.
# The azurerm provider block uses 'subscription_id' for resource management.
# These CAN be different subscriptions — that's the multi-sub pattern!
# ─────────────────────────────────────────────────────────────────────────────

echo -e "\n${BOLD}[Step 1] Setting Azure auth context...${NC}"

# Export vars so terraform azurerm provider uses the RESOURCE subscription
export ARM_SUBSCRIPTION_ID="$RESOURCE_SUB_ID"

# The backend will use subscription_id from the backend config (state sub)
# which is passed via -backend-config or already in backend.tf
echo -e "  ARM_SUBSCRIPTION_ID (resources) = ${GREEN}$RESOURCE_SUB_ID${NC}"

# Verify SP/MSI has access to BOTH subscriptions
echo -e "\n${BOLD}[Step 2] Verifying cross-subscription access...${NC}"

# Check access to resource subscription
RESOURCE_SUB_NAME=$(az account show --subscription "$RESOURCE_SUB_ID" --query "name" -o tsv 2>/dev/null || echo "ACCESS_DENIED")
if [[ "$RESOURCE_SUB_NAME" == "ACCESS_DENIED" ]]; then
  echo -e "  ${RED}❌ Cannot access resource subscription: $RESOURCE_SUB_ID${NC}"
  echo -e "  ${YELLOW}   Fix: az role assignment create --assignee \$SP_ID --role Contributor --scope /subscriptions/$RESOURCE_SUB_ID${NC}"
  exit 1
fi
echo -e "  Resource sub : ${GREEN}$RESOURCE_SUB_NAME${NC} ✅"

# Check access to state subscription
STATE_SUB_NAME=$(az account show --subscription "$STATE_SUB_ID" --query "name" -o tsv 2>/dev/null || echo "ACCESS_DENIED")
if [[ "$STATE_SUB_NAME" == "ACCESS_DENIED" ]]; then
  echo -e "  ${RED}❌ Cannot access state subscription: $STATE_SUB_ID${NC}"
  echo -e "  ${YELLOW}   Fix: az role assignment create --assignee \$SP_ID --role 'Storage Blob Data Contributor' --scope /subscriptions/$STATE_SUB_ID/...${NC}"
  exit 1
fi
echo -e "  State sub    : ${GREEN}$STATE_SUB_NAME${NC} ✅"

# ─── Terraform Init (re-initialize backend if needed) ─────────────────────────
echo -e "\n${BOLD}[Step 3] Running terraform init (reconfigure backend)...${NC}"
echo -e "  ${YELLOW}Using -reconfigure flag to re-auth backend in cross-sub scenario${NC}"

terraform init \
  -reconfigure \
  -upgrade=false \
  2>&1 | sed 's/^/  /'

echo -e "  ${GREEN}✅ Terraform init complete${NC}"

# ─── Terraform Validate ───────────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 4] Running terraform validate...${NC}"
terraform validate 2>&1 | sed 's/^/  /'

# ─── Terraform Refresh ────────────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 5] Running terraform refresh (THE CRITICAL STEP)...${NC}"
echo -e "\n${YELLOW}  ⚠️  WHAT THIS DOES:${NC}"
echo -e "  terraform refresh queries REAL Azure APIs for every resource in state"
echo -e "  and updates the state file to match actual cloud reality."
echo -e "  It does NOT make infrastructure changes."
echo -e "  In cross-sub setup:"
echo -e "    - Terraform provider uses ARM_SUBSCRIPTION_ID = $RESOURCE_SUB_ID"
echo -e "    - Backend state stored in state sub = $STATE_SUB_ID"
echo -e "    - Both are accessed with SAME Service Principal / MSI\n"

# Run refresh with explicit target subscription
terraform refresh \
  -var="subscription_id=$RESOURCE_SUB_ID" \
  2>&1 | sed 's/^/  /' || {
    echo -e "\n  ${YELLOW}⚠️  terraform refresh failed — trying with -lock=false${NC}"
    terraform refresh \
      -lock=false \
      -var="subscription_id=$RESOURCE_SUB_ID" \
      2>&1 | sed 's/^/  /'
  }

echo -e "\n  ${GREEN}✅ terraform refresh complete${NC}"

# ─── Terraform Plan (dry-run to validate state is clean) ─────────────────────
echo -e "\n${BOLD}[Step 6] Running terraform plan (validation dry-run)...${NC}"
echo -e "  ${YELLOW}If plan shows unexpected destroys → state may still be corrupt${NC}"

terraform plan \
  -out=/tmp/tf_recovery_plan.tfplan \
  -detailed-exitcode \
  -var="subscription_id=$RESOURCE_SUB_ID" \
  2>&1 | sed 's/^/  /' ; PLAN_EXIT=${PIPESTATUS[0]}

case $PLAN_EXIT in
  0) echo -e "\n  ${GREEN}✅ Plan exit 0 — No changes. State matches infrastructure.${NC}" ;;
  1) echo -e "\n  ${RED}❌ Plan exit 1 — Error! State or config has issues.${NC}" ;;
  2) echo -e "\n  ${YELLOW}ℹ️  Plan exit 2 — Changes detected (normal after drift or refresh).${NC}"
     echo -e "  ${YELLOW}   Review the plan carefully before applying!${NC}" ;;
esac

# ─── Show state summary ───────────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 7] Current state summary...${NC}"
terraform state list 2>/dev/null | head -30 | sed 's/^/  /' || true
TOTAL=$(terraform state list 2>/dev/null | wc -l || echo "0")
echo -e "\n  Total resources in state: ${GREEN}$TOTAL${NC}"

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  VALIDATION COMPLETE${NC}"
echo -e "${BOLD}========================================================${NC}"
echo -e "  Plan file saved : ${GREEN}/tmp/tf_recovery_plan.tfplan${NC}"
echo -e "\n  Next steps:"
echo -e "  • If plan is clean → re-trigger Azure DevOps pipeline"
echo -e "  • If plan shows unexpected destroys → run 05_restore_state.sh"
echo -e "  • If plan shows drift → review and apply carefully"
echo -e "${BOLD}========================================================${NC}\n"
