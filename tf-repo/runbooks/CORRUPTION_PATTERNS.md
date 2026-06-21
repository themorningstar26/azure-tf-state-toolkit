# Terraform State Corruption — Production Patterns & Fixes

## Pattern 1: Empty State File (0 bytes or `{}`)

**Symptoms:**
```
Error: Failed to load state: state file is empty
```
or plan tries to create ALL resources from scratch.

**Root cause:** Mid-upload failure. Terraform wrote 0 bytes to the blob during a network cut.

**Detection:**
```bash
az storage blob show \
  --account-name <sa> --container-name <container> --name <key> \
  --auth-mode login --query "properties.contentLength"
# Returns: 0 → CORRUPT
```

**Fix:** Restore from previous blob version.
```bash
./scripts/05_restore_state.sh <sa> <container> <key> <state_sub_id>
```

---

## Pattern 2: Serial Conflict ("serial too low")

**Symptoms:**
```
Error: Failed to save state: failed to upload state:
  the serial number of the state file is too low
```

**Root cause:** Two concurrent pipeline runs both read the same state (serial N), one wrote back (serial N+1), the other tries to write back also at serial N — rejected.

**Fix:**
```bash
terraform state pull > /tmp/current.tfstate

python3 -c "
import json
s = json.load(open('/tmp/current.tfstate'))
print('Current serial:', s['serial'])
s['serial'] += 1
json.dump(s, open('/tmp/current_fixed.tfstate','w'), indent=2)
print('New serial:', s['serial'])
"

terraform state push /tmp/current_fixed.tfstate
```

**Prevention:** Never allow concurrent pipeline runs on the same state file.
```yaml
# Azure DevOps — prevent concurrent runs
lockBehavior: sequential
```

---

## Pattern 3: Lineage Mismatch

**Symptoms:**
```
Error: state lineage "abc-123" does not match "xyz-789"
```

**Root cause:** Someone ran `terraform init` in a fresh directory and Terraform created a new local state with a new lineage UUID, then tried to push it over the remote state.

**Fix:** Do NOT push the mismatched state. Pull the correct remote state.
```bash
terraform state pull > /tmp/remote_state.tfstate
# Work from this. Never push a state with a different lineage.
```

---

## Pattern 4: Partial Resource Block (truncated JSON)

**Symptoms:**
```
Error: Failed to load state: unexpected end of JSON input
```

**Root cause:** Write was interrupted mid-blob-upload. JSON is valid up to byte N, then cuts off.

**Detection:**
```bash
az storage blob download ... --file /tmp/check.tfstate
python3 -m json.tool /tmp/check.tfstate
# Will fail with: JSONDecodeError: Expecting value: line X column Y
```

**Fix:** Restore from blob version. There is no safe way to repair truncated JSON state — the resource block boundaries are unknown.

---

## Pattern 5: Drift After Partial Apply (most dangerous)

**Symptoms:** terraform plan shows resources to DELETE that are actually running in Azure.

**Root cause:** An apply was interrupted mid-run. Some resources were created/modified in Azure but their state wasn't written back. Terraform's state reflects a mix of old and new.

**This is NOT a corruption issue — it's a drift issue.**

**Fix — never just re-apply:**
```bash
# Step 1: Run refresh-only plan to see what drifted
terraform plan -refresh-only -out=drift.tfplan

# Step 2: Review CAREFULLY — any unexpected destroys = STOP
# Step 3: Apply only the drifted resources individually
terraform apply -target=azurerm_kubernetes_cluster.main -refresh-only

# Step 4: Verify, then full plan
terraform plan
```

---

## Pattern 6: Wrong Workspace State

**Symptoms:** State exists but shows resources from a different environment.

**Root cause:** Engineer ran `terraform workspace select prod` but state key was pointing to `dev/terraform.tfstate`. Or workspace was switched mid-incident.

**Detection:**
```bash
terraform workspace show
# Compare with the key in backend.tf
```

**Fix:**
```bash
terraform workspace select <correct_workspace>
terraform state list  # Verify resources match expected environment
```
