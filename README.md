# AI Gateway for Foundry Model Usage (FinOps + governance)

Gives every business use case its own key, model allow-list and token limits, and records **who used which model and how many tokens** (per product, per subscription, per caller `oid`) in Application Insights. Traffic goes through Azure Front Door and APIM in two regions (EU and US) in front of private-endpoint Azure AI Foundry accounts.

This repo = the design (`docs/`) + a thin layer on top of the open-source template
[`Azure/terraform-ai-gateway-landing-zone`](https://github.com/Azure/terraform-ai-gateway-landing-zone) (`infra/`).
Everything here was deployed and tested; results and gotchas are in [`docs/deployment-log.md`](docs/deployment-log.md).

![AI Gateway Landing Zone architecture](docs/ai-gateway-landing-zone.png)

*Source: `docs/ai-gateway-landing-zone.drawio` (edit in draw.io, re-export the PNG). Simplified view:*

```
                │            │
        ┌───────▼──┐    ┌────▼─────┐        one VNet per region (peered)
        │ App GW   │    │ App GW   │        WAF v2, only Front Door can reach it
        │ (EU)     │    │ (US)     │        and it strips /eu or /us
        └───────┬──┘    └────┬─────┘
        ┌───────▼──┐    ┌────▼─────┐
        │ APIM v2  │    │ APIM v2  │        keys, allow-list, token limits, token metrics
        └───────┬──┘    └────┬─────┘
   private      │            │      private
   endpoint ┌───▼────┐  ┌────▼───┐  endpoint
            │Foundry │  │Foundry │
            └────────┘  └────────┘
```
Full requirements: `docs/specs/finops-foundry-model-usage.md` and the shareable Word version `docs/AI-Gateway-FinOps-Requirements.docx`.

## 0. Repo map (read this first)

You work with **two folders side by side**: this repo (our docs and additions) and the open-source template it builds on. The full picture, with what runs what, is at the top of [`infra/README.md`](infra/README.md).

```
whitecase_repo\                          THIS repo
├── README.md                            this file: overview, design, how to add users
├── docs\                                spec, diagram, Word doc, deployment log
└── infra\
    ├── README.md                        step-by-step deployment
    ├── template-patches\                our 3 fixes to the template
    ├── env-example\eu\                  example settings to copy
    ├── scripts\deploy.ps1               runs one template stack
    └── edge\                            our Terraform: Front Door + Application Gateways

terraform-ai-gateway-landing-zone\       Microsoft's template (a separate clone, not ours)
├── stacks\                              what you deploy, one folder per step
├── modules\                             building blocks (leave alone)
└── environments\eu, us\                 your settings (copied from env-example)
```

Gateway per region = template stacks, run with `deploy.ps1`. Public entry (Front Door + WAF + Application Gateways) = `infra\edge`, run once with `terraform apply`.

---

## 1. What gets created (per region unless noted)

| Resource | Purpose | Created by |
|---|---|---|
| Resource group, VNet (`10.170.0.0/22` EU, `10.171.0.0/22` US) and subnets (private endpoints, APIM, agents, Logic App) | Network boundary | template `bootstrap`, `network` |
| API Management **StandardV2** (VNet integration + private endpoint) | The gateway: subscription keys, model allow-list, token limits, token metrics | template `platform` |
| Azure AI Foundry account + `gpt-4.1-mini` deployment (private endpoint) | The models | template `platform` |
| Application Insights (3) + Log Analytics | Token metrics (`azure.ai_gateway.client.token.usage`), logs | template `platform` |
| Event Hub, Logic App Standard, Cosmos DB | Optional second usage pipeline (per-request records) | template `platform` |
| Key Vault, storage, private DNS zones | Secrets, Logic App storage, name resolution | template `platform` |
| APIM APIs, policy fragments, model aliases | OpenAI-compatible API, `fast` alias, usage metric policy | template `gateway-config`, `llm-backend-onboarding` |
| One APIM product + subscription **per use case** ("access contract") | Key, allowed models, token quota | template `access-contracts` |
| Application Gateway **WAF v2**, NSG, static public IP, WAF policy | Only Front Door can reach APIM; strips the `/eu`/`/us` prefix | `infra/edge` |
| Front Door **Premium** + WAF policy (**global, one**) | Public entry point, `/eu/*` and `/us/*` routes, priority-based failover | `infra/edge` |
| VNet peering EU <-> US | Cross-region connectivity | `infra/edge` |

Most expensive pieces: 2x APIM StandardV2, Front Door Premium, 2x App Gateway WAF v2, Cosmos DB, Event Hub, Logic App.

## 2. Prerequisites

- Azure subscription where you are **Owner** (or Contributor + User Access Administrator) and that is allowed to create the services above. Needed regional capacity/quota: App Service **WS1** (Logic App), Cosmos DB, APIM v2, and Foundry quota for `gpt-4.1-mini` in each region.
- Tools: Azure CLI, Terraform ~> 1.11 (the template requires it), PowerShell 7, Git. (`az login` and `az account set -s <subscription>` first.)
- Optional, for oid validation: an account that can create Entra app registrations (Application Administrator / Global Administrator).
- For **Claude** models: a non-sandbox subscription with Marketplace purchases allowed (see section 6).

Regions: the repo is set up for EU = `swedencentral`, US = `eastus2`. East US failed for us on Cosmos DB and WS1 capacity, so check capacity in your regions first, and change the `location` values in the tfvars if needed.

## 3. Deploy

```powershell
# 3.1 Get the template and apply our fixes (see section 5)
git clone https://github.com/Azure/terraform-ai-gateway-landing-zone.git
cd terraform-ai-gateway-landing-zone
git checkout dabecf2                                   # the version we tested
git apply --ignore-whitespace ..\whitecase_repo\infra\template-patches\ai-gateway-landing-zone.patch
cd ..\whitecase_repo

# 3.2 Create the environment folders (one per region) from the examples
$t = "..\terraform-ai-gateway-landing-zone\environments"
Copy-Item infra\env-example\eu $t\eu -Recurse
Copy-Item infra\env-example\eu $t\us -Recurse
# Edit the tfvars: subscription_id, your object id, publisher email, tags.
# In .\us: environment="us", location="eastus2", address_space="10.171.0.0/22", Foundry location="eastus2".
```

Then run the stacks **in this order**, for `eu` and for `us` (the regions are independent and can run in parallel):

```powershell
$env_ = 'eu'      # repeat with 'us'
.\infra\scripts\deploy.ps1 -Env $env_ -Stack bootstrap
.\infra\scripts\deploy.ps1 -Env $env_ -Stack network
.\infra\scripts\deploy.ps1 -Env $env_ -Stack platform                 # ~30-60 min (APIM, Cosmos, Logic App)
.\infra\scripts\deploy.ps1 -Env $env_ -Stack gateway-config
.\infra\scripts\deploy.ps1 -Env $env_ -Stack llm-backend-onboarding
.\infra\scripts\deploy.ps1 -Env $env_ -Stack access-contracts -Name contract-example   # one run per use case
```

`deploy.ps1` keeps Terraform state **locally** in `environments\<env>\*.tfstate` (back these files up, never delete them). If you can reach a private state storage account (self-hosted runner inside the VNet), use the template's own pipeline/remote backend instead.

### 3.3 Edge: Application Gateways + Front Door
```powershell
cd infra\edge
Copy-Item both.tfvars.example both.tfvars       # fill in subscription id and the two APIM names
# APIM names:  terraform output -state=..\..\..\terraform-ai-gateway-landing-zone\environments\eu\platform.tfstate apim_name
terraform init
terraform apply -var-file=both.tfvars
```
Front Door takes **10-20 minutes** to start answering on a new route (generic 404 until then). `allowed_client_cidrs` is `0.0.0.0/0` for testing; set it to the firm's egress ranges (overlapping ranges are rejected).
If you only want one region, remove the other entry from `regions`.

### 3.4 Get a key and test
```powershell
$sub = "<subscription-id>"; $rg = "rg-wcgw-eu"; $apim = "<eu-apim-name>"
$key = (az rest --method post --url "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.ApiManagement/service/$apim/subscriptions/LLM-Litigation-Research-EU-SUB-01/listSecrets?api-version=2024-05-01" | ConvertFrom-Json).primaryKey
$fd  = "https://<front-door-endpoint>.azurefd.net"        # terraform output / portal
'{"messages":[{"role":"user","content":"Say hi"}],"max_tokens":20}' | Set-Content body.json -NoNewline
curl.exe -s -X POST "$fd/eu/openai/deployments/gpt-4.1-mini/chat/completions?api-version=2024-10-21" -H "api-key: $key" -H "Content-Type: application/json" --data-binary "@body.json"
```
Expected: valid key + allowed model = **200**; wrong key = **401**; model not in the contract's `allowed_models` = **403**.

Token metrics (a few minutes of delay): Application Insights `appi-apim-<workload>-<env>` -> Logs:
```kusto
customMetrics
| where name == "azure.ai_gateway.client.token.usage" or name == "Total Tokens"
| project timestamp, name, value,
          product = tostring(customDimensions.productName),
          model = tostring(customDimensions.deploymentName),
          subscriptionId = tostring(customDimensions.appId),
          oid = tostring(customDimensions.customDimension1)
```

### 3.5 Make APIM private (do this last)
In `platform.tfvars` set `public_network_access = false` and re-run the `platform` stack (APIM v2 cannot be *created* with public access closed, so it is a second apply). Then re-test through Front Door only; run the tests from inside the VNet if you need to call APIM directly.

### 3.6 (Optional) Trust the `oid`
The gateway records the caller's `oid` when a bearer token is sent, and records `NA` when it is not. Tokens are **optional**: do not set `jwt_required`, which would reject every caller without one. Today the token is only *read*, not validated, so the `oid` can be forged.

Planned (not implemented yet): validate the token only when one is present. A valid token gives a trusted `oid`; an invalid token is rejected with 401 (or recorded as `NA`, to be decided). This needs the template `identity` stack (creates the Entra app) and `entra_auth.enabled = true` in `gateway-config.tfvars`.

## 4. Adding a use case
Copy `contract-example.tfvars`, change `use_case`, `allowed_models`, `token_limit`, and run `access-contracts -Name <file>`. Each contract becomes an APIM product `LLM-<BU>-<UseCase>-<ENV>` with its own key; token metrics carry the product name, so cost can be charged back per use case.
**Failover note:** APIM keys are per instance. Create the same contract in both regions so the caller has a key that works in both (not tested here), or use Entra JWT, which is validated the same way in both; otherwise failover returns 401.

## 4a. Adding a new user or app

A "user" is a consumer of the gateway. Access is granted per **contract** (an APIM product with its own key), not per person. The steps are the same for everyone; what differs is the limits and whether a token is sent.

**Internal user or app (inside the firm)**
1. Create a contract as in section 4 (business unit, use case, `allowed_models`, `token_limit`), once per region (`eu` and `us`).
2. Read the key (section 3.4) and give it to the owner through your secret store. Never email it.
3. The caller sends `api-key: <key>` to `https://<front-door>/<eu|us>/openai/deployments/<model>/chat/completions?api-version=2024-10-21`.
4. To get per-person chargeback, the caller also sends `Authorization: Bearer <Entra token>`. The gateway records the token's `oid` next to the tokens used. No token means `oid = NA`; it never blocks the call. (The `oid` is not validated yet, see 3.6.)

**External user or party (client, partner, vendor)**
1. Create a **separate contract per external party**, never a shared one, so their usage, limits and key are isolated and can be revoked on their own.
2. Use tighter settings: a short `allowed_models` list, a low `tokens_per_minute` and a monthly `token_quota`.
3. They use the same Front Door URL and key. They have no Entra identity in your tenant, so there is no `oid`; chargeback is by product name and subscription id.
4. Restrict where they can call from. `allowed_client_cidrs` in the edge stack is global (it applies to everyone), so it cannot be used per party. A per-contract IP filter would need an `ip-filter` rule in that contract's `policy_xml`; this is not built yet.
5. Share the key through a secure channel, set an expiry/rotation date, and track it in your own register.

**Rotate or revoke (both)**
- Revoke: delete the contract's subscription in APIM (portal: APIM -> Subscriptions), or remove the contract from Terraform and apply.
- Rotate: regenerate the key in APIM (Subscriptions -> Regenerate primary/secondary key), hand over the new one, then regenerate the old one.
- Do the same in **both** regions.

## 4b. Identity and network posture

- **Callers to APIM:** subscription key (per contract). A bearer token is optional and only used to record the `oid`.
- **APIM to Foundry:** APIM's **user-assigned managed identity**, which has "Cognitive Services User" on the Foundry account. No Foundry keys exist: the account has local (key) auth **disabled** and public network access **disabled** (verified on the EU account). Foundry is reachable only through its private endpoint.
- **Internet to APIM:** only through Front Door -> Application Gateway (WAF). APIM's own public endpoint stays open until step 3.5.

## 4c. Connecting a Foundry agent landing zone to this gateway

Our gateway serves models from its own Foundry account. Teams that run agents in their **own** Foundry project (their agent landing zone) have two ways to tie it to a gateway:

| | **Option A: connect their project to our gateway (BYOM)** | **Option B: Foundry's built-in AI Gateway** |
|---|---|---|
| What it is | A *model connection* in their Foundry project of type **Azure API Management**, pointing at our APIM (or Front Door URL). | Foundry attaches an APIM instance **to the Foundry resource**; all projects in that resource route through it, each with its own TPM and quota. |
| Who owns the gateway | Us (central). One gateway, many landing zones. | Each Foundry resource gets its own APIM, in the same tenant and subscription, v2 tier. |
| Governance | Our policies: contracts, model allow-list, token limits, `oid` metrics, FinOps in one place. | Foundry-managed limits per project; metrics are per Foundry resource. |
| Fits White & Case? | **Yes, this is the model this repo is built for.** | Only for a team that wants its own isolated gateway. Does not give central FinOps by itself. |

Use **Option A** for central FinOps. The steps below are for Option A. For Option B, follow [Configure AI Gateway in your Foundry resources](https://learn.microsoft.com/en-us/azure/foundry/configuration/enable-ai-api-management-gateway-portal) in the landing zone's own subscription, and (if you still want central reporting) send that APIM's logs to the shared Log Analytics workspace.

Option A uses Foundry Agent Service's **bring your own model (BYOM)** feature. Agent calls then pass through our token limits, model allow-list and usage metrics.

**Steps for each landing zone (Option A)**

1. **Create a contract** for the landing zone (section 4a), one per region used. Give it its own `allowed_models` and token limit. Copy the subscription key.
2. **Pick the base URL.** Enter only the base path; Foundry appends the route (see the base-URL table in the Learn article).
   - Deployment-style (what we tested): `https://<front-door-or-apim-host>/<region>/openai`, and turn on **Include deployment name in URL path**. Set **API version** (for example `2024-10-21`).
   - OpenAI v1 style: a base URL ending in `/openai/v1`. Only use this if our APIM exposes that route; we have not tested it.
3. **In the Foundry portal** (project or resource): **Connections > Add connection > Model > Azure API Management**.
   - Base URL: from step 2. If the gateway is not in their subscription, check whether the wizard allows a free-form URL; otherwise use the "Supported endpoint" source.
   - Authentication: **API key**, with the header name our APIM expects for the subscription key and the value scheme `{api_key}`. Confirm the header against our contract (we use APIM's subscription key header).
   - Models: add each allowed model as a static entry (**Name** = our deployment/alias name, for example `gpt-4.1-mini`).
   - Scope: project, or resource scope assigned to the intended projects.
4. **Use it from an agent.** The model name is `<connection-name>/<model-name>`, for example `wc-gateway/gpt-4.1-mini`. Create a prompt agent with `AIProjectClient.agents.create_version(...)` and that model name.
5. **Verify** in our App Insights: the agent's calls appear under the landing zone's contract (`azure.ai_gateway.client.token.usage`, dimension `Subscription`). A 403 means the model is not in the contract's allow-list; a 401 means a wrong key or header.

**Things to check before hand-over**

- **Network:** Agent Service must be able to reach the gateway URL. The Front Door URL works from the internet. If the landing zone is VNet-injected or the gateway's public access is closed (step 3.5), add routing or private DNS to the gateway's private endpoint first.
- **Identity:** API key is the tested path. Foundry also supports **Managed identity** to APIM, which needs a `validate-azure-ad-token` policy on our APIM (see the Learn article). We have not built that, and we would lose the per-contract key mapping unless the policy maps the identity to a contract.
- **Not tested:** nothing in this section has been run against a real Foundry agent. Responses-API routing, streaming through Agent Service and non-OpenAI models (Anthropic uses the Messages route) are unverified here.
- **BYOM terms:** Microsoft treats models behind a BYOM connection as bring-your-own for support and responsible-AI purposes; see the note at the top of the Learn article.
- **Option B limits:** Foundry's built-in AI Gateway requires the APIM to be a v2 tier in the same tenant and subscription as the Foundry resource, so it cannot reuse our shared gateway.

**References**

- [Bring your own model to Foundry Agent Service (APIM, AI Gateway, other gateways)](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/ai-gateway)
- [Configure AI Gateway in your Foundry resources](https://learn.microsoft.com/en-us/azure/foundry/configuration/enable-ai-api-management-gateway-portal)
- [Azure AI Gateway CLI (`az aigateway`)](https://learn.microsoft.com/en-us/azure/ai-gateway/get-started-cli)
- [validate-azure-ad-token policy (APIM)](https://learn.microsoft.com/en-us/azure/api-management/validate-azure-ad-token-policy)
- [AI gateway in Azure API Management](https://learn.microsoft.com/en-us/azure/api-management/genai-gateway-capabilities)
- [Azure AI Gateway Landing Zone template used here](https://github.com/Azure/terraform-ai-gateway-landing-zone)

## 4d. Your own network and DNS (greenfield, ALZ spoke, bring your own)

**What we deployed:** `network_mode = "greenfield"`. The template's `network` stack created one VNet per region (`10.170.0.0/22` EU, `10.171.0.0/22` US), the subnets and NSGs, and the **private DNS zones** (linked to that VNet). Later stacks find them by name. We did **not** test `alz_spoke` or `byo`; the notes below come from the template's variables and are untested here.

The mode is set once in `common.tfvars`:

| `network_mode` | Who creates the VNet and DNS | What you do |
|---|---|---|
| `greenfield` (tested) | The `network` stack creates the VNet, subnets, NSGs and private DNS zones. | Choose a non-overlapping `address_space` (at least `/22`; the regions are peered, so EU and US must differ). |
| `alz_spoke` (not tested) | Subscription vending gives you a VNet; the hub owns the private DNS zones. The `network` stack only adds subnets and NSGs (and a route table via the hub firewall's IP). | In `network.tfvars` set `alz_spoke = { vended_vnet_id, hub_firewall_ip }` and `address_space` (the range allocated to the workload). Run `network`, then print `platform_network` and paste it into `platform.tfvars` as `network`. |
| `byo` (not tested) | You create everything. There is no network stack. | Run no `network` stack. Put the IDs in `platform.tfvars` under `network`. |

**IDs to supply for `alz_spoke` / `byo`** (`network` object in `platform.tfvars`):
- `subnet_ids.pe`: private endpoint subnet (always needed).
- `subnet_ids.apim`: APIM subnet (any `apim.vnet_mode` other than `none`).
- `subnet_ids.logic_app`: Logic App subnet (Workflow Standard hosting).
- `subnet_ids.agent`: Foundry agent subnet (only if Foundry network injection is on).
- `private_dns_zone_ids`: map of logical zone name to the hub's private DNS zone ID.
- `dns_zone_groups_managed_by_policy = true`: set this if Azure Policy (ALZ "Deploy-Private-DNS-Zones") creates the DNS records for private endpoints, so Terraform doesn't create them too.

**Subnet sizing** (from the template): APIM subnet at least `/27` (`/24` recommended for v2), private endpoint `/26`, Logic App `/26`, agent `/24`. Subnets are carved from `address_space` unless you set `subnet_prefixes`. Keep `apim_vnet_mode` in `network.tfvars` the same as `apim.vnet_mode` in `platform.tfvars` (we used `integration`).

**DNS in our deployment**
- Private endpoints for APIM, Foundry, Key Vault, Cosmos DB, Event Hub and storage register in private DNS zones linked to the gateway VNet, so APIM resolves them to private addresses.
- Other VNets (a runner or jump box) can be linked with `private_dns.extra_vnet_link_ids` in `network.tfvars`.
- On-premises or hub clients need conditional forwarding to a DNS resolver in Azure (an Azure DNS Private Resolver inbound endpoint). `168.63.129.16` is not reachable from outside the VNet.
- **Cross-region:** the EU and US VNets are peered by `infra/edge`, but each region only resolves its own Foundry private endpoint. Cross-region model fallback would need the other region's zones linked too (not done).

**Edge stack with your own network:** `infra/edge` looks up each region's existing VNet by `resource_group` and `vnet_name` (see `both.tfvars.example`) and adds the Application Gateway subnet (`appgw_prefix`), the NSG and the peering. Give it a free `/24` in the existing VNet, and make sure the peering doesn't clash with your hub design (for example, if the hub already peers every spoke).

## 5. What we changed vs the template

| Change | Where | Why |
|---|---|---|
| Key Vault secrets via ARM (`azapi_resource`) instead of `azurerm_key_vault_secret` | `modules/apim-telemetry` (in the patch) | Azure Policy forces Key Vault public access off, so data-plane writes from outside the VNet fail with 403. ARM writes work. |
| `oid` recorded in `customDimension1` | `stacks/llm-backend-onboarding/fragments/frag-set-llm-usage.xml` (in the patch) | FinOps per user. Template left it as `NA`. |
| Access contracts with `key_vault.enabled = false` | `infra/env-example/*/contract-example.tfvars` | `modules/access-contract` still uses data-plane secrets. |
| Local state | `infra/scripts/deploy.ps1` | Policy also closes the state storage account. |
| Application Gateway + Front Door + WAF + peering | `infra/edge` (new) | Template has no edge. The Application Gateway NSG only admits Front Door, and the WAF requires this profile's `X-Azure-FDID`. |
| Region prefix stripping in the Application Gateway | `infra/edge/main.tf` (rewrite rule, keeps the query string) | Front Door's URL-rewrite did not take effect for us. |

## 6. Known limits and gotchas

- **Claude in Foundry** could not be deployed: our subscription is internal/sandbox, so Marketplace purchases are blocked. It needs `modelProviderData` (industry, organizationName, countryCode) and API `2025-10-01-preview`, which the template's `foundry` module does not set yet. The Claude (`/anthropic`) path and its token metric are untested.
- Public access of APIM is open until step 3.5; cross-region Foundry private DNS is not set up (only needed for cross-region model fallback).
- Front Door config propagation is slow; a stopped Application Gateway returns 504 (alert on origin health).
- Do not use `az afd route update`; it dropped the route's rule sets. Change Front Door through Terraform. To remove a rule set from a route, `az afd route update --remove ruleSets` first.
- Token-limit header showed 10k while the contract said 20k: not investigated.
- The recorded `oid` is not validated yet, so it can be forged; implement the validation in section 3.6 before using it for chargeback.

## 7. Tear down
Costs run continuously. Delete in this order:
```powershell
cd infra\edge; terraform destroy -var-file=both.tfvars
az group delete -n rg-wcgw-eu -y --no-wait ; az group delete -n rg-wcgw-us2 -y --no-wait
az group delete -n rg-wcgw-eu-tfstate -y --no-wait    # created by bootstrap
```
