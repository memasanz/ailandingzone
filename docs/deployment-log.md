# Deployment log: AI Gateway on Azure (Terraform)

Running log of the deployment of the two-region AI Gateway (APIM Standard v2 in Sweden Central and East US, Foundry in each region, Front Door Premium in front) and of what we found along the way.

- Subscription: `ME-MngEnvMCAP272547-memasanz-1` (`7ee2b43a-eaea-4259-be7b-c8c220bfbcf9`), signed in as `admin@MngEnvMCAP272547.onmicrosoft.com` (Owner).
- Template: `Azure/terraform-ai-gateway-landing-zone`, cloned to `C:\Users\memasanz\repos\terraform-ai-gateway-landing-zone`.
- Environments: `environments\eu` (swedencentral, 10.170.0.0/22) and `environments\us` (eastus, 10.171.0.0/22), workload name `wcgw`.

## Decisions made while preparing

| Decision | Why |
|---|---|
| Base scenario `examples/apim-v2-private-endpoint`, copied twice (`eu`, `us`) | Matches our APIM Standard v2 design; two environments is how the template does two regions |
| Skip the `app-hosting` stack (ASE v3) and use `logic_app.hosting = workflow_standard` | ASE v3 is expensive and takes 2-4 h; the usage pipeline (Event Hub, Logic App, Cosmos) cannot be switched off in `platform`, but it does not need an ASE. It requires `deny_storage_shared_key = false` |
| Turn off PII, content safety, Document Intelligence, MCP sample | Not needed to prove the FinOps path; fewer services to deploy |
| Models: `gpt-4.1-mini` (Standard) and `claude-haiku-4-5` (Anthropic, GlobalStandard) in both regions | Both listed by `az cognitiveservices model list` in swedencentral and eastus |
| Local runs through `scripts\deploy.ps1` instead of `task` | `task` is not installed and the Taskfile assumes bash; same terraform commands, per-env `TF_DATA_DIR` so the two regions can run in parallel |
| Public network access on APIM left on for the first apply | Azure rejects creating a Standard v2 instance with public access closed; it is closed on a second apply |

## Findings

(updated as the deployment proceeds)

### Findings (platform stack, round 1)
- **Claude via template fails:** the template's foundry module cannot set `modelProviderData`. ARM returns `InvalidModelProviderData: ModelProviderData is required for Anthropic model deployments (industry, organizationName, countryCode)`. Fix: remove Claude from `foundry.models` and deploy it outside the template with `az rest` / azapi, supplying modelProviderData.
- **East US capacity (US region):** Cosmos DB account creation failed with `ServiceUnavailable: high demand in East US region`, and App Service `WS1` quota is 0 (Logic App Standard hosting). East US is not usable for this subscription right now; options are to request quota/region access or move the US environment to another US region.
- **Claude cannot be deployed in this subscription:** with `modelProviderData` supplied (API `2025-10-01-preview`; `2025-09-01` ignores the field) ARM fails with `Marketplace Subscription purchase eligibility check failed ... This subscription is internal or sandbox ... Marketplace purchases are disabled`. Claude in Foundry is a Marketplace offer, so it needs a paid, non-sandbox subscription. The Claude `/anthropic` path through APIM is therefore **untested** here; the template's `foundry` module also lacks `modelProviderData`.
- **Key Vault is unreachable from the laptop:** Azure Policy forces `publicNetworkAccess=Disabled` on Key Vault (the setting is reverted silently). Terraform `azurerm_key_vault_secret` is data-plane, so it fails with 403. Fix: patched `modules/apim-telemetry` to create the secrets as `Microsoft.KeyVault/vaults/secrets` via `azapi_resource` (ARM, management plane). A real pipeline should run from a self-hosted runner in the VNet instead.
- **Logic App Standard quota:** `WS1` quota is 0 in East US (and probes in other US regions); Sweden Central worked. East US also lacked Cosmos DB capacity. Retrying the US environment in East US 2 (`environments\us2`).
- **Storage races:** first EU apply hit `StorageAccountOperationInProgress`; re-apply succeeded (idempotent).
- **EU platform deployed:** APIM `apim-wcgw-eu-8075b` (StandardV2, VNet integration + PE), Foundry `aif-wcgw-eu-8075b-0`, Event Hub, Cosmos, Logic App, Key Vault, App Insights.

## Test results — EU (Sweden Central), direct to APIM public endpoint
Two access contracts were deployed with the template's `access-contracts` stack (Key Vault secrets disabled because of the vault policy above): `LLM-Litigation-Research-EU` (`allowed_models = [gpt-4.1-mini, fast]`, token limit 20k TPM / 1M monthly) and `LLM-Marketing-Bot-EU` (`allowed_models = [some-other-model]`).

| Test | Result |
|---|---|
| Valid key, allowed model `gpt-4.1-mini` (`/openai/deployments/.../chat/completions`) | **200**, completion returned; `x-ratelimit-*-tokens` headers present |
| Valid key, model not in the product allow-list | **403** `unauthorized_model_access`, body lists `allowed_models` |
| Invalid key | **401** invalid subscription key |
| Token metric in App Insights (`appi-apim-wcgw-eu`, `customMetrics`) | **Works**: `azure.ai_gateway.client.token.usage` with `total_tokens`/`prompt_tokens`/`completion_tokens` (18/13/…), dimensions `productName`, `appId` (= subscription ID), `deploymentName`, `Backend ID`, `Region` |
| `oid` custom dimension | **Not yet**: the template reserves `customDimension1/2` (currently `NA`); capturing the JWT `oid` needs `entra_auth` plus a policy change (open) |
| Observed | The returned token-limit header showed 10,000 TPM although the contract set 20,000; to verify against the generated product policy |
| Claude `/anthropic` | **Not tested** (no Claude deployment possible, see above) |

### Findings (US region, edge stack)
- **US moved to East US 2:** `environments\us2` (RG `rg-wcgw-us2`, VNet 10.171.0.0/22) deployed end to end (platform, gateway-config, llm-backend-onboarding, both contracts). The abandoned East US resources (`rg-wcgw-us`, `rg-wcgw-us-tfstate`) must be deleted at teardown.
- **Edge stack (`infra/edge`):** per-region Application Gateway WAF_v2 (private path to APIM, NSG allows `AzureFrontDoor.Backend`, `GatewayManager`, `AzureLoadBalancer`), Front Door Premium with a WAF policy, route `/eu/*` with a URL-rewrite rule that strips the region prefix, and an AppGW WAF custom rule that only admits requests carrying the Front Door `X-Azure-FDID`. AppGW backend health to APIM: **Healthy**.
- **Front Door config propagation is slow:** 10-20+ minutes before a new route answers; until then the generic "Page not found" 404 is returned. Plan for it in pipelines (poll, do not assume failure).
- **Do not use `az afd route update`:** it dropped the route's rule-set association, so the `/eu` prefix was no longer stripped and APIM returned 404. Change Front Door only through Terraform.
- **`ip_tags` drift:** Azure adds default `ip_tags` to the AppGW public IP and Terraform wanted to replace it; fixed with `lifecycle { ignore_changes = [ip_tags] }`.
- **Front Door WAF IP allow-list:** overlapping CIDRs are rejected (`0.0.0.0/1 overlaps 68.76.86.92/32`). The 403 "The request is blocked." seen at first came from the Front Door WAF custom rule (client IP not in `allowed_client_cidrs`) and the managed rules; opening the list to `0.0.0.0/0` for testing removed it. Production should use the firm's egress ranges.
- **Application Gateway was found in `Stopped` state** (cause not determined; possibly a subscription policy or automation) and Front Door returned 504 until `az network application-gateway start`. A stopped AppGW is a silent outage: add an alert on AppGW health / Front Door origin health.

### Findings (edge fixes and end-to-end tests)
- **Front Door URL rewrite did not take effect** (rule set attached to the route, config correct, 30+ minutes): APIM kept receiving `/eu/openai/...`. Fix: strip the region prefix at the **Application Gateway** with a rewrite rule (`^/(eu|us)/(.*)$` -> `/{var_uri_path_2}`). This also makes failover work, because a US request that lands on the EU gateway is stripped the same way.
- **AppGW rewrite drops the query string unless it is set explicitly:** APIM returned 404 (missing `api-version`) until the rule set `query_string = "{var_query_string}"`.
- **Terraform azurerm cannot detach a rule set from a Front Door route** (removing `cdn_frontdoor_rule_set_ids` leaves the association; the rule set delete then fails with 400). Detach once with `az afd route update --remove ruleSets`, then `terraform apply`.
- **Second region added** (`both.tfvars`): AppGW + peering + `/us/*` route to `apim-wcgw-us2-f8625` (East US 2). `/us/*` answered 200 after ~6 minutes of Front Door propagation.
- **oid capture works:** `frag-set-llm-usage.xml` now sets `customDimension1` to the bearer token `oid` (else `NA`). With a bearer token the metric row carried `03283c82-...` (the caller's oid); without a token it is `NA`. The claim is only *read* here; it is not validated, so it can be forged. Tokens are meant to stay optional (no `jwt_required`); the plan is to validate a token only when one is sent, using the `identity` stack and `entra_auth`. Not done in this run.
- **Failover verified:** with the US Application Gateway stopped, `/us/...` still got an answer from the EU origin (priority 2). The US subscription key was rejected (401) by the EU APIM because **APIM subscription keys are per instance**. A transparent failover therefore needs either the same key in both APIMs (identical products/subscriptions with the same key values) or, better, Entra JWT auth validated in both. This is a design requirement.
- **Direct access to the Application Gateway is blocked:** the NSG only admits `AzureFrontDoor.Backend` (plus `GatewayManager`/`AzureLoadBalancer`), and the WAF requires the right `X-Azure-FDID`.

## End-to-end test results (Front Door -> Application Gateway -> APIM -> Foundry)
| Test | EU (`/eu`) | US (`/us`, East US 2) |
|---|---|---|
| Valid key, allowed model | 200 | 200 |
| Invalid key | 401 | 401 (direct) |
| Model not in allow-list | 403 | 403 (direct) |
| Direct to AppGW IP, bypassing Front Door | blocked (no response) | n/a |
| Failover (US AppGW stopped) | n/a | served by EU origin (401 only because of per-instance keys) |
| `oid` in App Insights | captured (with bearer token) | not repeated |

## Not tested / open
- **Claude** (`/anthropic`, `llm-emit-token-metric` with the Anthropic format): the subscription is internal/sandbox, Marketplace purchases are disabled.
- **Closing APIM public access** (second apply) and testing through Front Door only; the Front Door WAF IP allow-list is currently open (`0.0.0.0/0`) for testing.
- **Token-limit header discrepancy** (10k observed vs 20k contract) not investigated.
- **Cross-region Foundry private DNS** records and `identity`/`entra_auth` validation of `oid`.
- **Teardown:** `rg-wcgw-eu`, `rg-wcgw-us2`, abandoned `rg-wcgw-us`, and the `-tfstate` resource groups. Costly: 2x APIM StandardV2, Front Door Premium, 2x WAF v2 AppGW, Cosmos, Event Hub, Logic App.
