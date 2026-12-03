# One file per business use case ("access contract"): product + subscription key + allowed models + token limit.
# Deploy with:  .\infra\scripts\deploy.ps1 -Env eu -Stack access-contracts -Name contract-example
use_case = {
  business_unit = "Litigation"
  use_case_name = "Research"
  environment   = "EU"
}

api_name_mapping = {
  LLM = ["azure-openai-api", "universal-llm-api"]
}

services = [
  {
    code                 = "LLM"
    endpoint_secret_name = "Litigation-Research-ENDPOINT"
    api_key_secret_name  = "Litigation-Research-KEY"
    allowed_models       = ["gpt-4.1-mini", "fast"]
    token_limit          = { tokens_per_minute = 20000, token_quota = 1000000, token_quota_period = "Monthly" }
  },
]

# false = do not write keys to Key Vault (use when the vault is private and you deploy from outside the VNet).
# Read the key afterwards from APIM (README step 8). Set true when deploying from a runner inside the VNet.
key_vault = { enabled = false, id = null }
