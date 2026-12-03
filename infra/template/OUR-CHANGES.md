# About this folder

This is a copy of Microsoft's open-source [Azure/terraform-ai-gateway-landing-zone](https://github.com/Azure/terraform-ai-gateway-landing-zone) (MIT, see `LICENSE`), taken at commit `dabecf2`. It is vendored here so this repo stands on its own: nothing else has to be cloned.

## What we changed (3 files)

| File | Change | Why |
|---|---|---|
| `modules/apim-telemetry/logger-credentials.tf` | Key Vault secrets are created with `azapi_resource` (ARM) instead of `azurerm_key_vault_secret` | Azure Policy forces public access off on Key Vault; ARM writes work from outside the VNet |
| `modules/apim-telemetry/outputs.tf` | Output reads the secret URI from the `azapi_resource` | Follows the change above |
| `stacks/llm-backend-onboarding/fragments/frag-set-llm-usage.xml` | `customDimension1` = caller `oid` from the bearer token if present, else `NA` | Per-user FinOps attribution; the token is read, never required |

Everything else is unchanged. To take a newer template version, diff it against this folder and re-apply the three changes above.
