# Public hostname for the indigo WordPress + WooCommerce site (apps/indigo/).
# Proxied CNAME to the apex like music.tf and utensil.tf, so it follows the
# apex's origin record and the home IP isn't published for this name.
#
# It's in the emc2.build zone, so wordpress-cache.tf's page cache already
# covers it; that rule's bypass list includes WooCommerce's cart, checkout,
# account pages, session cookies and query strings (wc-api Stripe webhooks).

resource "cloudflare_dns_record" "indigo" {
  zone_id = data.cloudflare_zone.main.zone_id
  name    = "indigo.${var.zone_name}"
  type    = "CNAME"
  content = var.zone_name
  proxied = true
  ttl     = 1 # automatic (required when proxied)
  comment = "indigo WordPress/WooCommerce; managed-by: terraform emcniece/homelab"
}
