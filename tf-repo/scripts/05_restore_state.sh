#!/usr/bin/env bash
# =============================================================================
# 05_restore_state.sh — Restore Terraform State from Azure Blob Version
# Use when: state JSON is corrupt, accidental delete, wrong apply
# Usage: ./05_restore_state.sh <storage_account> <container> <state_key> <state_subscription_id> [snapshot_timestamp]
# =============================================================================

set -euo pipefail
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; NC='\033[0m'; BOLD='\033[1m'

SA_NAME="${1:?'Missing storage_account_name'}"
CONTAINER="${2:?'Missing container_name'}"
STATE_KEY="${3:?'Missing state_blob_key'}"
STATE_SUB_ID="${4:?'Missing state_subscription_id'}"
TARGET_SNAPSHOT="${5:-}"  # Optional: specific snapshot timestamp

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  STATE RESTORE — $(date '+%Y-%m-%d %H:%M:%S')${NC}"
echo -e "${BOLD}========================================================${NC}"

az account set --subscription "$STATE_SUB_ID"

# ─── List available versions ──────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 1] Available blob versions/snapshots...${NC}"

VERSIONS=$(az storage blob list \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --prefix "$STATE_KEY" \
  --include vs \
  --auth-mode login \
  -o json 2>/dev/null)

echo "$VERSIONS" | python3 << 'PYEOF'
import json, sys
blobs = json.load(sys.stdin)
versions = [b for b in blobs if b.get('snapshot') or b.get('versionId')]
if not versions:
    print("  ⚠️  No versions or snapshots found!")
    print("  → Check if versioning is enabled on the storage account")
    sys.exit(1)

print(f"  Found {len(versions)} version(s):\n")
for i, b in enumerate(sorted(versions, key=lambda x: x.get('properties',{}).get('lastModified',''), reverse=True)):
    snap = b.get('snapshot', b.get('versionId', 'N/A'))
    size = b.get('properties',{}).get('contentLength', 0)
    modified = b.get('properties',{}).get('lastModified', 'unknown')
    is_current = b.get('isCurrentVersion', False)
    marker = " ← CURRENT" if is_current else ""
    print(f"  [{i+1:02d}] {snap}  |  {size} bytes  |  {modified}{marker}")
PYEOF

# ─── Select version to restore ────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 2] Selecting version to restore...${NC}"

if [[ -z "$TARGET_SNAPSHOT" ]]; then
  echo -e "  ${YELLOW}No snapshot specified — using last local backup from 02_backup_state.sh${NC}"

  if [[ -f /tmp/tf_incident_state.env ]]; then
    source /tmp/tf_incident_state.env
    if [[ -f "$BACKUP_DIR/terraform.tfstate.backup" ]]; then
      RESTORE_FROM_LOCAL=true
      echo -e "  Local backup: ${GREEN}$BACKUP_DIR/terraform.tfstate.backup${NC}"
    fi
  fi

  if [[ "${RESTORE_FROM_LOCAL:-false}" != "true" ]]; then
    # Auto-select the second most recent (previous good version)
    echo -e "  ${YELLOW}Auto-selecting the second most recent blob version...${NC}"
    TARGET_SNAPSHOT=$(az storage blob list \
      --account-name "$SA_NAME" \
      --container-name "$CONTAINER" \
      --prefix "$STATE_KEY" \
      --include s \
      --auth-mode login \
      --query "sort_by([?snapshot], &snapshot)[-2].snapshot" -o tsv 2>/dev/null || echo "")

    if [[ -z "$TARGET_SNAPSHOT" ]]; then
      echo -e "  ${RED}❌ No previous snapshot available!${NC}"
      echo -e "  ${YELLOW}→ Ensure blob versioning/snapshots are enabled on the storage account${NC}"
      exit 1
    fi
    echo -e "  Target snapshot: ${GREEN}$TARGET_SNAPSHOT${NC}"
  fi
fi

# ─── Pre-restore backup of CURRENT (corrupt) state ───────────────────────────
echo -e "\n${BOLD}[Step 3] Saving current (corrupt) state as forensic backup...${NC}"
FORENSIC_BACKUP="/tmp/corrupt_state_$(date '+%Y%m%d_%H%M%S').tfstate"

az storage blob download \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --file "$FORENSIC_BACKUP" \
  --auth-mode login \
  --no-progress \
  -o none 2>/dev/null || true

echo -e "  Forensic backup: ${GREEN}$FORENSIC_BACKUP${NC}"

# ─── Restore ─────────────────────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 4] Restoring state...${NC}"
TEMP_RESTORE="/tmp/terraform_restore_$(date '+%Y%m%d_%H%M%S').tfstate"

if [[ "${RESTORE_FROM_LOCAL:-false}" == "true" ]]; then
  echo -e "  Restoring from local backup: $BACKUP_DIR/terraform.tfstate.backup"
  cp "$BACKUP_DIR/terraform.tfstate.backup" "$TEMP_RESTORE"
else
  echo -e "  Restoring from blob snapshot: $TARGET_SNAPSHOT"
  az storage blob download \
    --account-name "$SA_NAME" \
    --container-name "$CONTAINER" \
    --name "$STATE_KEY" \
    --file "$TEMP_RESTORE" \
    --auth-mode login \
    --no-progress \
    --snapshot "$TARGET_SNAPSHOT" \
    -o none
fi

# Validate restored state
echo -e "\n${BOLD}[Step 5] Validating restored state...${NC}"
if python3 -m json.tool "$TEMP_RESTORE" > /dev/null 2>&1; then
  TF_SERIAL=$(python3 -c "import json; d=json.load(open('$TEMP_RESTORE')); print(d.get('serial',0))")
  RESOURCE_COUNT=$(python3 -c "import json; d=json.load(open('$TEMP_RESTORE')); print(len(d.get('resources',[])))")
  echo -e "  ${GREEN}✅ Restored state is valid JSON${NC}"
  echo -e "  Serial: $TF_SERIAL | Resources: $RESOURCE_COUNT"
else
  echo -e "  ${RED}❌ Restored state is also invalid — try an older version!${NC}"
  exit 1
fi

# ─── Increment serial to prevent conflicts ────────────────────────────────────
echo -e "\n${BOLD}[Step 6] Incrementing state serial (prevent serial conflict)...${NC}"
python3 << PYEOF
import json

with open("$TEMP_RESTORE") as f:
    state = json.load(f)

old_serial = state.get('serial', 0)
state['serial'] = old_serial + 1  # Critical: prevents "serial too low" error

with open("$TEMP_RESTORE", 'w') as f:
    json.dump(state, f, indent=2)
    f.write('\n')

print(f"  Serial updated: {old_serial} → {state['serial']}")
PYEOF

# ─── Upload restored state ────────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 7] Uploading restored state...${NC}"

read -p "  ⚠️  About to overwrite PRODUCTION state. Type 'RESTORE' to confirm: " CONFIRM
if [[ "$CONFIRM" != "RESTORE" ]]; then
  echo -e "  ${YELLOW}Restore aborted by user${NC}"
  exit 0
fi

az storage blob upload \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --file "$TEMP_RESTORE" \
  --auth-mode login \
  --overwrite \
  -o none

echo -e "  ${GREEN}✅ State restored and uploaded successfully!${NC}"

rm -f "$TEMP_RESTORE"

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  RESTORE COMPLETE${NC}"
echo -e "${BOLD}========================================================${NC}"
echo -e "  ${YELLOW}Next steps:${NC}"
echo -e "  1. Run 04_validate_state.sh to verify state is clean"
echo -e "  2. Run terraform plan to check for drift"
echo -e "  3. Re-trigger your Azure DevOps pipeline"
echo -e "  ${YELLOW}Forensic backup of corrupt state: $FORENSIC_BACKUP${NC}"
echo -e "${BOLD}========================================================${NC}\n"
