# Spec: FinOps for Foundry Model Usage via Azure API Management

Status: Draft
Owner: TBD

## 0. Platform decision: API Management Standard v2 in two regions

We compared the three gateway options against our requirements (Claude in scope, token metrics, private network, EU and US regions).

| Requirement | APIM classic Premium | APIM v2 tiers | Azure AI Gateway (GA Nov 2026) |
|---|---|---|---|
| Token metric for Claude (Anthropic Messages API) | No (policy supports v2 tiers only) | Yes | Yes (per the announcement) |
| Token metric for OpenAI-style APIs | Yes | Yes | Yes |
| Multi-region from one instance | Yes | No (deploy one instance per region) | Not documented |
| Private inbound (private endpoint) | GA | GA (Standard v2 and Premium v2) | Preview, requires approval |
| Private outbound to Foundry private endpoints | GA | GA (VNet integration) | Preview |
| Custom policies (oid capture, product checks, ip-filter, routing) | Yes | Yes | Not confirmed |
| Sweden Central and East US available | Yes | Yes | Yes |

- Because of this, we are going with **API Management Standard v2 in two regions**, each behind an **Application Gateway (WAF)**, with a global **Azure Front Door Premium** in front of both: one APIM instance in Sweden Central (EU) and one in East US (US).
- Standard v2 is the lowest tier with token metrics for Claude, a GA inbound private endpoint, and GA outbound VNet integration. Premium v2 adds full VNet injection and can replace it if we need that.
- Multi-region is delivered as two independent instances, not one multi-region instance. Each caller uses the instance for its region. Cross-region failover to the other region's Foundry resource is still allowed (4.5.2).
- Two instances means two sets of products, keys, policies and limit counters. Keep them in source control and deploy both from one pipeline. Report across both by joining the logs in one Log Analytics workspace.
- Azure AI Gateway is not chosen because its private networking is still in preview and multi-region is not documented. Revisit when those are GA.
- Sources: Microsoft Learn (llm-emit-token-metric policy, API Management v2 tiers, reliability) and the Azure AI Gateway announcement and docs (Nov 2026).

## 1. Goal

Attribute Azure AI Foundry model usage (tokens and estimated cost) to the calling user, app, team and model so we can do chargeback and showback and enforce budgets.

## 2. Why APIM

Foundry and Azure OpenAI emit native metrics per deployment (`ProcessedPromptTokens`, `GeneratedTokens`). These do not identify the caller. When APIM fronts Foundry and calls it with its managed identity, Foundry sees only the APIM identity. Attribution therefore has to happen in APIM.

## 3. Architecture

```
Client (Entra OAuth token)
  -> APIM (validate token, extract claims, emit metrics, enforce limits)
     -> Foundry / Azure OpenAI (APIM managed identity)

APIM -> Application Insights  (custom token metrics, dimensions)
APIM -> Log Analytics         (ApiManagementGatewayLogs, ApiManagementGatewayLlmLog)
Log Analytics + price table + user lookup -> Workbook / Grafana (cost views)
Azure Cost Management -> reconciliation of Foundry resource total
```

### 3.1 Centralized model governance topology

Model access is centralized: all callers go through APIM, and APIM routes to a small, fixed set of model-specific Foundry resources (2 total).

| Region group | Resource | Purpose |
|---|---|---|
| EU | Foundry resource in Sweden Central | EU data residency |
| US | Foundry resource in East US | US workloads |

```
APIM (Sweden Central)
 ├─ backend: eu  (Foundry, Sweden Central)
 └─ backend: us  (Foundry, East US)
```

With two resources, each region's backend can fail over to the other (see 4.5.2). Add a second resource per region (and a backend pool) if in-region capacity or resilience requires it.

## 4. Requirements

### 4.1 Token metrics (aggregate)
- Add `llm-emit-token-metric` (or `azure-openai-emit-token-metric`) to the inbound policy.
- Dimensions: User (`oid`), App (`azp`), API ID, Model, Team/Department.
- Link an Application Insights logger to APIM and enable custom metrics with dimensions.
- Limit: up to 5 custom dimensions per policy. Watch cardinality; do not use user-level dimensions if series count becomes a problem.
- Claude models are in scope. The Anthropic Messages API is supported by `llm-emit-token-metric` in API Management v2 tiers (not classic), which is one reason for choosing Standard v2 (section 0). Test the metric and `llm-token-limit` against `/anthropic/v1/messages` before go-live. Keep the gateway logs as the authoritative source for chargeback, because custom metrics in Azure Monitor are a preview feature.

### 4.2 Gateway logs (per-request detail)
- Enable APIM diagnostic settings to Log Analytics, including `ApiManagementGatewayLogs` and `ApiManagementGatewayLlmLog` (model, prompt tokens, completion tokens).
- **Request/response (prompt and completion) body logging is disabled.** Client confidentiality requires that no prompt or completion content is stored. Required settings:
  - APIM diagnostic settings (Application Insights and Azure Monitor loggers): set "Number of payload bytes to log" for frontend and backend request and response to 0, and do not configure body capture.
  - `ApiManagementGatewayLlmLog`: do not enable "Log prompts" / "Log completions" (message logging); log token counts and model only.
  - Do not use `trace`, `log-to-eventhub` or `send-request` policies that write bodies; do not add body-reading expressions to emitted dimensions.
  - Foundry side: leave Azure OpenAI/Foundry prompt and completion logging (for example tracing content recording, stored completions, abuse-monitoring human review exemptions) off, and verify with Azure Policy.
  - Verify with a test: send a request with a marker string and confirm it does not appear in Log Analytics or Application Insights.
- Join on `CorrelationId` to get caller, subscription and latency.
- Per-user chargeback is done from logs, not metrics.

### 4.3 Identity capture (OAuth / Entra ID)
- Validate the token with `validate-azure-ad-token` (or `validate-jwt` for non-Entra).
- Extract claims into variables: `oid`, `azp`/`appid`, optionally `tid`, `department`, app roles.
- Log the `oid`, not `preferred_username`/`upn` (PII).
- Token types:
  - Delegated (user): `oid` = user Object ID, `azp` = client app.
  - App-only (client credentials): `oid` = service principal; bill the app by `azp`/`appid`.
- For multi-tenant or guest users use `tid` + `oid`.
- Group/department rollup: prefer app roles, a custom claim, or a Graph lookup. The `groups` claim is capped at 200 groups per token.
- Confirm tokens include `oid` (decode at jwt.ms).

### 4.3.1 Internal and external callers on APIM

One APIM instance serves both caller populations and routes to the governed Foundry resources and toolboxes (4.5.2, 4.6). The policy decides per request how the caller is identified:

| | Internal callers | External callers |
|---|---|---|
| Who | Employees, internal apps | External users/clients without an Entra ID |
| Caller auth | Entra OAuth (`Authorization: Bearer` JWT) | APIM subscription key (`Ocp-Apim-Subscription-Key`) |
| Attribution key | `oid` / `azp` (4.3) | APIM subscription ID (`context.Subscription.Id`), plus product |
| Chargeback unit | User, app, department | External client/engagement: one subscription per client (or per client app) |

Policy logic (see 4.5.1):
1. If a Bearer token is present, validate it (`validate-azure-ad-token`) and use `oid`/`azp`. An invalid token is rejected; it does not fall back to a key.
2. Otherwise, require a valid APIM subscription and use its ID.
3. Otherwise, return 401.

Because JWT callers have no key, set `subscription-required="false"` on the APIs and MCP servers and enforce the key check in policy. APIM still resolves `context.Subscription` when a key is sent.

Set a `callerType` variable (`user` or `subscription`) and emit it as a dimension and log field so the two populations can be reported and charged back separately. Internal-only models, toolboxes or routes (for example an EU/US mapping based on a token claim) must reject `callerType = subscription` explicitly.

External-specific requirements:
- Issue one APIM subscription (key) per external client or engagement, grouped into products that define allowed APIs, models, toolboxes and quotas. Do not share keys across clients, or attribution is lost.
- Emit `CallerType`, `Caller` (subscription ID for key callers) and `App` (product for key callers) as dimensions (the 5-dimension limit still applies); log them with each request.
- Apply `llm-token-limit` and `rate-limit-by-key` keyed on the subscription ID.
- Key hygiene: rotate keys on a schedule, support primary/secondary keys for rotation, store them in Key Vault, and add IP restrictions or private connectivity where possible.
- Map subscription ID to client/matter/cost center through a lookup table (analogous to the `oid` user lookup).
- Consider a stronger identity option later (Entra External ID / B2B) if per-end-user attribution is required for external callers; until then attribution is per client, not per person.

### 4.3.2 Products and subscription access tiers

Products define what a key can reach; subscriptions (keys) are issued individually and scoped to a product.

| Product (example) | Audience | Includes | Limits |
|---|---|---|---|
| `Internal-Standard` | Employees/apps (JWT; optional key) | All approved models and toolboxes | Per-user token limit |
| `External-Limited` | External clients | One approved model, no internal toolboxes | Low token quota |
| `External-Premium` | External clients | More models, selected toolboxes | Higher quota |

- Create one subscription per client/engagement under the appropriate product. A client can hold subscriptions to more than one product, each with its own key.
- Restrict product visibility by group in the developer portal and require admin approval for external products.
- Product-level quotas and policies (token limits, allowed models) apply to that product's subscriptions.

**Enforcement when `subscription-required="false"`:** the APIs and MCP servers allow JWT callers without a key (4.3.1), so APIM does not by itself guarantee that a key caller is limited to its product. The policy must enforce it:
- In the key branch, require `context.Subscription != null` and `context.Product != null`; otherwise return 401/403.
- Check the product explicitly, for example that `context.Product.Id` is in the allow-list for the requested API/model, and return 403 if not.
- Reject `callerType = subscription` on internal-only APIs, models and toolboxes.
- Log `Product` with every request so misconfiguration is visible in reporting.
- Add negative tests: a key from `External-Limited` calling an `Internal-Standard`-only API/model must return 401/403. Behavior when a valid key is sent to an API outside its product scope is not confirmed here; verify it on the actual instance rather than assuming.

**Per-product model allow-list (decided approach).** A product scopes APIs, not model deployments, and APIM has no "allowed models" field. The allow-list is therefore enforced in policy:
- The product-level policy sets a variable with that product's allowed models (the product policy runs first, through `<base />` ordering; verify on the instance):

  ```xml
  <!-- Product policy: External-Limited -->
  <inbound>
    <base />
    <set-variable name="allowed-models" value="gpt-4o-mini" />
  </inbound>
  ```

- A shared API-level policy reads the requested model and denies by default. The model comes from the URL path for deployment-style Azure OpenAI calls, or from the body `model` field for Chat Completions, Responses and Anthropic Messages calls. Body reads need `preserveContent: true` so the request can still be forwarded:

  ```xml
  <set-variable name="model" value="@{
      var fromPath = context.Request.MatchedParameters.GetValueOrDefault("deployment-id", "");
      if (fromPath != "") { return fromPath; }
      var body = context.Request.Body.As<JObject>(preserveContent: true);
      return (string)body?["model"] ?? "";
  }" />
  <choose>
    <when condition="@{
        var model = (string)context.Variables["model"];
        var allowed = ((string)context.Variables["allowed-models"] ?? "").Split(',');
        return model == "" || !allowed.Contains(model);
    }">
      <return-response>
        <set-status code="403" reason="Model not allowed for this product" />
      </return-response>
    </when>
  </choose>
  ```

- Alternative: one named value holding JSON keyed by product ID, looked up with `context.Product.Id`. This keeps all lists in one place but is limited to 4096 characters per named value.
- For a few high-risk or expensive models (for example Claude), also publish them as their own API and include that API only in the products that may use it. Then an unlisted product cannot reach the model at all.
- Internal Entra callers get the same check, driven by app role instead of product.
- Not yet tested against each API shape (path vs body); add negative tests for each.

**Enforcement split: APIM policy vs Azure Policy.**
- APIM policy (this section) decides at runtime which model a caller may use.
- Azure Policy governs resource configuration only and cannot block runtime model calls. Use it so APIM cannot be bypassed: Foundry public network access and key auth disabled, approved deployments audited, private DNS records deployed (DeployIfNotExists).
- Both regions' APIM instances are deployed from the same pipeline with identical policies and lists.

### 4.4 Budgets and enforcement
- Decided: budgets are **soft alerts**. Cost budgets do not block requests; they notify owners (Azure Monitor alerts on estimated cost per caller, product and model against thresholds such as 50/80/100%).
- Technical protection still applies: `llm-token-limit` with `counter-key` set to the user `oid` (or subscription/app) for TPM limits, to stop one consumer exhausting regional quota. Return 429 on breach; track 429 counts.

### 4.5 Cost calculation
- Maintain a price table (model, input price per 1K tokens, output price per 1K tokens, effective date) in Log Analytics or a workbook parameter.
- Estimated cost = prompt tokens x input price + completion tokens x output price.
- Maintain a user lookup table (`oid`, name, department, cost center), exported from Microsoft Graph, joined at query time so telemetry holds no names.
- Reconcile monthly against Azure Cost Management for the Foundry resource.

### 4.5.1 Reference policy

```xml
<inbound>
  <choose>
    <!-- Internal: Entra OAuth token -->
    <when condition="@(context.Request.Headers.GetValueOrDefault("Authorization","").StartsWith("Bearer "))">
      <validate-azure-ad-token tenant-id="{{tenant-id}}" output-token-variable-name="jwt">
        <client-application-ids>
          <application-id>{{client-app-id}}</application-id>
        </client-application-ids>
      </validate-azure-ad-token>
      <set-variable name="callerType" value="user" />
      <set-variable name="callerId" value="@(((Jwt)context.Variables["jwt"]).Claims.GetValueOrDefault("oid","unknown"))" />
      <set-variable name="appId" value="@(((Jwt)context.Variables["jwt"]).Claims.GetValueOrDefault("azp","unknown"))" />
    </when>
    <!-- External: APIM subscription key -->
    <when condition="@(context.Subscription != null && context.Product != null)">
      <set-variable name="callerType" value="subscription" />
      <set-variable name="callerId" value="@(context.Subscription.Id)" />
      <set-variable name="appId" value="@(context.Product.Id)" />
      <!-- Product allow-list check goes here; return 403 if context.Product.Id is not permitted for this API/model -->
    </when>
    <otherwise>
      <return-response>
        <set-status code="401" reason="Unauthorized" />
        <set-body>A valid Entra token or subscription key is required.</set-body>
      </return-response>
    </otherwise>
  </choose>
  <llm-token-limit counter-key="@((string)context.Variables["callerId"])" tokens-per-minute="10000" estimate-prompt-tokens="true" />
  <llm-emit-token-metric namespace="FinOps">
    <dimension name="CallerType" value="@((string)context.Variables["callerType"])" />
    <dimension name="Caller" value="@((string)context.Variables["callerId"])" />
    <dimension name="App" value="@((string)context.Variables["appId"])" />
    <dimension name="Model" value="@(context.Request.Headers.GetValueOrDefault("x-model","unknown"))" />
  </llm-emit-token-metric>
  <authentication-managed-identity resource="https://cognitiveservices.azure.com" />
</inbound>
```

Values (tenant, app ID, limits) are placeholders to be confirmed.

### 4.5.2 Multi-resource routing and governance
- Define one APIM backend per Foundry resource (`eu`, `us`). If a second resource is added per region, group them in a backend pool per region group with priority/weighted load balancing and a circuit breaker on 429/5xx so a throttled resource fails over to its peer.
- Failover across region groups is allowed: if the preferred region's resource is unavailable or throttled (429/5xx), APIM may spill over to the other region (EU to US, and the reverse). Use a backend pool with priority (preferred region first, other region second) and a circuit breaker. Always log the actual `Backend` and `Region` served so reporting and cost reconciliation reflect where the request ran.
- Region selection: each caller maps to exactly one region (no caller needs both). Choose the backend by a claim/app role on the caller's token, or by product for key callers, with API path as an alternative. The routing rule must be deterministic and logged.
- Deployment type: Data Zone (Data Zone Standard) deployments on both resources.
- Load balancing: primary/secondary. The caller's region is the primary; the other region is the secondary, used when the circuit breaker trips on 429/5xx.
- Model governance: APIM exposes only approved models/deployments. Reject requests for deployments that are not on the allow-list; the same deployment names should exist on both resources.
- Attribution: add `Region` and `Backend` (resource name) to the token metric dimensions and log them with each request, so usage can be split by resource and reconciled with Cost Management per resource.
- Capacity: track TPM quota per resource and deployment; set `llm-token-limit` per user/app so one consumer cannot exhaust a region's quota.
- Access: disable key auth on both Foundry resources and restrict network access so only the APIM managed identity (`Cognitive Services OpenAI User`) can call them. This applies to the APIM-to-Foundry hop only; external callers still authenticate to APIM with subscription keys (4.3.1).
- Price table must include region and deployment type (Standard, Data Zone, Global, Provisioned), since price varies by both.

### 4.6 Foundry Toolboxes (governed tool exposure)
- Toolboxes are deployed per region: one in Sweden Central (EU) and one in East US (US), each in the Foundry project of that region and each reached privately from its local APIM instance (decided). This keeps EU tool traffic and data in the EU, lets a region fail over through Front Door to the other region's APIM and toolbox, and keeps each region self-contained. Define the toolboxes (tools, connections, versions) as code and deploy the same definition and version to both regions so they do not drift. Per-user OAuth connections must be configured and consented in each region.
- The AI Governance team curates Foundry Toolboxes (versioned bundles of approved tools, exposed through a single MCP endpoint, e.g. `.../toolboxes/<name>/versions/<n>/mcp`) and publishes them to the APIM instance. Consumers reach tools only through APIM.
- APIM fronts each toolbox MCP endpoint as an MCP server/API, with the same token validation, `oid`/`azp` capture and routing rules as model traffic (4.3, 4.5.2).
- Toolbox calls are not token-metered. Track them separately: calls by user, app, toolbox, tool name and version, plus latency and error/429 counts, from `ApiManagementGatewayLogs` (add toolbox name and tool to the log via a variable or header).
- Model tokens are still measured on the model path (APIM to the 4 model resources). An agent run therefore produces two streams: model usage (tokens, cost) and tool usage (calls). Join both on `CorrelationId` or a propagated run/conversation ID for per-run cost.
- Versioning: pin consumers to a toolbox version; promote versions through the governance team rather than letting callers target latest.
- Identity: where a tool needs per-user access to a downstream system, use OAuth identity passthrough on the toolbox connection so the user's identity is preserved end to end; the APIM `oid` should match the identity seen by the tool.
- Rate-limit tool calls per user/app (`rate-limit-by-key`) in addition to token limits.

### 4.7 Network topology (AI Landing Zone and Agent Landing Zone)

- The AI Landing Zone (ALZ-AI) hosts the two APIM Standard v2 instances (Sweden Central for EU, East US for US), the two Foundry resources and the two governed toolboxes (one per region). The Agent Landing Zone (ALZ-Agent) hosts the agents and applications that consume them. All consumer traffic to models and tools goes through APIM.
- Azure Firewall is not part of this design, so a hub-and-spoke design with an Azure Firewall is not planned. Interim design: **direct VNet peering** between ALZ-AI and ALZ-Agent. Peering is non-transitive, so each landing zone must peer with every network it needs to reach.
- Plan for a possible later move to hub-and-spoke: use non-overlapping address space now, keep subnets for APIM, private endpoints and agents separate, and avoid hard-coded IPs so peerings can be replaced by hub routing later without redesign.
- Foundry resources: private endpoints in ALZ-AI, public network access disabled, key auth disabled (4.5.2). A VNet cannot span regions, but a private endpoint can target a resource in a different region than its VNet. Both Foundry resources (Sweden Central and East US) can therefore have their private endpoints in the same Sweden Central APIM VNet/subnet, with no extra VNet or global peering needed. Cross-region calls to East US add latency and egress charges. Alternative: a separate East US VNet with the East US private endpoint, global-peered to the APIM VNet; only worth it when a region is added later.
- Private DNS: use the existing central zones for Foundry/Cognitive Services endpoints (`privatelink.cognitiveservices.azure.com`, `privatelink.openai.azure.com`, `privatelink.services.ai.azure.com`) and for the APIM gateway private endpoint (`privatelink.azure-api.net`), link them to the landing zone VNet, and create the A records with a DeployIfNotExists policy.
- APIM Standard v2 network setup (each instance): create an inbound private endpoint on the gateway endpoint, enable outbound VNet integration (delegated subnet) to reach the Foundry private endpoints, then disable public network access (possible only after the private endpoint exists, on an existing instance, in the portal under Network). Only the gateway endpoint is private; the management plane and developer portal are not covered by the private endpoint. The Application Gateway reaches APIM through the private endpoint.
- APIM reachability: ALZ-Agent consumers reach APIM privately across the peering. Decide between APIM in internal VNet mode and APIM with a private endpoint based on the chosen SKU/tier.
- Public entry point (decided): clients must be able to reach the gateway from a public endpoint. White & Case uses its own firewall, not Azure Firewall, and that firewall feeds Azure Front Door. The path is: client, White & Case firewall (their egress public IPs), Azure Front Door Premium (global, WAF policy), a regional Application Gateway (WAF v2) in Sweden Central or East US, the APIM inbound private endpoint, then the Foundry private endpoints. Front Door is the only public entry point; APIM and Foundry stay private. Internal users (Entra JWT) also go through Front Door, directly and not via the customer firewall, so they get the same load balancing and regional failover. External callers (subscription keys) are still only accepted from known, allow-listed client IP addresses (provided per client/engagement and maintained as code). Enforce in layers:
  - Front Door: one public hostname and custom domain with the TLS certificate. A WAF policy with IP restriction rules allows only the approved IPs (White & Case firewall egress IPs and the approved external client IPs) and denies everything else. Routes map each region (hostname or path, for example `/eu/` and `/us/`) to an origin group containing that region's Application Gateway as the primary origin and the other region's as a lower-priority origin for failover. Health probes remove an unhealthy origin.
  - Application Gateway (regional, WAF v2): accepts traffic only from Front Door (NSG rule with the `AzureFrontDoor.Backend` service tag, plus a check of the `X-Azure-FDID` header for this Front Door profile), and forwards to APIM through its inbound private endpoint with public network access disabled. NSGs on the Application Gateway subnet also allow the required Application Gateway management ports. Option to simplify later: Front Door Premium can reach APIM Standard v2 directly over Private Link, which would remove the Application Gateway.
  - APIM policy: an `ip-filter` check (or a named value holding the allowed ranges per product/subscription) so a key alone is not enough; a key used from a non-approved IP returns 403.
  - Governance: record each client's IP ranges with its subscription; changes go through review and are logged.
  - Note: with Front Door and the Application Gateway in the path, the client IP seen by APIM is the Application Gateway's address, so the policy must read the forwarded client IP header (`X-Forwarded-For`, which carries the original client address; Front Door also sets `X-Azure-ClientIP`) and only trust it from the gateway. Check that the original client IP survives both hops before relying on it.
  APIM and the Foundry resources stay private.
- Egress: there is no Azure Firewall for central egress inspection. Interim controls: NSGs with service tags, no public IPs on workloads (other than the Application Gateways, which accept only Front Door traffic), private endpoints for PaaS, and logging NSG flow data. Inbound traffic is inspected by White & Case's own firewall and the WAF. Confirm with the customer whether egress from the landing zones also needs to go through their firewall.
- Foundry hosted agents in ALZ-Agent that need private access: VNet injection must be configured when the Foundry account is created and cannot be added later, so decide this before provisioning.

### 4.8 Reporting
Workbook or Grafana views: tokens and cost by user, team, model and day; top consumers; 429/throttled calls; month-to-date vs budget; APIM-attributed total vs Cost Management total.

### 4.9 Zero data retention

No prompt or completion content may be logged or retained anywhere in the path. Only metadata (caller, model, region, token counts, latency, status) is kept.

**APIM**
- No request/response body logging (see 4.2): payload bytes 0, no message logging on the LLM log, no `trace` or event hub policies that write bodies.
- Do not enable APIM semantic caching or response caching for model calls (it stores completions). Cache only non-content data.
- Application Insights and Log Analytics receive metadata only; verify with the marker-string test.

**Foundry / Azure OpenAI**
- Request Microsoft's modified abuse monitoring approval for both Foundry resources, so prompts and completions are not stored for abuse review (default is retention for up to 30 days). Record the approval and confirm it is active per resource.
- Use stateless APIs only: Chat Completions, or the Responses API with `store=false`. Enforce `store=false` in the APIM policy (reject or rewrite requests that set it to true).
- Do not use features that persist content: Assistants/threads, stored completions, evaluations and distillation datasets, fine-tuning, batch jobs with stored files, and agent thread storage. Check each model and deployment type for eligibility.
- Leave tracing and content recording off in Foundry and in agent SDKs (for example the `OTEL` GenAI content-capture setting).
- Foundry Agent Service stores conversation state by design, so agents that must meet zero data retention need a design review before use. The toolbox/MCP endpoints must also be reviewed so tool inputs and outputs are not stored.

**Enforcement and evidence**
- Azure Policy: deny diagnostic settings that enable content logging; audit Foundry resources for stored-content features.
- Periodic audit: marker-string test, review of diagnostic settings, and confirmation of the abuse monitoring approval.
- Caveat: "zero data retention" must be confirmed against Microsoft's current terms for the specific models and regions (Sweden Central and East US). The data-handling statement should be reviewed by White & Case security and legal before sign-off.

### 4.10 Implementation with Terraform (Microsoft AI Gateway Landing Zone template)
We build on the Microsoft template `Azure/terraform-ai-gateway-landing-zone` (built on Azure Verified Modules, "Citadel" accelerator, docs at https://azure.github.io/AI-Landing-Zones/ai-gateway-landing-zone/deploy/terraform/). It is Terraform (AzureRM and AzAPI), driven by a Taskfile, with no root module: independent stacks, each with its own state, configured by `environments/<env>/*.tfvars`. Stacks: `bootstrap`, `identity`, `network`, `app-hosting`, `platform` (APIM, Key Vault, Foundry and models, Log Analytics, App Insights), `gateway-config`, `llm-backend-onboarding`, `access-contracts`.

**Reuse as is**
- Base scenario `examples/apim-v2-private-endpoint`: APIM StandardV2 with outbound VNet integration, an inbound private endpoint, and public access closed on a second apply. This matches the decision in section 0.
- Access contracts: per-product `allowed_models` (403 `unauthorized_model_access` for any other model), JWT validation with required app roles, and token limits. This matches the allow-list in 4.3.2.
- Policy fragments for `llm-emit-token-metric` and `llm-token-limit`, the APIM telemetry module (enables the App Insights metrics flag), backend pools with circuit breakers and priority.
- Network modes `greenfield`, `alz_spoke` and `byo`, with options for central private DNS zones (`dns_zone_rg`). Use `alz_spoke` or `byo` for the White & Case landing zone.

**Changes and additions**

| Requirement | Gap in the template | Plan |
|---|---|---|
| Two regions | One environment has one `location`, one APIM, one VNet | Two environments, `eu` (Sweden Central) and `us` (East US), from the same stacks, each with its own state, deployed by one pipeline |
| Cross-region failover | Backends come from the same environment's Foundry | Add the other region's Foundry as a lower-priority entry in `llm_backends`; needs VNet peering and private DNS between regions |
| Front Door Premium and Application Gateway WAF v2 | Not in the template | New `edge` stack: Front Door profile, WAF policy (IP allow-list), per-region origin groups with failover; one Application Gateway per region locked to Front Door (service tag plus `X-Azure-FDID`) |
| Caller `oid` for chargeback | Metrics are keyed on subscription and product | Add `oid` as a custom dimension (the template has commented `endUserId`/`sessionId` hooks; at most 6 dimensions); per-`oid` token limits need a change to the `counter-key` |
| Log Analytics reporting | Template also deploys Event Hub, Logic App and Cosmos DB usage pipeline, and ASE v3 | Check whether the usage pipeline can be switched off; otherwise keep it optional |
| Claude | The `anthropic` backend type targets `api.anthropic.com` with an API key | Claude in Foundry is called on `https://<resource>.services.ai.azure.com/anthropic/v1/messages` with Entra ID (scope `https://ai.azure.com/.default`); register it as a Foundry backend with managed identity, or override `auth_type = managed-identity`. No key to rotate |
| Central DNS | Template can use existing zones | Point `dns_zone_rg` at the central zones; keep the DeployIfNotExists policy |

**Efficient path**
1. Copy `examples/apim-v2-private-endpoint` to `environments/eu`, set `location`, `network_mode` and the Foundry models; run `task bootstrap` and `task up` for `eu`.
2. Copy to `environments/us` and repeat.
3. Add the cross-region backends, the `oid` dimension and the Claude backend.
4. Add the `edge` stack and the cross-region peering and DNS.
5. Close public access on both APIMs (second apply).

**To verify before committing**
- Standard v2 is available in East US.
- `llm-emit-token-metric` and `llm-token-limit` work against the Anthropic Messages format on v2.
- The template's path builder passes the Foundry `/anthropic/*` path through, and Claude is eligible for Data Zone deployments.
- The original client IP survives Front Door and the Application Gateway.

## 5. Open questions
- Resolved: chargeback is by logged `oid` for internal users and subscription ID for external clients, joined to the user lookup table (4.3, 4.5). Still open: department/cost center source and whether team or matter/client levels are needed.
- Source for department/cost center (Graph, custom claim, app role)?
- Are all callers using Entra tokens, or are some on APIM subscription keys?
- Resolved: prompt/response bodies are NOT stored (4.2, 4.9). Assumption: Microsoft approves the modified abuse monitoring request. Action: submit the request for both Foundry resources before go-live. Open: confirm the intended models are eligible for Data Zone deployments.
- Resolved: budget model is soft alerts (4.4).
- Resolved: each caller maps to exactly one region (no user needs both EU and US). Mapping by claim, app role or product, logged with each request (4.5.2). Cross-region spillover on failure is still allowed.
- Resolved: deployment type is Data Zone (Data Zone Standard) for both Foundry resources (2 resources, not 4).
- Resolved: load balancing is primary/secondary within a region group (preferred region first), with a circuit breaker on 429/5xx (4.5.2).
- Which toolboxes will governance publish first, and who owns versioning/promotion? (Decided: each toolbox is deployed in both regions, EU and US, with identical definitions and versions.)
- Tool data may still be subject to residency; confirm which tools may be called from the other region during failover.
- Resolved: run/conversation ID propagation is handled by the calling agents (external agents and Foundry hosted agents). They send the ID on every model and tool call (for example a header such as `x-run-id`), and APIM logs it as metadata only (never as a metric dimension, to avoid cardinality) so tool calls and model tokens can be joined in Log Analytics. APIM should generate a fallback ID if the header is missing.
- Decided: **two APIM Standard v2 instances**, one in Sweden Central (EU) and one in East US (US), each behind its own Application Gateway (WAF), and both behind one Azure Front Door Premium. Each instance reaches its local Foundry resource and the other region's resource (for failover) over private endpoints.
- Two instances mean two sets of configuration (products, APIs, policies) and two sets of limit counters. Subscriptions (keys) are issued individually: each client gets its own subscription and keys, scoped to a product. Considerations:
  - Policies, backends, products and named values stay in source control and deploy to both instances from one pipeline, so they stay identical.
  - Each caller is mapped to one region and reaches that region's route on the single Front Door hostname (for example `/eu/` or `/us/`). Products and keys must exist in both instances, or only in the instance of the caller's region if the caller never fails over at the gateway level.
  - Limit counters are per instance (track cross-region totals from the logs).
  - Add a gateway-region field (`context.Deployment.Region`) to metrics and logs so reporting joins both instances in one Log Analytics workspace.
  - Verified: Standard v2 and Premium v2 SKUs are listed in Sweden Central for the current subscription (Microsoft.ApiManagement SKU list). Check East US the same way and capacity at deploy time.
- Decided: Claude is in scope and token metrics are required, so use a v2 tier (section 0). Open: test `llm-emit-token-metric` and `llm-token-limit` against `/anthropic/v1/messages` before go-live; confirm the Claude model deployment types and regions (Data Zone eligibility); decide whether the gateway needs an APIM API definition for the Anthropic path.
- Decided: an Azure Front Door Premium (global, WAF) is the only public entry, with one hostname for all clients and per-region routes and failover. Behind it, an Azure Application Gateway (WAF v2) sits in front of each APIM instance and accepts only Front Door traffic. APIM is reached through its inbound private endpoint, with public network access disabled. Open: the Front Door hostname, TLS certificate and custom domain; whether to keep the Application Gateways or let Front Door reach APIM directly over Private Link; and whether the original client IP survives both hops.
- Resolved: public entry is Azure Front Door, fed by White & Case's own firewall (4.7). Callers are restricted to allow-listed IPs. Open: collect the firewall egress IPs and the IP ranges per external client, and decide who maintains them.
- Private DNS (Decided): use the existing central private DNS zones (assumed to be in a central platform subscription). Link the AI Gateway VNet to them and use a DeployIfNotExists Azure Policy to create the private endpoint A records (see 4.7). The platform team must grant the link and record-write permissions (the policy's managed identity needs Private DNS Zone Contributor on the zones). Local zones and a DNS Private Resolver were considered and not chosen.
  Open: confirm which team grants the permissions, and the zone names (typically `privatelink.cognitiveservices.azure.com`, `privatelink.openai.azure.com` and `privatelink.services.ai.azure.com` for Foundry; verify).
- Resolved: one subscription key per external client is acceptable.
- Hosting for agents: AKS or Azure Container Apps is under consideration for hosting agents. Whichever is chosen, agents must follow 4.9 (no content logging, stateless, `store=false`), send the run ID, and reach APIM over the peered VNet. Open: decide between AKS and Container Apps.
- Resolved: external (key) callers are restricted to a subset of models, toolboxes and regions, defined by the product their subscription belongs to (4.3.2).
- Resolved: per-client attribution is enough for external callers; no per-person attribution, so Entra External ID/B2B is not required.
- Resolved: all callers go through APIM exclusively. Direct access to Foundry is blocked (public network access disabled, key auth disabled, only the APIM managed identity has data-plane access), so no usage is unattributed. Audit for other role assignments on the Foundry resources, including human users and other identities, and use Azure Policy to alert on drift.

## 6. Rollout
1. Link App Insights and Log Analytics to APIM (Sweden Central).
2. Add token validation and claim extraction.
3. Add token metric emission and gateway LLM logs.
4. Load price and user lookup tables; build KQL and workbook.
5. Add token limits (start in alert-only/showback).
6. Reconcile with Cost Management; restrict direct Foundry access.
7. Keep all APIM configuration (policies, backends, products, named values) as code so changes are reviewed and a region can be added later without rework.

## 7. References
- Azure-Samples/AI-Gateway (token metrics, token limits, FinOps labs)
- Azure/terraform-ai-gateway-landing-zone (Terraform template) and https://azure.github.io/AI-Landing-Zones/ai-gateway-landing-zone/deploy/terraform/
- Claude in Foundry: https://learn.microsoft.com/azure/foundry/foundry-models/how-to/use-foundry-models-claude
- APIM policies: `llm-emit-token-metric`, `llm-token-limit`, `validate-azure-ad-token`

## 8. Deployment and test findings
Implemented with the `terraform-ai-gateway-landing-zone` template (EU = Sweden Central, US = East US 2) and a custom `infra/edge` stack (Front Door Premium -> regional Application Gateway WAF v2 -> APIM StandardV2 -> private-endpoint Foundry). Full detail is in `docs/deployment-log.md`. Summary:

- **Works end to end:** key auth (200/401), per-contract model allow-list (403), per-subscription token metrics in App Insights (`appId`, `productName`, `deploymentName`, region), Front Door -> AppGW -> APIM path for both regions, direct AppGW access blocked, regional failover.
- **`oid` capture:** `customDimension1` carries the caller's Entra `oid` (verified); not validated yet. Tokens stay optional; the plan is to validate a token only when one is sent (valid = trusted `oid`, invalid = rejected or `NA`), not to require one.
- **Design changes learned:** (1) strip the region prefix at the Application Gateway, not Front Door; (2) APIM subscription keys are per instance, so failover needs identical keys or JWT auth in both regions; (3) Front Door config takes 10-20+ minutes to propagate; (4) a stopped Application Gateway is a silent outage, so alert on origin health.
- **Environment constraints (this subscription):** Azure Policy closes storage/Key Vault public access (use ARM/azapi or a VNet runner; local state), Claude in Foundry is blocked (Marketplace), East US lacked Cosmos/App Service quota.
- **Open:** Claude path, closing APIM public access, token-limit verification, JWT validation via the `identity` stack.
