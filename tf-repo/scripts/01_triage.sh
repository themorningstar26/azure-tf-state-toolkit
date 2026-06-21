#!/usr/bin/env bash
# =============================================================================
# 01_triage.sh — Terraform State Lock & Corruption Triage
# Usage: ./01_triage.sh <storage_account> <container> <state_key> <subscription_id>
# MNC Production Script — Safe (read-only, no modifications)
# =============================================================================

set -euo pipefail
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; NC='\033[0m'; BOLD='\033[1m'

SA_NAME="${1:-}"
CONTAINER="${2:-}"
STATE_KEY="${3:-}"
STATE_SUB_ID="${4:-}"

usage() {
  echo "Usage: $0 <storage_account_name> <container_name> <state_blob_key> <state_subscription_id>"
  echo "Example: $0 sttfstateprod001 sub-prod-001 aks-cluster/prod/terraform.tfstate xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
  exit 1
}

[[ -z "$SA_NAME" || -z "$CONTAINER" || -z "$STATE_KEY" || -z "$STATE_SUB_ID" ]] && usage

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  TERRAFORM STATE TRIAGE — $(date '+%Y-%m-%d %H:%M:%S')${NC}"
echo -e "${BOLD}========================================================${NC}"
echo -e "Storage Account : ${YELLOW}$SA_NAME${NC}"
echo -e "Container       : ${YELLOW}$CONTAINER${NC}"
echo -e "State Key       : ${YELLOW}$STATE_KEY${NC}"
echo -e "State Sub ID    : ${YELLOW}$STATE_SUB_ID${NC}\n"

# ─── 1. SWITCH TO STATE SUBSCRIPTION ─────────────────────────────────────────
echo -e "${BOLD}[Step 1] Switching to state subscription...${NC}"
az account set --subscription "$STATE_SUB_ID"
CURRENT_SUB=$(az account show --query "name" -o tsv)
echo -e "  Active subscription: ${GREEN}$CURRENT_SUB${NC}"

# ─── 2. CHECK BLOB EXISTS ─────────────────────────────────────────────────────
echo -e "\n${BOLD}[Step 2] Checking blob existence...${NC}"
BLOB_EXISTS=$(az storage blob exists \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --auth-mode login \
  --query "exists" -o tsv 2>/dev/null || echo "false")

if [[ "$BLOB_EXISTS" == "false" ]]; then
  echo -e "  ${RED}❌ CRITICAL: State blob does not exist!${NC}"
  echo -e "  ${YELLOW}→ Check if key is correct OR state was accidentally deleted${NC}"
  echo -e "  ${YELLOW}→ Run: az storage blob list --account-name $SA_NAME --container-name $CONTAINER --auth-mode login${NC}"
  exit 2
fi
echo -e "  ${GREEN}✅ Blob exists${NC}"

# ─── 3. CHECK BLOB LEASE STATUS (LOCK TYPE) ──────────────────────────────────
echo -e "\n${BOLD}[Step 3] Checking blob lease (lock status)...${NC}"
BLOB_PROPS=$(az storage blob show \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --name "$STATE_KEY" \
  --auth-mode login \
  -o json 2>/dev/null)

LEASE_STATUS=$(echo "$BLOB_PROPS" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('properties',{}).get('lease',{}).get('status','unknown'))")
LEASE_STATE=$(echo "$BLOB_PROPS" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('properties',{}).get('lease',{}).get('state','unknown'))")
BLOB_SIZE=$(echo "$BLOB_PROPS" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('properties',{}).get('contentLength',0))")
LAST_MODIFIED=$(echo "$BLOB_PROPS" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('properties',{}).get('lastModified','unknown'))")

echo -e "  Lease Status  : ${YELLOW}$LEASE_STATUS${NC}"
echo -e "  Lease State   : ${YELLOW}$LEASE_STATE${NC}"
echo -e "  Blob Size     : ${YELLOW}$BLOB_SIZE bytes${NC}"
echo -e "  Last Modified : ${YELLOW}$LAST_MODIFIED${NC}"

if [[ "$LEASE_STATUS" == "locked" ]]; then
  echo -e "\n  ${RED}🔒 LOCK DETECTED — Blob lease is LOCKED${NC}"
  echo -e "  ${YELLOW}→ Next: Run 03_force_unlock.sh to break the lease${NC}"
  LOCK_DETECTED=true
else
  echo -e "\n  ${GREEN}✅ No blob lease lock detected${NC}"
  LOCK_DETECTED=false
fi

# ─── 4. CHECK TERRAFORM LOCK FILE IN STATE ────────────────────────────────────
echo -e "\n${BOLD}[Step 4] Downloading state to check for embedded .terraform.lock...${NC}"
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

if [[ ! -s "$TMP_STATE" ]]; then
  echo -e "  ${RED}❌ CRITICAL: Downloaded state file is EMPTY — possible corruption!${NC}"
  echo -e "  ${YELLOW}→ Run 05_restore_state.sh to restore from blob version${NC}"
  rm -rf "$TEMP_DIR"
  exit 3
fi

# ─── 5. VALIDATE JSON STRUCTURE ───────────────────────────────────────────────
echo -e "\n${BOLD}[Step 5] Validating state JSON integrity...${NC}"
if python3 -m json.tool "$TMP_STATE" > /dev/null 2>&1; then
  echo -e "  ${GREEN}✅ State file is valid JSON${NC}"
  JSON_VALID=true
else
  echo -e "  ${RED}❌ CRITICAL: State file is CORRUPT (invalid JSON)!${NC}"
  JSON_VALID=false
fi

# ─── 6. PARSE TERRAFORM VERSION & SERIAL ─────────────────────────────────────
echo -e "\n${BOLD}[Step 6] Checking Terraform state metadata...${NC}"
TF_VERSION=$(python3 -c "import sys,json; d=json.load(open('$TMP_STATE')); print(d.get('terraform_version','unknown'))" 2>/dev/null || echo "unknown")
TF_SERIAL=$(python3 -c "import sys,json; d=json.load(open('$TMP_STATE')); print(d.get('serial',0))" 2>/dev/null || echo "unknown")
TF_LINEAGE=$(python3 -c "import sys,json; d=json.load(open('$TMP_STATE')); print(d.get('lineage','unknown'))" 2>/dev/null || echo "unknown")
RESOURCE_COUNT=$(python3 -c "import sys,json; d=json.load(open('$TMP_STATE')); print(len(d.get('resources',[])))" 2>/dev/null || echo "unknown")

echo -e "  Terraform Version : ${GREEN}$TF_VERSION${NC}"
echo -e "  State Serial      : ${GREEN}$TF_SERIAL${NC}"
echo -e "  State Lineage     : ${GREEN}$TF_LINEAGE${NC}"
echo -e "  Resource Count    : ${GREEN}$RESOURCE_COUNT${NC}"

# ─── 7. CHECK FOR EMBEDDED LOCK INFO ─────────────────────────────────────────
echo -e "\n${BOLD}[Step 7] Checking for embedded lock info in state...${NC}"
LOCK_ID=$(python3 -c "
import json
try:
    d = json.load(open('$TMP_STATE'))
    lock = d.get('lock', None)
    if lock:
        print('LOCK_FOUND:' + json.dumps(lock))
    else:
        print('NO_LOCK')
except:
    print('PARSE_ERROR')
" 2>/dev/null)

if [[ "$LOCK_ID" == NO_LOCK ]]; then
  echo -e "  ${GREEN}✅ No embedded lock info in state JSON${NC}"
elif [[ "$LOCK_ID" == PARSE_ERROR ]]; then
  echo -e "  ${RED}⚠️  Could not parse lock info — state may be corrupt${NC}"
else
  LOCK_DATA="${LOCK_ID#LOCK_FOUND:}"
  echo -e "  ${RED}🔒 EMBEDDED LOCK FOUND:${NC}"
  echo "$LOCK_DATA" | python3 -m json.tool | sed 's/^/     /'
  LOCK_ID_VAL=$(echo "$LOCK_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('ID','unknown'))")
  LOCK_WHO=$(echo "$LOCK_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('Who','unknown'))")
  echo -e "\n  ${YELLOW}→ To force-unlock: terraform force-unlock $LOCK_ID_VAL${NC}"
  echo -e "  ${YELLOW}→ Locked by: $LOCK_WHO${NC}"
fi

# ─── 8. CHECK BLOB VERSIONS (BACKUP AVAILABILITY) ────────────────────────────
echo -e "\n${BOLD}[Step 8] Checking available blob versions (backups)...${NC}"
VERSION_COUNT=$(az storage blob list \
  --account-name "$SA_NAME" \
  --container-name "$CONTAINER" \
  --prefix "$STATE_KEY" \
  --include v \
  --auth-mode login \
  --query "length(@)" -o tsv 2>/dev/null || echo "0")
echo -e "  Available versions: ${GREEN}$VERSION_COUNT${NC}"
if [[ "$VERSION_COUNT" -gt 0 ]]; then
  echo -e "  ${GREEN}✅ Versioned backups available — restoration possible${NC}"
  echo -e "  ${YELLOW}→ Run 05_restore_state.sh to restore a specific version${NC}"
fi

# ─── 9. CLEANUP & SUMMARY ────────────────────────────────────────────────────
rm -rf "$TEMP_DIR"

echo -e "\n${BOLD}========================================================${NC}"
echo -e "${BOLD}  TRIAGE SUMMARY${NC}"
echo -e "${BOLD}========================================================${NC}"

[[ "$LOCK_DETECTED" == "true" ]]  && echo -e "  ${RED}🔒 Blob Lease Lock    : DETECTED → Run 03_force_unlock.sh${NC}" \
                                  || echo -e "  ${GREEN}✅ Blob Lease Lock    : NONE${NC}"
[[ "$JSON_VALID" == "true" ]]     && echo -e "  ${GREEN}✅ JSON Integrity     : VALID${NC}" \
                                  || echo -e "  ${RED}❌ JSON Integrity     : CORRUPT → Run 05_restore_state.sh${NC}"
echo -e "  📦 Resources in state : $RESOURCE_COUNT"
echo -e "  📋 State serial       : $TF_SERIAL"
echo -e "  💾 Backup versions    : $VERSION_COUNT"
echo -e "${BOLD}========================================================${NC}\n"
