#!/usr/bin/env bash
# =============================================================================
# 03_force_unlock.sh — Force-Unlock Terraform State (ALL Lock Types)
# Handles: Azure Blob Lease + Terraform JSON Lock + Stale .lock file
#
# ⚠️  ALWAYS run 02_backup_state.sh FIRST before this script!
# Usage: ./03_force_unlock.sh <storage_account> <container> <state_key> <state_subscription_id> [--dry-run]
# =============================================================================

set -euo pipefail
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; NC='\033[0m'; BOLD='\033[1m'

SA_NAME="${1:?'Missing storage_account_name'}"
CONTAINER="${2:?'Missing container_name'}"
STATE_KEY="${3:?'Missing state_blob_key'}"
STATE_SUB_ID="${4:?'Missing state_subscription_id'}"
DRY_RUN="${5:-}"

[[ "$DRY_RUN" == "--dry-run" ]] && echo -e "${YELLOW}🔍 DRY-RUN MODE — No changes will be made${NC}\n"

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  FORCE UNLOCK — $(date '+%Y-%m-%d %H:%M:%S')${NC}"
echo -e "${BOLD}========================================================${NC}"

# Validate backup was taken
if [[ ! -f /tmp/tf_incident_state.env ]]; then
  echo -e "${RED}❌ STOP: No backup record found at /tmp/tf_incident_state.env${NC}"
  echo -e "${YELLOW}   Please run 02_backup_state.sh first!${NC}"
  exit 1
fi
source /tmp/tf_incident_state.env
echo -e "  Backup dir : ${GREEN}$BACKUP_DIR${NC}"
echo -e "  Snapshot   : ${GREEN}$SNAPSHOT_TIME${NC}\n"

# ─── Switch subscription ──────────────────────────────────────────────────────
az account set --subscription "$STATE_SUB_ID"

# ─────────────────────────────────────────────────────────────────────────────
# LOCK TYPE 1: Azure Blob Lease (most common in CI/CD crashes)
# Happens when: pipeline killed mid-run, runner crashed, network timeout
# ─────────────────────────────────────────────────────────────────────────────
echo -e "${BOLD}[Lock Type 1] Azure Blob Lease...${NC}"

LEASE_STATUS=$(az storage blob show \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --auth-mode login \
  --query "properties.lease.status" -o tsv 2>/dev/null || echo "unlocked")

if [[ "$LEASE_STATUS" == "locked" ]]; then
  echo -e "  ${RED}🔒 Blob lease is LOCKED — breaking...${NC}"
  if [[ "$DRY_RUN" != "--dry-run" ]]; then
    az storage blob lease break \
      --account-name "$SA_NAME" \
      --container-name "$CONTAINER" \
      --blob-name "$STATE_KEY" \
      --auth-mode login \
      -o none
    echo -e "  ${GREEN}✅ Azure Blob lease broken successfully${NC}"
  else
    echo -e "  [DRY-RUN] Would break lease on $STATE_KEY"
  fi
else
  echo -e "  ${GREEN}✅ No Azure Blob lease — skipping${NC}"
fi

# ─────────────────────────────────────────────────────────────────────────────
# LOCK TYPE 2: Terraform JSON Lock embedded in state file
# Happens when: terraform plan/apply was interrupted, lock cleanup failed
# ─────────────────────────────────────────────────────────────────────────────
echo -e "\n${BOLD}[Lock Type 2] Terraform JSON embedded lock...${NC}"

TEMP_DIR=$(mktemp -d)
TMP_STATE="$TEMP_DIR/terraform.tfstate"

az storage blob download \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --file "$TMP_STATE" \
  --auth-mode login \
  --no-progress \
  -o none 2>/dev/null

HAS_LOCK=$(python3 -c "
import json
try:
    d = json.load(open('$TMP_STATE'))
    lock = d.get('lock', None)
    print('YES:' + (lock.get('ID','') if lock else ''))
except:
    print('NO')
" 2>/dev/null)

if [[ "$HAS_LOCK" == NO ]]; then
  echo -e "  ${GREEN}✅ No embedded JSON lock — skipping${NC}"
elif [[ "$HAS_LOCK" == YES:* ]]; then
  EMBEDDED_LOCK_ID="${HAS_LOCK#YES:}"
  echo -e "  ${RED}🔒 Embedded lock found — ID: $EMBEDDED_LOCK_ID${NC}"

  if [[ "$DRY_RUN" != "--dry-run" ]]; then
    # Remove the lock key from the JSON
    python3 << PYEOF
import json, shutil, sys

state_file = "$TMP_STATE"
with open(state_file) as f:
    state = json.load(f)

if 'lock' in state:
    lock_info = state.pop('lock')
    print(f"  Removed lock: {json.dumps(lock_info, indent=2)}")

with open(state_file, 'w') as f:
    json.dump(state, f, indent=2)
    f.write('\n')
print("  State JSON updated — lock removed")
PYEOF

    # Upload the cleaned state back
    az storage blob upload \
      --account-name "$SA_NAME" \
      --container-name "$CONTAINER" \
      --name "$STATE_KEY" \
      --file "$TMP_STATE" \
      --auth-mode login \
      --overwrite \
      -o none
    echo -e "  ${GREEN}✅ Cleaned state uploaded — embedded lock removed${NC}"

    # Also try terraform force-unlock as belt-and-suspenders
    # (requires terraform to be initialized)
    if command -v terraform &>/dev/null && [[ -n "$EMBEDDED_LOCK_ID" ]]; then
      echo -e "  ${YELLOW}→ Running terraform force-unlock $EMBEDDED_LOCK_ID${NC}"
      terraform force-unlock -force "$EMBEDDED_LOCK_ID" 2>/dev/null || true
    fi
  else
    echo -e "  [DRY-RUN] Would remove embedded lock ID: $EMBEDDED_LOCK_ID"
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# LOCK TYPE 3: .terraform.lock.hcl provider lock (NOT a state lock)
# This is a different file — it locks provider versions, not state
# Listed here for completeness — this should NOT be deleted in production
# ─────────────────────────────────────────────────────────────────────────────
echo -e "\n${BOLD}[Lock Type 3] .terraform.lock.hcl (provider version lock)...${NC}"
echo -e "  ${YELLOW}ℹ️  This is a PROVIDER version lock — NOT a state lock${NC}"
echo -e "  ${YELLOW}   Do NOT delete this file — it ensures consistent provider versions${NC}"
echo -e "  ${YELLOW}   Only update it via: terraform providers lock -platform=linux_amd64${NC}"

# ─────────────────────────────────────────────────────────────────────────────
# LOCK TYPE 4: Stale lock info in state backend (DynamoDB equivalent in Azure)
# Azure uses Blob Leases natively — no separate lock table needed
# But check if there's a .tflock metadata blob left behind
# ─────────────────────────────────────────────────────────────────────────────
echo -e "\n${BOLD}[Lock Type 4] Stale lock metadata blob...${NC}"
LOCK_META_KEY="${STATE_KEY}.lock"

LOCK_META_EXISTS=$(az storage blob exists \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$LOCK_META_KEY" \
  --auth-mode login \
  --query "exists" -o tsv 2>/dev/null || echo "false")

if [[ "$LOCK_META_EXISTS" == "true" ]]; then
  echo -e "  ${RED}🔒 Stale .lock metadata blob found: $LOCK_META_KEY${NC}"
  if [[ "$DRY_RUN" != "--dry-run" ]]; then
    az storage blob delete \
      --account-name "$SA_NAME" \
      --container-name "$CONTAINER" \
      --name "$LOCK_META_KEY" \
      --auth-mode login \
      -o none
    echo -e "  ${GREEN}✅ Stale lock metadata blob deleted${NC}"
  else
    echo -e "  [DRY-RUN] Would delete: $LOCK_META_KEY"
  fi
else
  echo -e "  ${GREEN}✅ No stale lock metadata blob${NC}"
fi

# ─── Cleanup & verify ─────────────────────────────────────────────────────────
rm -rf "$TEMP_DIR"

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  POST-UNLOCK VERIFICATION${NC}"
echo -e "${BOLD}========================================================${NC}"

FINAL_LEASE=$(az storage blob show \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --auth-mode login \
  --query "properties.lease.status" -o tsv 2>/dev/null || echo "unknown")

if [[ "$FINAL_LEASE" == "unlocked" ]]; then
  echo -e "  ${GREEN}✅ State file is now UNLOCKED${NC}"
  echo -e "  ${GREEN}→ Proceed to: 04_validate_state.sh${NC}"
else
  echo -e "  ${RED}❌ State still shows lease status: $FINAL_LEASE${NC}"
  echo -e "  ${YELLOW}→ Manual intervention may be needed${NC}"
  echo -e "  ${YELLOW}→ Check if your SP has 'Storage Blob Data Contributor' role${NC}"
fi
echo -e "${BOLD}========================================================${NC}\n"
