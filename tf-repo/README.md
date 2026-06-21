# Terraform State Corruption & Lock Recovery — Production Toolkit

> **Real incident.** Friday evening. Banking client. AKS node-pool upgrade mid-flight. 16 nodes drained, new pool not up, engineer lost connectivity. State locked. 90 minutes to SLA breach.  
> This repo is what we built so it never blindsides the team again.

---

## The Problem This Solves

When a Terraform apply is killed mid-run on Azure — agent crash, network cut, pipeline timeout — you're left with **two separate lock mechanisms in an inconsistent state**:

1. The **Azure Blob Lease** on the state file — expires naturally (≤60s)
2. The **embedded JSON lock inside the state file itself** — does NOT expire. Survives the blob lease. Keeps blocking every subsequent run.

In a centralized state setup (one Storage Account, multiple subscriptions), recovering incorrectly causes cascading failures. The wrong `ARM_SUBSCRIPTION_ID` during `terraform refresh` causes Terraform to 404 on your AKS cluster and generate a plan to **recreate it from scratch** — while it's serving live traffic.

This toolkit handles all of it, safely, in sequence.

---

## Architecture

```
┌─ PLATFORM SUBSCRIPTION ─────────────────────────────────────┐
│  Storage Account: sttfstateprod001                          │
│  ┌─────────────────┐  ┌─────────────────┐  ┌─────────────┐ │
│  │ sub-prod-001/   │  │ sub-prod-002/   │  │sub-nonprod/ │ │
│  │ aks/prod/       │  │ sql/prod/       │  │ aks/dev/    │ │
│  │ terraform.tfstate│  │ terraform.tfstate│  │ .tfstate   │ │
│  └─────────────────┘  └─────────────────┘  └─────────────┘ │
└─────────────────────────────────────────────────────────────┘
         ↑ backend "azurerm" { subscription_id = platform_sub }
         
┌─ PROJECT SUBSCRIPTION A ──┐   ┌─ PROJECT SUBSCRIPTION B ──┐
│  AKS, VMs, SQL, VNet      │   │  AKS, SQL, App Services   │
│  provider.azurerm          │   │  provider.azurerm         │
│  subscription_id = sub_A   │   │  subscription_id = sub_B  │
└───────────────────────────┘   └───────────────────────────┘
```

Same SP. Two RBAC scopes. One `backend.tf` subscription ≠ one `provider.tf` subscription. This distinction is the #1 source of production `terraform refresh` failures.

---

## Repository Structure

```
terraform-state-recovery/
├── .gitignore
├── README.md
│
├── scripts/                          # Run in this order during an incident
│   ├── 01_triage.sh                  # Read-only: detect lock type, validate JSON
│   ├── 02_backup_state.sh            # MANDATORY before anything else
│   ├── 03_force_unlock.sh            # All 4 lock types handled
│   ├── 04_validate_state.sh          # terraform init -reconfigure + refresh + plan
│   ├── 05_restore_state.sh           # Restore from versioned blob snapshot
│   ├── 06_multi_sub_reconfigure.sh   # Rebuild backend.tf + providers.tf, fix RBAC
│   └── 07_state_surgery.sh           # mv / rm / pull / push / import / taint
│
├── modules/
│   └── backend/
│       ├── main.tf                   # Central SA: GRS, versioning, AAD-only, Azure Policy
│       ├── variables.tf
│       ├── outputs.tf
│       └── example.tfvars
│
├── runbooks/
│   ├── LOCK_TYPES.md                 # Decision tree: which lock, which fix
│   ├── CORRUPTION_PATTERNS.md        # 6 corruption patterns with exact fixes
│   └── MULTI_SUB_BACKEND.md          # Cross-sub SP RBAC, init flags, ADO template
│
├── docs/
│   └── TERRAFORM_REFRESH_GUIDE.md   # Safe refresh in multi-sub — targeted approach
│
└── .github/
    └── workflows/
        └── state_health_check.yml    # Daily scan: locked blobs, empty blobs, orphans
```

---

## Quick Start — Incident Response

```bash
# Clone
git clone https://github.com/YOUR_USERNAME/terraform-state-recovery
cd terraform-state-recovery
chmod +x scripts/*.sh

# Step 1 — Triage (read-only, safe to run first)
./scripts/01_triage.sh \
  sttfstateprod001 \          # Storage account name
  sub-prod-001 \              # Container name
  aks/prod/terraform.tfstate \ # State blob key
  <platform-subscription-id>  # State subscription ID

# Step 2 — Backup (ALWAYS before touching state)
./scripts/02_backup_state.sh sttfstateprod001 sub-prod-001 aks/prod/terraform.tfstate <state-sub-id>

# Step 3 — Unlock (handles all 4 lock types)
./scripts/03_force_unlock.sh sttfstateprod001 sub-prod-001 aks/prod/terraform.tfstate <state-sub-id>
# Add --dry-run first to preview

# Step 4 — Validate + Refresh (multi-sub aware)
./scripts/04_validate_state.sh \
  ./infra/aks \               # Terraform working directory
  <project-subscription-id> \ # Where resources live
  <platform-subscription-id>  # Where state lives

# Step 5 — Restore (only if state is corrupt)
./scripts/05_restore_state.sh sttfstateprod001 sub-prod-001 aks/prod/terraform.tfstate <state-sub-id>

# Step 6 — Multi-sub backend reconfigure (if ARM_SUBSCRIPTION_ID was wrong)
./scripts/06_multi_sub_reconfigure.sh \
  --resource-sub-id <project-sub> \
  --state-sub-id <platform-sub> \
  --sa-name sttfstateprod001 \
  --container sub-prod-001 \
  --state-key aks/prod/terraform.tfstate \
  --tf-dir ./infra/aks
```

---

## Deploy Central State Backend

```bash
cd modules/backend
cp example.tfvars terraform.tfvars
# Edit terraform.tfvars with your subscription IDs and SP object IDs

terraform init
terraform plan
terraform apply
```

This provisions:
- Storage Account with **GRS replication** and **blob versioning enabled**
- **AAD-only auth** (`shared_access_key_enabled = false`) — no SAS keys
- Per-subscription containers with **scoped RBAC** (each SP only accesses its own container)
- **Diagnostic logging** to Log Analytics
- **Network ACLs** restricting access to build agent subnets

---

## The 25-Minute IRP

| Time | Action | Command |
|------|--------|---------|
| T+0  | Detect + classify (lock vs drift vs corrupt) | Check ADO logs |
| T+3  | Freeze all pipelines on this state blob | ADO pipeline disable |
| T+7  | **Backup — non-negotiable** | `02_backup_state.sh` |
| T+12 | Unlock (blob lease → JSON lock → metadata blob) | `03_force_unlock.sh` |
| T+17 | Reconcile drift with targeted refresh-only plan | `04_validate_state.sh` |
| T+25 | Controlled re-apply with `-target`, then full pipeline | ADO re-trigger |

---

## RBAC Requirements

| Identity | Scope | Role |
|----------|-------|------|
| SP / MSI | Project Subscription | `Contributor` |
| SP / MSI | State Storage Account | `Storage Blob Data Contributor` |
| ADO Service Connection | State Subscription | `Reader` (for init) |

```bash
# Grant SP access to state storage account
az role assignment create \
  --assignee <sp-object-id> \
  --role "Storage Blob Data Contributor" \
  --scope "/subscriptions/<STATE_SUB>/resourceGroups/rg-terraform-state/providers/Microsoft.Storage/storageAccounts/<SA_NAME>"
```

---

## Prevention Checklist

- [ ] Blob versioning enabled on state Storage Account
- [ ] `use_azuread_auth = true` — no SAS keys
- [ ] Pipeline timeout set to 30 min (not ADO default 60)
- [ ] `ARM_SUBSCRIPTION_ID` = resource sub (not state sub)
- [ ] State sub passed via `-backend-config` to init
- [ ] Daily health check workflow enabled
- [ ] Concurrent pipeline runs disabled (lockBehavior: sequential)
- [ ] Post-incident: use `-refresh-only -target` not bare `terraform refresh`

---

## Contributing

PRs welcome — especially for:
- Additional cloud providers (AWS S3+DynamoDB, GCS)
- Terragrunt-specific lock handling
- Additional corruption patterns

---

## License

MIT
