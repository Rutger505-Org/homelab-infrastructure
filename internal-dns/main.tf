locals {
  domain = "homelab.rutgerpronk.com"

  # Every <service>.homelab.rutgerpronk.com goes to the reverse proxy in k3s,
  # which holds the wildcard certificate and routes by name
  # (kubernetes-infrastructure 11-reverse-proxy). Only exists in AdGuard Home, so it resolves for
  # guests and the machines set to use it as DNS server. Every other client
  # (other LAN devices, outside the LAN) gets the public *.rutgerpronk.com
  # wildcard, which answers with the home IP.
  reverse_proxy = "192.168.178.207"
}

# Both AdGuard Home instances (the adguard group in ansible/inventory.yml)
# get the same rewrites and lists: clients use either one.
module "adguard" {
  source = "./modules/adguard"
  providers = {
    adguard = adguard
  }

  domain        = local.domain
  reverse_proxy = local.reverse_proxy
}

module "adguard_2" {
  source = "./modules/adguard"
  providers = {
    adguard = adguard.adguard_2
  }

  domain        = local.domain
  reverse_proxy = local.reverse_proxy
}

moved {
  from = adguard_rewrite.apex
  to   = module.adguard.adguard_rewrite.apex
}

moved {
  from = adguard_rewrite.wildcard
  to   = module.adguard.adguard_rewrite.wildcard
}

moved {
  from = adguard_list_filter.encrypted_dns_bypass
  to   = module.adguard.adguard_list_filter.encrypted_dns_bypass
}

# Adopt the user rules already set in each web UI, so the plan shows what
# changes instead of silently overwriting them.
import {
  to = module.adguard.adguard_user_rules.this
  id = "1"
}

import {
  to = module.adguard_2.adguard_user_rules.this
  id = "1"
}
