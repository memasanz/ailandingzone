address_space   = "10.170.0.0/22"   # EU. Use 10.171.0.0/22 for US. Must not overlap (the regions are peered).
apim_vnet_mode  = "integration"
subnets_enabled = { logic_app = true, agent = true, ase = false, cicd = false }
