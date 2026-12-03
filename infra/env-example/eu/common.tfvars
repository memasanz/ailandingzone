workload        = "wcgw"                       # short name, becomes part of every resource name
environment     = "eu"                         # eu | us ... one folder per region
location        = "swedencentral"
subscription_id = "<YOUR-SUBSCRIPTION-ID>"
network_mode    = "greenfield"                 # creates the VNet; see README for using an existing one
tags = {
  Workload    = "ai-gateway"
  Environment = "eu"
  CostCenter  = "<cost-center>"
}
