# Deploy guide: structure, setup and deployment

This guide takes you from a clean machine to a working gateway: tools, code, `az login`, the stacks, the edge, tests, lock-down and teardown. Sections 1-6 are setup, up to and including `az login`; sections 7-13 are the deployment. Background and design are in the [main README](../README.md).

## Start here: how the repo fits together

**You work inside one folder: this repo.** Microsoft's template is included in `infra\template` (pinned at `dabecf2`, our 3 changes already made, listed in `infra\template\OUR-CHANGES.md`), so there is nothing else to clone.

```
whitecase_repo\                              THIS repo
├── README.md                                Overview, design, how to add users
├── docs\                                    Spec, diagram, Word doc, deployment log
└── infra\
    ├── README.md                            This file: step-by-step deployment
    ├── env-example\eu\                      Example settings files (tfvars) to copy
    ├── scripts\deploy.ps1                   Runs ONE template stack (local state)
    ├── edge\                                OUR Terraform: Front Door + App Gateways
    └── template\                            The open-source TEMPLATE (Microsoft's code, included here; our 3 changes are in OUR-CHANGES.md)
        ├── stacks\                          The things you deploy, one folder each
        ├── modules\                         Building blocks the stacks use (you don't touch)
        └── environments\                    YOUR settings: one folder per region (you create these)
            ├── eu\                          (copied from infra\env-example\eu)
            └── us\
```

**What runs what**

| You run | Which deploys | Code lives in | Settings come from | State is saved in |
|---|---|---|---|---|
| `deploy.ps1 -Env eu -Stack <name>` (6 times, in order) | The gateway itself in one region (network, APIM, Foundry, policies, contracts) | `infra\template\stacks\<name>` | `infra\template\environments\eu\*.tfvars` | `infra\template\environments\eu\<name>.tfstate` |
| `terraform apply` inside `infra\edge` (once) | Front Door, WAF, Application Gateways, peering for **both** regions | Ours, `infra\edge\main.tf` | `infra\edge\both.tfvars` | `infra\edge\terraform.tfstate` |

**Why it is split this way**

- The template does the heavy lifting and gets updates from Microsoft, so we did not copy its code into git. The setup script pins a version (`dabecf2`) and applies a small patch.
- The template has no public entry point, so Front Door and the Application Gateways are our own stack (`edge`), applied after the gateway exists.
- Each region is its own set of stacks with its own state. Deploy EU and US separately; the edge then joins them.

**Notes**

- The Microsoft deployment guide that mentions `deploy.sh`, `dev.tfvars` and `enable_*` flags describes an older layout. The current template uses `stacks\`, and `deploy.ps1` here is our own script, not Microsoft's.
- The only things that go into the template folder are the settings files (step 7). The patch is applied for you by the setup script.
- `infra\template` and all state and tfvars are git-ignored. Back up `infra\template\environments` (it holds the state).

## How the Terraform is structured

There are two layers: the open-source **template** (stacks that call modules) and our own **edge** stack.

### 1. Template (`infra\template`, Microsoft's `terraform-ai-gateway-landing-zone`)

Each **stack** is a separate Terraform root with its own state, run one at a time in the order below. The stack code is thin and calls shared **modules**.

What the template folders are for:

| Folder | Purpose |
|---|---|
| `template\stacks\` | What you deploy. One folder per step; you run these with `deploy.ps1`. |
| `template\modules\` | Reusable building blocks the stacks call. You don't run or edit these (except our 3 changes). |
| `template\environments\<env>\` | Your settings (tfvars) and local state, one folder per region. Git-ignored. |
| `template\docs\`, `examples\`, `validation\`, `logicapp-src\` | Microsoft's docs, sample settings, acceptance tests and the Logic App code. Reference only. |

**Where is the APIM?** It is created by `template\stacks\platform\apim.tf`, which calls the module `template\modules\apim`. Its telemetry (loggers, token metric) is `modules\apim-telemetry`. Our `edge` stack only looks the APIM up by name.

| Stack | What it creates | Main modules it uses |
|---|---|---|
| `bootstrap` | Resource groups, state storage account, pipeline identities | n/a |
| `network` | VNet, subnets, NSGs, private DNS zones | `networking`, `private-dns` |
| `platform` | APIM, Foundry accounts and models, Key Vault, Event Hub, Cosmos DB, Logic App, App Insights, identities, policies | `apim`, `foundry`, `key-vault`, `eventhub`, `cosmosdb`, `logic-app`, `monitoring`, `apim-telemetry` |
| `gateway-config` | APIM APIs, named values, shared policy fragments | `gateway-api`, `apim-policy-fragments` |
| `llm-backend-onboarding` | One backend per model or region, routing, and the token-metric fragment | `llm-routing`, `apim-policy-fragments` |
| `access-contracts` | One APIM product and subscription per use case, with the allow-list and token limits | `access-contract` |
| `identity` (optional) | Entra app for token validation | `gateway-entra-app` |
| `app-hosting` (unused) | App Service Environment | `app-hosting` |

Conventions that hold across the stacks:

- Each stack has the same file set: `variables.common.tf` (shared inputs), `naming.tf` (the `naming` module), `locals.tf`, `providers.tf`, `backend.tf`, `outputs.tf`.
- Later stacks find earlier resources **by name** (`data` lookups), not by passing state between them. That is why `network_mode` matters: `greenfield` looks things up, while `alz_spoke` and `byo` pass IDs in (README section 4d).
- Inputs come from `environments\<env>\common.tfvars` plus `<stack>.tfvars`. One folder per region.
- State: the template's backend is remote storage. `deploy.ps1` overrides it to local by writing `backend_override.tf` into each stack and storing state at `environments\<env>\<stack>.tfstate`.

### 2. Our additions

- **Changes inside the template** (3 files, listed in `template\OUR-CHANGES.md`):
  - `modules\apim-telemetry` writes Key Vault secrets through ARM.
  - `frag-set-llm-usage.xml` records the `oid`.
- **`edge\`**: a single Terraform root, not a template stack.
  - Inputs: `regions` is a map with one entry per region (resource group, VNet name, `appgw_prefix`, APIM host), plus `allowed_client_cidrs` and `name_prefix`.
  - Per region (`for_each`): looks up the existing VNet, then creates the subnet, NSG, public IP, WAF policy, Application Gateway (with the `/eu` and `/us` prefix rewrite) and the peering.
  - Global: Front Door Premium (profile, endpoint, origin group, origins, route, WAF policy, security policy).
  - Outputs: `front_door_hostname` and `front_door_id`.
  - State: local, `edge\terraform.tfstate`.

### Folder map (this `infra\` folder)

| Path | What it is |
|---|---|
| `template/` | Microsoft's open-source template, included. Our 3 changes are in `template/OUR-CHANGES.md` |
| `env-example/eu/` | Example tfvars (placeholders) for one region |
| `scripts/deploy.ps1` | Runs one template stack with local Terraform state |
| `edge/` | Our own Terraform for Application Gateways + Front Door + WAF + peering |

## 1. What you need

| Need | Detail |
|---|---|
| Azure subscription | You are **Owner**, or Contributor plus User Access Administrator (the stacks create role assignments). |
| Regional capacity | App Service **WS1** (Logic App), Cosmos DB, APIM v2 (StandardV2) and Foundry quota for the models you deploy (we used `gpt-4.1-mini`) in **each** region. Check before you start; East US failed for us, East US 2 worked. |
| Azure Policy | If your policy blocks public access on Key Vault or storage (ours did), data-plane writes from your laptop fail; the patch handles Key Vault, and state stays local. See the README, section 5. |
| Marketplace | Only for Claude models: a subscription where Marketplace purchases are allowed. |
| Entra permissions | Optional. Application Administrator (or higher) only if you will validate tokens (README 3.6). |

## 2. Install the tools

Windows (PowerShell 7). Skip anything you already have.

```powershell
winget install --id Microsoft.PowerShell -e
winget install --id Microsoft.AzureCLI -e
winget install --id Git.Git -e
winget install --id Hashicorp.Terraform -e      # needs 1.11 or later (the template requires ~> 1.11)
```

Open a **new** PowerShell 7 window, then check:

```powershell
$PSVersionTable.PSVersion     # 7.x
az version                    # 2.67 or later
git --version
terraform version             # 1.11 or later
```

## 3. Get the code

The template is already in this repo (`infra\template`, Microsoft's code at `dabecf2` with our 3 changes made; see `infra\template\OUR-CHANGES.md`). Nothing else to clone.

```powershell
mkdir C:\repos ; cd C:\repos
git clone <this-repo-url> whitecase_repo
cd whitecase_repo
```

## 4. Decide your values

Write these down; you need them in the tfvars files:

- Subscription ID.
- Workload short name (we used `wcgw`; it becomes part of every resource name, so keep it short).
- Regions: EU `swedencentral`, US `eastus2` in our setup.
- Address space per region, at least a `/22`, not overlapping (`10.170.0.0/22` EU, `10.171.0.0/22` US). The regions are peered.
- Your own network? Choose `network_mode` (`greenfield`, `alz_spoke` or `byo`); see README section 4d.
- Publisher name and email for APIM, and a cost-center tag.
- Your Entra object ID (you get it after login, step 6).

## 5. Run PowerShell scripts

`deploy.ps1` is a local script. If your execution policy blocks it:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

## 6. Sign in to Azure (`az login`)

```powershell
az login --tenant <tenant-id-or-domain>
az account set --subscription <subscription-id>
az account show --query "{name:name, id:id, tenant:tenantId}" -o table     # confirm it is the right one

# Your object id (used for secret_writer_principal_ids / secret_reader_principal_ids in platform.tfvars)
az ad signed-in-user show --query id -o tsv
```

Notes:
- If you use Privileged Identity Management, **activate the role before** `az login`, or run `az login` again afterwards so the token picks it up.
- On a machine without a browser, use `az login --use-device-code`.
- Register the resource providers once per subscription (safe to re-run):

```powershell
"Microsoft.ApiManagement","Microsoft.CognitiveServices","Microsoft.Network","Microsoft.Cdn","Microsoft.EventHub",
"Microsoft.DocumentDB","Microsoft.Logic","Microsoft.Web","Microsoft.KeyVault","Microsoft.Storage","Microsoft.Insights",
"Microsoft.OperationalInsights","Microsoft.ManagedIdentity","Microsoft.Authorization" |
  ForEach-Object { az provider register --namespace $_ --wait }
```

## 7. Create the environment folders

One folder per region inside the template clone. Run from the `whitecase_repo` folder:

```powershell
$t = "infra\template\environments"
Copy-Item infra\env-example\eu $t\eu -Recurse
Copy-Item infra\env-example\eu $t\us -Recurse
```

Edit every `<PLACEHOLDER>` in the copied files (search for `<`):

| File | What to set |
|---|---|
| `common.tfvars` | `subscription_id`, `workload`, `environment`, `location`, `network_mode`, tags |
| `network.tfvars` | `address_space` (and the `alz_spoke` block if you use your own VNet) |
| `platform.tfvars` | APIM `publisher_name` and `publisher_email`, Foundry `location` and models, your object ID in `secret_writer_principal_ids` and `secret_reader_principal_ids` |
| `contract-example.tfvars` | Use-case name, `allowed_models`, token limits (copy it for each use case) |

For the **US** folder change: `environment = "us"`, `location = "eastus2"`, `address_space = "10.171.0.0/22"`, and Foundry `location = "eastus2"`.

Check the folder before you run anything:

```powershell
Get-ChildItem $t\eu, $t\us
Select-String -Path $t\eu\*.tfvars, $t\us\*.tfvars -Pattern '<[A-Za-z-]+>'     # should print nothing
```

### 7.1 Every variable you set

Variables not listed here keep the template's defaults. "Must match" means the same value has to appear in more than one file.

**`common.tfvars`** (used by every stack)

| Variable | Example | Meaning |
|---|---|---|
| `workload` | `"wcgw"` | Short name in every resource name. Keep it short. **Must match** `name_prefix` in `edge`. |
| `environment` | `"eu"` / `"us"` | One value per region folder. Part of every resource name. |
| `location` | `"swedencentral"` / `"eastus2"` | Azure region for that folder. |
| `subscription_id` | `"<guid>"` | Target subscription. |
| `network_mode` | `"greenfield"` | `greenfield`, `alz_spoke` or `byo` (README 4d). |
| `tags` | `{ Workload=..., Environment=..., CostCenter=... }` | Applied to everything. |

**`bootstrap.tfvars`**

| Variable | Example | Meaning |
|---|---|---|
| `github` | `null` | `null` for a laptop or runner; set only for GitHub OIDC pipelines. |
| `pipeline_identity_mode` | `"single"` | `single` for sandbox, `pair` (plan and apply identities) for production. |
| `graph_permissions` | `false` | `true` needs Privileged Role Administrator. Leave `false`. |

**`network.tfvars`**

| Variable | Example | Meaning |
|---|---|---|
| `address_space` | `"10.170.0.0/22"` | VNet range, at least `/22`. EU and US must **not overlap** (they are peered). |
| `apim_vnet_mode` | `"integration"` | **Must match** `apim.vnet_mode` in `platform.tfvars`. |
| `subnets_enabled` | `{ logic_app = true, agent = true, ase = false, cicd = false }` | Which optional subnets to create. `logic_app` must be `true` for Workflow Standard hosting. |
| `subnet_prefixes` | (optional) | Override the automatic subnet ranges. |
| `alz_spoke` | (optional) | `{ vended_vnet_id, hub_firewall_ip }`, only for `alz_spoke` mode. |
| `private_dns` | (optional) | Extra DNS links; see README 4d. |

**`platform.tfvars`**

| Variable | Example | Meaning |
|---|---|---|
| `apim.sku` | `"StandardV2"` | v2 tier needed for the Claude token metric. |
| `apim.vnet_mode` | `"integration"` | Outbound through the VNet. **Must match** `apim_vnet_mode`. |
| `apim.private_endpoint` | `true` | Private inbound address. Needed for the Application Gateway to reach APIM. |
| `apim.public_network_access` | `true`, later `false` | `true` for the first apply, `false` on the second (section 11). |
| `apim.publisher_name` / `publisher_email` | your company | Required by APIM. |
| `foundry.instances` | `[{ location = "swedencentral" }]` | One Foundry account per entry. Use `eastus2` for US. |
| `foundry.models` | `[{ name, version, sku, capacity }]` | Models to deploy. Capacity is in thousands of tokens per minute. |
| `usage_pipeline.logic_app.hosting` | `"workflow_standard"` | Needs App Service WS1 quota in the region. |
| `deny_storage_shared_key` | `false` | Logic App Standard needs shared-key storage access. |
| `secret_writer_principal_ids` / `secret_reader_principal_ids` | `{ me = "<your object id>" }` | Who can write and read Key Vault secrets. Get it with `az ad signed-in-user show --query id -o tsv`. |

**`gateway-config.tfvars`**

| Variable | Example | Meaning |
|---|---|---|
| `entra_auth.enabled` | `false` | `true` only after the `identity` stack (README 3.6). Never set `jwt_required`. |
| `features.*` | all `false` | Optional add-ons: PII redaction, content safety, Document Intelligence, MCP sample, API Center onboarding. |

**`llm-backend-onboarding.tfvars`**

| Variable | Example | Meaning |
|---|---|---|
| `inference_api_type` | `"OpenAIV1"` | API shape exposed by the gateway. |
| `features.*` | `false` | `unified_ai_api`, `api_center_onboarding`. |
| `model_aliases` | `[{ name="fast", models=["gpt-4.1-mini"], strategy="priority" }]` | Friendly model names that map to real models. Contracts can allow an alias. |

**One file per use case, for example `contract-example.tfvars`** (`access-contracts` stack)

| Variable | Example | Meaning |
|---|---|---|
| `use_case` | `{ business_unit, use_case_name, environment }` | Names the APIM product `LLM-<BU>-<UseCase>-<ENV>`. |
| `api_name_mapping` | `{ LLM = ["azure-openai-api", "universal-llm-api"] }` | Which APIs the product exposes. Leave as is. |
| `services[].code` | `"LLM"` | Service group; leave as is. |
| `services[].endpoint_secret_name` / `api_key_secret_name` | `"Litigation-Research-KEY"` | Key Vault secret names (only used if Key Vault writing is on). |
| `services[].allowed_models` | `["gpt-4.1-mini", "fast"]` | Models this contract may call. Anything else returns 403. |
| `services[].token_limit` | `{ tokens_per_minute, token_quota, token_quota_period }` | Rate and quota (`Monthly`, etc.). |
| `key_vault` | `{ enabled = false, id = null }` | `false` when you deploy from outside the VNet; read the key from APIM instead. |

**`infra\edge\both.tfvars`**

| Variable | Example | Meaning |
|---|---|---|
| `subscription_id` | `"<guid>"` | Same subscription. |
| `name_prefix` | default `"wcgw"` | **Must match** `workload`. Set it if you changed `workload`. |
| `regions.<key>.location` | `"swedencentral"` | Region of that gateway. |
| `regions.<key>.resource_group` | `"rg-wcgw-eu"` | Resource group created by `bootstrap`. |
| `regions.<key>.vnet_name` | `"vnet-wcgw-eu"` | VNet created by `network`. |
| `regions.<key>.appgw_prefix` | `"10.170.1.0/24"` | A free `/24` **inside that VNet** (not used by another subnet). |
| `regions.<key>.apim_fqdn` | `"<apim-name>.azure-api.net"` | APIM host name from the `platform` output. |
| `allowed_client_cidrs` | `["0.0.0.0/0"]` | Allowed public IPs. Open for testing; firm egress ranges for production. Ranges must not overlap. |

**Values to look up after deploying**

| Value | Where to get it |
|---|---|
| APIM name | `terraform output -state=<template>\environments\<env>\platform.tfstate apim_name` |
| VNet and resource group names | The Azure portal, or `az network vnet list -g rg-<workload>-<env> -o table` |
| Your object ID | `az ad signed-in-user show --query id -o tsv` |
| Contract subscription name | APIM > Subscriptions, or the product name plus `-SUB-01` |

## 8. Deploy the stacks (per region)

Run in this order for `eu`, then for `us` (the two regions are independent and can run at the same time in two windows). Each run does `init`, `plan` and `apply`.

```powershell
$e = 'eu'                  # then repeat everything with 'us'
.\infra\scripts\deploy.ps1 -Env $e -Stack bootstrap                  # resource group, state storage account
.\infra\scripts\deploy.ps1 -Env $e -Stack network                    # VNet, subnets, NSGs, private DNS zones
.\infra\scripts\deploy.ps1 -Env $e -Stack platform                   # APIM, Foundry, Event Hub, Cosmos, Logic App... 30-60 min
.\infra\scripts\deploy.ps1 -Env $e -Stack gateway-config             # APIM APIs, backends, policies
.\infra\scripts\deploy.ps1 -Env $e -Stack llm-backend-onboarding     # model backends, token metrics (our oid fragment)
.\infra\scripts\deploy.ps1 -Env $e -Stack access-contracts -Name contract-example   # one run per use case
```

- To preview without changing anything, add `-PlanOnly`.
- State is **local**: `infra\template\environments\<env>\*.tfstate`. Back it up and never delete it. These files can hold secrets and are git-ignored.
- If a run fails, read the error, fix it and run the same command again; Terraform picks up where it stopped.
- If `platform` fails on quota or capacity, change the region or SKU in the tfvars. A failed region leaves a partial resource group; re-running `platform` in the same environment is safe.

Expected end state per region: resource group `rg-<workload>-<env>` containing an APIM instance, a Foundry account with private endpoint, Application Insights, Key Vault, Event Hub, Cosmos DB and a Logic App.

## 9. Deploy the edge (Application Gateways + Front Door)

```powershell
cd infra\edge
Copy-Item both.tfvars.example both.tfvars
```

Edit `both.tfvars`: subscription ID, and for each region the resource group, VNet name, `appgw_prefix` (a free `/24` in that VNet) and the APIM host name. Get the APIM names:

```powershell
terraform output -state=..\template\environments\eu\platform.tfstate apim_name
terraform output -state=..\template\environments\us\platform.tfstate apim_name
```

Then:

```powershell
terraform init
terraform plan  -var-file=both.tfvars
terraform apply -var-file=both.tfvars          # ~15-25 min
terraform output                               # Front Door endpoint host name
```

- Only one region? Remove the other entry from `regions`.
- `allowed_client_cidrs` is `0.0.0.0/0` for testing. Set it to your firm's egress ranges before go-live (overlapping ranges are rejected by the WAF).
- Front Door needs **10-20 minutes** after apply before a route answers. A generic 404 means "not ready yet".
- If an Application Gateway shows `Stopped`, Front Door returns 504: `az network application-gateway start -g <rg> -n <agw-name>`.

## 10. Test

```powershell
$sub = "<subscription-id>"; $rg = "rg-<workload>-eu"; $apim = "<eu-apim-name>"
$key = (az rest --method post --url "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.ApiManagement/service/$apim/subscriptions/<contract-subscription-name>/listSecrets?api-version=2024-05-01" | ConvertFrom-Json).primaryKey
$fd  = "https://<front-door-endpoint-host>"
'{"messages":[{"role":"user","content":"Say hi"}],"max_tokens":20}' | Set-Content body.json -NoNewline
curl.exe -s -w "`nHTTP %{http_code}`n" -X POST "$fd/eu/openai/deployments/gpt-4.1-mini/chat/completions?api-version=2024-10-21" -H "api-key: $key" -H "Content-Type: application/json" --data-binary "@body.json"
```

| Call | Expected |
|---|---|
| Valid key, model in `allowed_models` | 200 |
| Wrong key | 401 |
| Valid key, model not in `allowed_models` | 403 |
| Same call to the Application Gateway IP directly | No answer (only Front Door can reach it) |
| `/us/...` with a US key | 200 (allow 10 minutes after the first apply) |

Metrics (a few minutes later): Application Insights `appi-apim-<workload>-<env>` > Logs:

```kusto
customMetrics
| where name == "azure.ai_gateway.client.token.usage" or name == "Total Tokens"
| project timestamp, name, value,
          product = tostring(customDimensions.productName),
          model = tostring(customDimensions.deploymentName),
          subscriptionId = tostring(customDimensions.appId),
          oid = tostring(customDimensions.customDimension1)
```

`oid` is `NA` when the caller sent no bearer token.

## 11. Lock it down (last)

1. Set the real `allowed_client_cidrs` in `both.tfvars` and re-apply the edge.
2. In `platform.tfvars` set `public_network_access = false` and re-run the `platform` stack for each region (a second apply; APIM v2 can't be created with public access closed).
3. Re-test through Front Door only. To test APIM directly you must be inside the VNet.

## 12. Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Template code looks different from the docs | `infra\template` is a pinned copy (`dabecf2`) plus 3 changes (`OUR-CHANGES.md`). Don't swap in a newer template without re-applying them. |
| Key Vault `403` during `platform` | Policy closes Key Vault to the public. The patch writes secrets through ARM; confirm the patch is applied. |
| `QuotaExceeded` / capacity error | Different region or SKU; check quota first. |
| Front Door 404 | Route not propagated yet; wait up to 20 minutes. |
| Front Door 403 | WAF IP allow-list; check `allowed_client_cidrs`. |
| Front Door 504 | Application Gateway stopped or unhealthy; start it. |
| 404 from APIM with `api-version` missing | The AppGW rewrite must keep the query string (already in `edge/main.tf`). |
| 401 after failover to the other region | APIM keys are per instance; see README section 4. |

## 13. Tear down

```powershell
cd infra\edge ; terraform destroy -var-file=both.tfvars
az group delete -n rg-<workload>-eu -y --no-wait
az group delete -n rg-<workload>-us -y --no-wait
az group delete -n rg-<workload>-eu-tfstate -y --no-wait     # created by bootstrap
```

Costly while running: 2x APIM StandardV2, Front Door Premium, 2x WAF v2 Application Gateway, Cosmos DB, Event Hub and the Logic App. APIM names stay reserved for a while after deletion (soft delete).

What next: add use cases and users (README sections 4 and 4a), connect Foundry agent landing zones (README 4c).
