# Terraform Lock Types — Production Reference Guide

## The 4 Lock Types You'll Encounter in MNCs

---

### Lock Type 1: Azure Blob Lease Lock ⚡ (Most Common)

**What it is:** When Terraform acquires a state file, it puts an **Azure Blob Lease** on the blob. This is Azure's native distributed locking mechanism.

**How it appears:**
```
Error: Error locking state: Error acquiring the state lock: 
storage: service returned error: StatusCode=409, ErrorCode=LeaseAlreadyPresent
```

**Why it happens in production:**
- Pipeline killed via `Cancel` in Azure DevOps mid-run
- Build agent VM restarted or crashed
- Network timeout between build agent and Azure Storage
- Developer ran `terraform apply` locally while pipeline was running
- Pipeline timed out (Azure DevOps default 60-min limit)

**Detection:**
```bash
az storage blob show \
  --account-name sttfstateprod001 \
  --container-name sub-prod-001 \
  --name aks-cluster/prod/terraform.tfstate \
  --auth-mode login \
  --query "properties.lease.status" -o tsv
# Returns: locked | unlocked
```

**Fix:**
```bash
# Break the lease (safe — doesn't modify state content)
az storage blob lease break \
  --account-name sttfstateprod001 \
  --container-name sub-prod-001 \
  --blob-name aks-cluster/prod/terraform.tfstate \
  --auth-mode login
```

**Prevention:**
```yaml
# In Azure DevOps pipeline — always set timeout
- task: TerraformTaskV4@4
  timeoutInMinutes: 30  # Don't let it hang forever
  inputs:
    command: apply
```

---

### Lock Type 2: Terraform JSON Embedded Lock

**What it is:** When Terraform acquires a state lock, it writes lock metadata INSIDE the state JSON. If cleanup fails, this JSON lock persists even after the blob lease expires.

**How it appears:**
```
Error: Error locking state: Error acquiring the state lock: 
ConditionalRequestFailed - The condition specified using HTTP conditional header(s) is not met.
Lock Info:
  ID:        f5da3d5e-d4f2-4b7a-...
  Path:      sub-prod-001/aks-cluster/prod/terraform.tfstate
  Operation: OperationTypeApply
  Who:       user@company.com
  Version:   1.5.7
  Created:   2024-01-15 09:23:41.122...
```

**Fix:**
```bash
# Method 1: Using terraform directly (requires init)
terraform force-unlock f5da3d5e-d4f2-4b7a-...

# Method 2: Manual JSON surgery (when terraform can't connect)
# Pull state → edit out the "lock" key → push back
terraform state pull > /tmp/state_locked.json
python3 -c "
import json
s = json.load(open('/tmp/state_locked.json'))
s.pop('lock', None)
json.dump(s, open('/tmp/state_unlocked.json','w'), indent=2)
print('Lock removed')
"
terraform state push /tmp/state_unlocked.json
```

---

### Lock Type 3: `.terraform.lock.hcl` — Provider Version Lock

**What it is:** NOT a state lock. This file locks provider VERSIONS for consistency.

**CRITICAL:** Do NOT delete this file — it's a feature, not a problem!

```hcl
# .terraform.lock.hcl
provider "registry.terraform.io/hashicorp/azurerm" {
  version     = "3.85.0"
  constraints = "~> 3.0"
  hashes = [
    "h1:Ek...",
    "zh:f98...",
  ]
}
```

**When it causes issues:**
- CI/CD runs on different OS than where lock was created
- Lock was generated for `linux_amd64` but agent is `windows_amd64`

**Fix:**
```bash
# Regenerate for multiple platforms
terraform providers lock \
  -platform=linux_amd64 \
  -platform=darwin_amd64 \
  -platform=windows_amd64
```

---

### Lock Type 4: Stale `.tflock` Metadata Blob

**What it is:** Some older Terraform versions or custom backends create a separate `<state_key>.lock` metadata blob alongside the state blob.

**Detection:**
```bash
az storage blob list \
  --account-name sttfstateprod001 \
  --container-name sub-prod-001 \
  --auth-mode login \
  --query "[?ends_with(name, '.lock')]"
```

**Fix:**
```bash
az storage blob delete \
  --account-name sttfstateprod001 \
  --container-name sub-prod-001 \
  --name aks-cluster/prod/terraform.tfstate.lock \
  --auth-mode login
```

---

## Decision Tree: Which Lock Am I Dealing With?

```
Pipeline fails with lock error?
│
├─► Check blob lease status first:
│   az storage blob show ... --query "properties.lease.status"
│   │
│   ├─► "locked" → LOCK TYPE 1 (Blob Lease)
│   │            → Run: az storage blob lease break ...
│   │
│   └─► "unlocked" → Check for embedded lock in state JSON
│                    terraform state pull | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('lock','None'))"
│                    │
│                    ├─► Lock data present → LOCK TYPE 2 (JSON embedded)
│                    │                    → Run: terraform force-unlock <ID>
│                    │
│                    └─► No lock in JSON → Check for .lock blob
│                                          az storage blob list ... | grep .lock
│                                          │
│                                          ├─► Found → LOCK TYPE 4 (Stale metadata)
│                                          │          → Delete the .lock blob
│                                          │
│                                          └─► Nothing → Check .terraform.lock.hcl
│                                                        → LOCK TYPE 3 (Provider version)
│                                                        → terraform providers lock --platform=...
```
