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

# One entry per gateway region. The platform stack of the template creates the VNet, the APIM
# instance and the private DNS zones; this stack adds the edge (Application Gateway, Front Door)
# and the cross-region peering on top of them.
variable "subscription_id" { type = string }

variable "regions" {
  type = map(object({
    location       = string
    resource_group = string
    vnet_name      = string
    appgw_prefix   = string
    apim_fqdn      = string
  }))
}

variable "allowed_client_cidrs" {
  description = "Public IPs allowed through the Front Door WAF (POC lock-down)."
  type        = list(string)
}

variable "name_prefix" {
  type    = string
  default = "wcgw"
}

data "azurerm_virtual_network" "this" {
  for_each            = var.regions
  name                = each.value.vnet_name
  resource_group_name = each.value.resource_group
}

# ---------------------------------------------------------------------------------------------
# Application Gateway (WAF v2) per region, in front of the private APIM
# ---------------------------------------------------------------------------------------------
resource "azurerm_subnet" "appgw" {
  for_each             = var.regions
  name                 = "snet-appgw"
  resource_group_name  = each.value.resource_group
  virtual_network_name = each.value.vnet_name
  address_prefixes     = [each.value.appgw_prefix]
}

resource "azurerm_network_security_group" "appgw" {
  for_each            = var.regions
  name                = "nsg-appgw-${each.key}"
  location            = each.value.location
  resource_group_name = each.value.resource_group

  security_rule {
    name                       = "gateway-manager"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "65200-65535"
    source_address_prefix      = "GatewayManager"
    destination_address_prefix = "*"
  }
  security_rule {
    name                       = "front-door"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "AzureFrontDoor.Backend"
    destination_address_prefix = "*"
  }
  security_rule {
    name                       = "load-balancer"
    priority                   = 120
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "AzureLoadBalancer"
    destination_address_prefix = "*"
  }
  security_rule {
    name                       = "deny-rest"
    priority                   = 4000
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "appgw" {
  for_each                  = var.regions
  subnet_id                 = azurerm_subnet.appgw[each.key].id
  network_security_group_id = azurerm_network_security_group.appgw[each.key].id
}

resource "azurerm_public_ip" "appgw" {
  for_each            = var.regions
  name                = "pip-appgw-${var.name_prefix}-${each.key}"
  location            = each.value.location
  resource_group_name = each.value.resource_group
  allocation_method   = "Static"
  sku                 = "Standard"

  # Azure adds default ip_tags after creation; without this the plan wants to replace the IP.
  lifecycle {
    ignore_changes = [ip_tags]
  }
}

# Only requests that carry this Front Door profile's ID are served.
resource "azurerm_web_application_firewall_policy" "appgw" {
  for_each            = var.regions
  name                = "waf-appgw-${var.name_prefix}-${each.key}"
  location            = each.value.location
  resource_group_name = each.value.resource_group

  policy_settings {
    enabled = true
    mode    = "Prevention"
  }

  custom_rules {
    name      = "RequireFrontDoorId"
    priority  = 10
    rule_type = "MatchRule"
    action    = "Block"
    match_conditions {
      match_variables {
        variable_name = "RequestHeaders"
        selector      = "X-Azure-FDID"
      }
      operator           = "Equal"
      negation_condition = true
      match_values       = [azurerm_cdn_frontdoor_profile.this.resource_guid]
    }
  }

  managed_rules {
    managed_rule_set {
      type    = "OWASP"
      version = "3.2"
    }
  }
}

resource "azurerm_application_gateway" "this" {
  for_each            = var.regions
  name                = "agw-${var.name_prefix}-${each.key}"
  location            = each.value.location
  resource_group_name = each.value.resource_group
  firewall_policy_id  = azurerm_web_application_firewall_policy.appgw[each.key].id

  sku {
    name = "WAF_v2"
    tier = "WAF_v2"
  }
  autoscale_configuration {
    min_capacity = 1
    max_capacity = 2
  }

  gateway_ip_configuration {
    name      = "gwip"
    subnet_id = azurerm_subnet.appgw[each.key].id
  }
  frontend_ip_configuration {
    name                 = "public"
    public_ip_address_id = azurerm_public_ip.appgw[each.key].id
  }
  frontend_port {
    name = "http"
    port = 80
  }

  backend_address_pool {
    name  = "apim"
    fqdns = [each.value.apim_fqdn]
  }

  probe {
    name                                      = "apim-status"
    protocol                                  = "Https"
    path                                      = "/status-0123456789abcdef"
    interval                                  = 30
    timeout                                   = 30
    unhealthy_threshold                       = 3
    pick_host_name_from_backend_http_settings = true
  }

  backend_http_settings {
    name                                = "apim-https"
    port                                = 443
    protocol                            = "Https"
    cookie_based_affinity               = "Disabled"
    request_timeout                     = 120
    pick_host_name_from_backend_address = true
    probe_name                          = "apim-status"
  }

  http_listener {
    name                           = "http"
    frontend_ip_configuration_name = "public"
    frontend_port_name             = "http"
    protocol                       = "Http"
  }

  request_routing_rule {
    name                       = "to-apim"
    rule_type                  = "Basic"
    priority                   = 100
    http_listener_name         = "http"
    backend_address_pool_name  = "apim"
    backend_http_settings_name = "apim-https"
    rewrite_rule_set_name      = "strip-region"
  }

  # Front Door routes /eu/* and /us/*; the region prefix is removed here so APIM sees /openai/...
  # (a Front Door URL-rewrite rule did not take effect in testing).
  rewrite_rule_set {
    name = "strip-region"
    rewrite_rule {
      name          = "strip-prefix"
      rule_sequence = 100
      condition {
        variable    = "var_uri_path"
        pattern     = "^/(eu|us)/(.*)$"
        ignore_case = true
      }
      url {
        path         = "/{var_uri_path_2}"
        query_string = "{var_query_string}"
      }
    }
  }

  depends_on = [azurerm_subnet_network_security_group_association.appgw]
}

# ---------------------------------------------------------------------------------------------
# Front Door Premium: one endpoint, /eu/* and /us/* routes, cross-region failover
# ---------------------------------------------------------------------------------------------
resource "azurerm_cdn_frontdoor_profile" "this" {
  name                = "afd-${var.name_prefix}"
  resource_group_name = var.regions["eu"].resource_group
  sku_name            = "Premium_AzureFrontDoor"
}

resource "azurerm_cdn_frontdoor_endpoint" "this" {
  name                     = "ep-${var.name_prefix}-gateway"
  cdn_frontdoor_profile_id = azurerm_cdn_frontdoor_profile.this.id
}

resource "azurerm_cdn_frontdoor_origin_group" "this" {
  for_each                 = var.regions
  name                     = "og-${each.key}"
  cdn_frontdoor_profile_id = azurerm_cdn_frontdoor_profile.this.id

  load_balancing {}
  health_probe {
    protocol            = "Http"
    path                = "/status-0123456789abcdef"
    request_type        = "GET"
    interval_in_seconds = 60
  }
}

# Origin group <home>: the home region's Application Gateway has priority 1, the other region 2.
locals {
  origins = merge([
    for home, _ in var.regions : {
      for target, _ in var.regions : "${home}-${target}" => {
        home     = home
        target   = target
        priority = home == target ? 1 : 2
      }
    }
  ]...)
}

resource "azurerm_cdn_frontdoor_origin" "this" {
  for_each                       = local.origins
  name                           = "o-${each.value.target}"
  cdn_frontdoor_origin_group_id  = azurerm_cdn_frontdoor_origin_group.this[each.value.home].id
  enabled                        = true
  host_name                      = azurerm_public_ip.appgw[each.value.target].ip_address
  origin_host_header             = azurerm_public_ip.appgw[each.value.target].ip_address
  http_port                      = 80
  https_port                     = 443
  priority                       = each.value.priority
  weight                         = 1000
  certificate_name_check_enabled = false
}

resource "azurerm_cdn_frontdoor_route" "this" {
  for_each                      = var.regions
  name                          = "route-${each.key}"
  cdn_frontdoor_endpoint_id     = azurerm_cdn_frontdoor_endpoint.this.id
  cdn_frontdoor_origin_group_id = azurerm_cdn_frontdoor_origin_group.this[each.key].id
  cdn_frontdoor_origin_ids      = [for k, o in local.origins : azurerm_cdn_frontdoor_origin.this[k].id if o.home == each.key]
  patterns_to_match             = ["/${each.key}/*"]
  supported_protocols           = ["Https"]
  forwarding_protocol           = "HttpOnly"
  https_redirect_enabled        = false
  link_to_default_domain        = true
}

resource "azurerm_cdn_frontdoor_firewall_policy" "this" {
  name                = "wafafd${var.name_prefix}"
  resource_group_name = var.regions["eu"].resource_group
  sku_name            = azurerm_cdn_frontdoor_profile.this.sku_name
  mode                = "Prevention"

  custom_rule {
    name     = "AllowClients"
    priority = 10
    type     = "MatchRule"
    action   = "Block"
    match_condition {
      match_variable     = "RemoteAddr"
      operator           = "IPMatch"
      negation_condition = true
      match_values       = var.allowed_client_cidrs
    }
  }

  managed_rule {
    type    = "Microsoft_DefaultRuleSet"
    version = "2.1"
    action  = "Block"
  }
  managed_rule {
    type    = "Microsoft_BotManagerRuleSet"
    version = "1.1"
    action  = "Block"
  }
}

resource "azurerm_cdn_frontdoor_security_policy" "this" {
  name                     = "secpol"
  cdn_frontdoor_profile_id = azurerm_cdn_frontdoor_profile.this.id
  security_policies {
    firewall {
      cdn_frontdoor_firewall_policy_id = azurerm_cdn_frontdoor_firewall_policy.this.id
      association {
        patterns_to_match = ["/*"]
        domain {
          cdn_frontdoor_domain_id = azurerm_cdn_frontdoor_endpoint.this.id
        }
      }
    }
  }
}

# ---------------------------------------------------------------------------------------------
# Cross-region: VNet peering + private DNS links so each region can reach the other's Foundry
# ---------------------------------------------------------------------------------------------
resource "azurerm_virtual_network_peering" "this" {
  for_each                  = length(var.regions) > 1 ? var.regions : {}
  name                      = "peer-to-${[for k, _ in var.regions : k if k != each.key][0]}"
  resource_group_name       = each.value.resource_group
  virtual_network_name      = each.value.vnet_name
  remote_virtual_network_id = data.azurerm_virtual_network.this[[for k, _ in var.regions : k if k != each.key][0]].id
  allow_forwarded_traffic   = true
}

# Cross-region Foundry name resolution is not done with zone links: a VNet cannot link two private
# DNS zones with the same name, and each VNet already links its own regional zones. Add A records
# for the other region's Foundry account (a different name) to each local zone instead.

output "front_door_hostname" {
  value = azurerm_cdn_frontdoor_endpoint.this.host_name
}

output "front_door_id" {
  value = azurerm_cdn_frontdoor_profile.this.resource_guid
}
