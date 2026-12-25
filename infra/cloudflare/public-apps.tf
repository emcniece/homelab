# Proxied records for the public, non-WordPress apps that used to fall through
# to the hand-managed DNS-only `*.emc2.build` wildcard, and so to the home IP.
# Since the router forwards 80/443 only from Cloudflare's IP ranges
# (2026-12-10), a name that isn't proxied is unreachable from everywhere,
# the LAN included (no hairpin for non-Cloudflare sources).
#
# Each is a CNAME to the apex, like music and utensil, so it follows the apex's
# origin record. Every host here is also in wordpress_cache_bypass_hosts
# (wordpress-cache.tf): the page-cache rule matches every host it doesn't
# exclude.
#
# Proxying limits: 100 MB request bodies, 100 s to the first response byte.

locals {
  public_app_hosts = {
    docs       = "outline (apps/outline)"
    id         = "pocket-id (apps/pocket-id)"
    planka     = "planka (apps/planka)"
    etherpad   = "etherpad (apps/etherpad)"
    minutes    = "minutes (secrets/minutes)"
    belay-app  = "belay"
    gspr       = "gspr"
    stegastamp = "stegastamp (apps/stegastamp)"
    pokemon    = "card-layers (apps/card-layers)"
    # Two labels deep: Universal SSL covers *.emc2.build only.
    "mcp.gspr" = "gspr MCP endpoint"
  }
}

resource "cloudflare_dns_record" "public_app" {
  for_each = local.public_app_hosts

  zone_id = data.cloudflare_zone.main.zone_id
  name    = "${each.key}.${var.zone_name}"
  type    = "CNAME"
  content = var.zone_name
  proxied = true
  ttl     = 1 # automatic (required when proxied)
  comment = "${each.value}; managed-by: terraform emcniece/homelab"
}
