# Edge WAF rule for every WordPress site in apps/; see modules/wordpress-waf
# for what it blocks and why.
#
# Each zone can have only one WAF custom-rules entry point, and the module
# owns it. If a zone already has custom rules made in the dashboard, import
# that ruleset first (see README) or the create fails.

data "cloudflare_zone" "wordpress_waf" {
  for_each = var.wordpress_waf_sites

  filter = {
    name = each.key
  }
}

module "wordpress_waf" {
  source   = "./modules/wordpress-waf"
  for_each = var.wordpress_waf_sites

  zone_id = data.cloudflare_zone.wordpress_waf[each.key].zone_id
  hosts   = each.value
}
