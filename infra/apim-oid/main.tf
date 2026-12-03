terraform {
  required_version = ">= 1.9"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

# Adds the caller's Entra object id (oid) to the template's token metric (customDimension1)
# WITHOUT editing the template. The template's usage fragment already reads the policy variable
# "customDimension1"; this service-level policy sets it before any API policy runs.
# The token is only read, never validated or required: no bearer token (or a malformed one) = "NA".
variable "subscription_id" { type = string }
variable "resource_group" { type = string }
variable "apim_name" { type = string }

data "azurerm_api_management" "apim" {
  name                = var.apim_name
  resource_group_name = var.resource_group
}

resource "azurerm_api_management_policy" "oid" {
  api_management_id = data.azurerm_api_management.apim.id

  xml_content = <<-XML
    <policies>
      <inbound>
        <set-variable name="customDimension1" value="@{
          try {
            var auth = context.Request.Headers.GetValueOrDefault("Authorization", "");
            if (auth.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase)) {
              var oid = auth.Substring(7).AsJwt()?.Claims.GetValueOrDefault("oid", new string[0]).FirstOrDefault();
              if (!string.IsNullOrEmpty(oid)) { return oid; }
            }
          } catch (Exception) { }
          return "NA";
        }" />
      </inbound>
      <backend>
        <forward-request />
      </backend>
      <outbound />
      <on-error />
    </policies>
  XML
}
