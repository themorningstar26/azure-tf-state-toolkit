#!/usr/bin/env bash
# =============================================================================
# 02_backup_state.sh — Snapshot Current State Before Any Modification
# ALWAYS run this BEFORE running force-unlock or restore scripts
# Usage: ./02_backup_state.sh <storage_account> <container> <state_key> <state_subscription_id>
# =============================================================================

set -euo pipefail
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; NC='\033[0m'; BOLD='\033[1m'

SA_NAME="${1:?'Missing storage_account_name'}"
CONTAINER="${2:?'Missing container_name'}"
STATE_KEY="${3:?'Missing state_blob_key'}"
STATE_SUB_ID="${4:?'Missing state_subscription_id'}"

TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
BACKUP_DIR="./state_backups/$TIMESTAMP"
LOCAL_BACKUP="$BACKUP_DIR/terraform.tfstate.backup"
BLOB_SNAPSHOT_TAG="emergency-backup-$TIMESTAMP"

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  STATE BACKUP — $TIMESTAMP${NC}"
echo -e "${BOLD}========================================================${NC}"

# ─── Switch subscription ──────────────────────────────────────────────────────
echo -e "\n${BOLD}[1/4] Switching to state subscription: $STATE_SUB_ID${NC}"
az account set --subscription "$STATE_SUB_ID"

# ─── Create local backup dir ──────────────────────────────────────────────────
mkdir -p "$BACKUP_DIR"

# ─── Download state locally ───────────────────────────────────────────────────
echo -e "\n${BOLD}[2/4] Downloading state file locally...${NC}"
az storage blob download \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --file "$LOCAL_BACKUP" \
  --auth-mode login \
  --no-progress \
  -o none

FILE_SIZE=$(wc -c < "$LOCAL_BACKUP")
echo -e "  ${GREEN}✅ Downloaded: $LOCAL_BACKUP ($FILE_SIZE bytes)${NC}"

# ─── Validate the downloaded backup ───────────────────────────────────────────
echo -e "\n${BOLD}[3/4] Validating backup integrity...${NC}"
if python3 -m json.tool "$LOCAL_BACKUP" > /dev/null 2>&1; then
  RESOURCE_COUNT=$(python3 -c "import json; d=json.load(open('$LOCAL_BACKUP')); print(len(d.get('resources',[])))")
  TF_SERIAL=$(python3 -c "import json; d=json.load(open('$LOCAL_BACKUP')); print(d.get('serial',0))")
  echo -e "  ${GREEN}✅ Valid JSON${NC}"
  echo -e "  Resources: $RESOURCE_COUNT | Serial: $TF_SERIAL"
else
  echo -e "  ${RED}⚠️  Backup JSON is INVALID — state is corrupt at source${NC}"
  echo -e "  ${YELLOW}   Backup saved anyway for forensics: $LOCAL_BACKUP${NC}"
fi

# ─── Create Azure Blob Snapshot ───────────────────────────────────────────────
echo -e "\n${BOLD}[4/4] Creating Azure Blob snapshot...${NC}"
SNAPSHOT_TIME=$(az storage blob snapshot \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --auth-mode login \
  --query "snapshot" -o tsv 2>/dev/null || echo "FAILED")

if [[ "$SNAPSHOT_TIME" != "FAILED" ]]; then
  echo -e "  ${GREEN}✅ Blob snapshot created at: $SNAPSHOT_TIME${NC}"
  echo -e "  ${YELLOW}   To restore this snapshot later:${NC}"
  echo -e "  ${YELLOW}   az storage blob copy start --source-blob '$STATE_KEY?snapshot=$SNAPSHOT_TIME' ...${NC}"
else
  echo -e "  ${YELLOW}⚠️  Blob snapshot failed (may need versioning enabled) — local backup available${NC}"
fi

# ─── Write metadata file ──────────────────────────────────────────────────────
cat > "$BACKUP_DIR/metadata.json" << EOF
{
  "timestamp": "$TIMESTAMP",
  "storage_account": "$SA_NAME",
  "container": "$CONTAINER",
  "state_key": "$STATE_KEY",
  "subscription_id": "$STATE_SUB_ID",
  "blob_snapshot": "$SNAPSHOT_TIME",
  "local_backup": "$LOCAL_BACKUP",
  "taken_by": "$(az account show --query 'user.name' -o tsv 2>/dev/null || echo 'unknown')"
}
EOF

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  BACKUP COMPLETE${NC}"
echo -e "${BOLD}========================================================${NC}"
echo -e "  Local backup  : ${GREEN}$LOCAL_BACKUP${NC}"
echo -e "  Metadata      : ${GREEN}$BACKUP_DIR/metadata.json${NC}"
echo -e "  Blob snapshot : ${GREEN}$SNAPSHOT_TIME${NC}"
echo -e "\n  ${YELLOW}⚠️  Keep this directory safe — needed for rollback!${NC}"
echo -e "${BOLD}========================================================${NC}\n"

# Export for chaining scripts
echo "BACKUP_DIR=$BACKUP_DIR" > /tmp/tf_incident_state.env
echo "SNAPSHOT_TIME=$SNAPSHOT_TIME" >> /tmp/tf_incident_state.env
