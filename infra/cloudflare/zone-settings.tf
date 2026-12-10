# Zone-level settings for every zone this config manages (the WordPress
# zones in var.wordpress_waf_sites, which include emc2.build).
#
# Always Use HTTPS: Cloudflare 301s http:// to https:// at the edge. Without
# it a plain-HTTP request reaches Traefik's web entrypoint, where the
# TLS-only routers don't match, and gets a 404 (kamloopsdentalsociety.com
# had that until 2026-12-07).
#
# A zone setting always exists, so Terraform adopts it rather than creating
# it: the import block below does that on the first apply and is a no-op
# after. Destroying the resource doesn't reset the setting in Cloudflare.
# The token needs Zone Settings: Edit on each zone (see README).

locals {
  managed_zone_ids = {
    for name, z in data.cloudflare_zone.wordpress_waf : name => z.zone_id
  }
}

import {
  for_each = local.managed_zone_ids
  to       = cloudflare_zone_setting.always_use_https[each.key]
  id       = "${each.value}/always_use_https"
}

resource "cloudflare_zone_setting" "always_use_https" {
  for_each = local.managed_zone_ids

  zone_id    = each.value
  setting_id = "always_use_https"
  value      = "on"
}
