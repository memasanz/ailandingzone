apim = {
  sku                   = "StandardV2"
  vnet_mode             = "integration"  # outbound through the VNet
  private_endpoint      = true           # private inbound address
  public_network_access = true           # set to false on the SECOND apply (see README step 7)
  publisher_name        = "<your company>"
  publisher_email       = "<you@company.com>"
}

foundry = {
  instances = [{ location = "swedencentral" }]   # US: eastus2
  models = [
    { name = "gpt-4.1-mini", version = "2025-04-14", sku = "Standard", capacity = 10 },
    # Claude needs a paid (non-sandbox) subscription with Marketplace enabled and modelProviderData; see README.
  ]
}

usage_pipeline = {
  logic_app = { hosting = "workflow_standard" }   # needs App Service WS1 quota in the region
}

deny_storage_shared_key = false   # Logic App Standard needs shared-key storage access

# Your own Entra object id (az ad signed-in-user show --query id -o tsv)
secret_writer_principal_ids = { me = "<YOUR-OBJECT-ID>" }
secret_reader_principal_ids = { me = "<YOUR-OBJECT-ID>" }
