#!/usr/bin/env bash
# =============================================================================
# 07_state_surgery.sh — Terraform State Surgery (mv / rm / pull / push)
# For: Fixing duplicate resources, removing orphans, renaming modules
#
# ⚠️  DANGER ZONE — Every command modifies production state
# ALWAYS run 02_backup_state.sh first!
# Usage: ./07_state_surgery.sh <operation> [args...]
#
# Operations:
#   list                          — List all resources in state
#   pull   <output_file>          — Pull full state to local file
#   push   <input_file>           — Push local file to remote (DANGEROUS)
#   show   <resource_address>     — Show details of one resource
#   mv     <src> <dst>            — Rename/move resource in state
#   rm     <resource_address>     — Remove resource from state (no destroy)
#   import <resource_address> <azure_resource_id>  — Import existing resource
#   taint  <resource_address>     — Mark resource for recreation
#   untaint <resource_address>    — Remove taint
# =============================================================================

set -euo pipefail
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; NC='\033[0m'; BOLD='\033[1m'

OPERATION="${1:-help}"

confirm() {
  local msg="$1"
  echo -e "${RED}⚠️  $msg${NC}"
  read -p "  Type 'YES' to confirm: " c
  [[ "$c" == "YES" ]] || { echo "Aborted."; exit 0; }
}

check_backup() {
  if [[ ! -f /tmp/tf_incident_state.env ]]; then
    echo -e "${RED}❌ No backup record found. Run 02_backup_state.sh first!${NC}"
    exit 1
  fi
  source /tmp/tf_incident_state.env
  echo -e "  Using backup: ${GREEN}$BACKUP_DIR${NC}"
}

case "$OPERATION" in

  list)
    echo -e "${BOLD}All resources in state:${NC}"
    terraform state list 2>/dev/null | sort | \
      awk '{
        split($0, a, ".");
        indent = "";
        for(i=1; i<=length(a)-1; i++) indent = indent "  ";
        print indent "• " $0
      }'
    TOTAL=$(terraform state list | wc -l)
    echo -e "\nTotal: ${GREEN}$TOTAL resources${NC}"
    ;;

  pull)
    OUTPUT="${2:-./state_pulled_$(date '+%Y%m%d_%H%M%S').tfstate}"
    echo -e "${BOLD}Pulling state to: $OUTPUT${NC}"
    terraform state pull > "$OUTPUT"
    python3 -m json.tool "$OUTPUT" > /dev/null && \
      echo -e "${GREEN}✅ State pulled and is valid JSON${NC}" || \
      echo -e "${RED}❌ Pulled state is invalid JSON${NC}"
    echo -e "File: ${GREEN}$OUTPUT${NC}"
    ;;

  push)
    INPUT="${2:?'Missing input_file for push operation'}"
    check_backup
    [[ ! -f "$INPUT" ]] && { echo -e "${RED}File not found: $INPUT${NC}"; exit 1; }

    # Validate before pushing
    python3 -m json.tool "$INPUT" > /dev/null || \
      { echo -e "${RED}❌ Input file is invalid JSON — refusing to push${NC}"; exit 1; }

    SERIAL=$(python3 -c "import json; print(json.load(open('$INPUT')).get('serial',0))")
    RESOURCES=$(python3 -c "import json; print(len(json.load(open('$INPUT')).get('resources',[])))")

    echo -e "${YELLOW}About to push:${NC}"
    echo -e "  File      : $INPUT"
    echo -e "  Serial    : $SERIAL"
    echo -e "  Resources : $RESOURCES"

    confirm "This will OVERWRITE production state with $INPUT"
    terraform state push "$INPUT"
    echo -e "${GREEN}✅ State pushed successfully${NC}"
    ;;

  show)
    ADDR="${2:?'Missing resource address'}"
    echo -e "${BOLD}Resource details: $ADDR${NC}\n"
    terraform state show "$ADDR"
    ;;

  mv)
    SRC="${2:?'Missing source resource address'}"
    DST="${3:?'Missing destination resource address'}"
    check_backup

    echo -e "${BOLD}Moving resource in state:${NC}"
    echo -e "  From: ${YELLOW}$SRC${NC}"
    echo -e "  To  : ${GREEN}$DST${NC}"
    confirm "Move '$SRC' → '$DST' in state?"

    terraform state mv "$SRC" "$DST"
    echo -e "${GREEN}✅ Moved successfully: $SRC → $DST${NC}"
    ;;

  rm)
    ADDR="${2:?'Missing resource address to remove'}"
    check_backup

    echo -e "${BOLD}Removing from state (does NOT destroy the Azure resource):${NC}"
    echo -e "  Address: ${YELLOW}$ADDR${NC}"
    confirm "Remove '$ADDR' from Terraform state?"

    terraform state rm "$ADDR"
    echo -e "${GREEN}✅ Removed from state: $ADDR${NC}"
    echo -e "${YELLOW}   The Azure resource still exists — re-import it if needed${NC}"
    ;;

  import)
    ADDR="${2:?'Missing terraform resource address'}"
    AZURE_ID="${3:?'Missing Azure resource ID'}"

    echo -e "${BOLD}Importing Azure resource into state:${NC}"
    echo -e "  TF address : ${YELLOW}$ADDR${NC}"
    echo -e "  Azure ID   : ${YELLOW}$AZURE_ID${NC}"

    terraform import "$ADDR" "$AZURE_ID"
    echo -e "${GREEN}✅ Imported: $AZURE_ID → $ADDR${NC}"
    ;;

  taint)
    ADDR="${2:?'Missing resource address'}"
    confirm "Taint '$ADDR'? It will be DESTROYED and recreated on next apply."
    terraform taint "$ADDR"
    echo -e "${GREEN}✅ Tainted: $ADDR${NC}"
    ;;

  untaint)
    ADDR="${2:?'Missing resource address'}"
    terraform untaint "$ADDR"
    echo -e "${GREEN}✅ Untainted: $ADDR${NC}"
    ;;

  help|*)
    echo -e "\n${BOLD}07_state_surgery.sh — Available Operations${NC}\n"
    echo -e "  ${GREEN}list${NC}                                   — List all state resources"
    echo -e "  ${GREEN}pull${NC} [output_file]                     — Pull state to file"
    echo -e "  ${RED}push${NC} <input_file>                      — Push file to remote state ⚠️"
    echo -e "  ${GREEN}show${NC} <resource_address>               — Show resource details"
    echo -e "  ${YELLOW}mv${NC}   <src_addr> <dst_addr>            — Rename resource in state ⚠️"
    echo -e "  ${YELLOW}rm${NC}   <resource_address>               — Remove from state (no destroy) ⚠️"
    echo -e "  ${GREEN}import${NC} <tf_addr> <azure_id>           — Import existing resource"
    echo -e "  ${YELLOW}taint${NC}   <resource_address>            — Mark for recreation ⚠️"
    echo -e "  ${YELLOW}untaint${NC} <resource_address>            — Remove taint"
    echo -e "\n  ⚠️  = modifies state — run 02_backup_state.sh first!\n"
    ;;

esac
