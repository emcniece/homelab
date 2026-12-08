# Blocks vulnerability-scanner probes at the Cloudflare edge, before they
# reach the cluster. WordPress answers a missing file by rendering a full
# themed 404 in PHP, and each site has only 10 Apache workers
# (wordpress-apache-mpm.yaml), so a scanner asking for ~100 backup and
# secret files a minute fills every worker. The readiness probe then times
# out, the only pod leaves the Service, and Traefik returns 503 to everyone:
# kamloopsdentalsociety.com went down that way on 2026-12-05 10:23 UTC
# (.env files) and 2026-12-07 06:40 UTC (backup .zip/.sql files).
#
# Nothing a WordPress site legitimately serves matches these:
#   - any dotfile or dot-directory (/.env, /.git/, /.htpasswd, /.aws/, ...),
#     except /.well-known/
#   - database dumps, editor/backup copies and logs (wp-config.php.bak,
#     dump.sql, nginx.log, ...)
#   - archives outside the media library (/backup.zip, /www.tar.gz). Archives
#     under /wp-content/uploads/ stay reachable: some sites link to .zip
#     downloads there. Compressed sitemaps (/sitemap.xml.gz) are allowed too:
#     search engines fetch them.
#
# Checked against 30 days of the sites' access logs (2026-12-07): apart from
# scanner probes, the only successful requests it would have blocked were
# wp-content/uploads/nginx-helper/nginx.log, a leftover log that was publicly
# readable on emc2.build and kamloopsdentalsociety.com.
#
# Uses only the Free plan's functions (no regex `matches`).

locals {
  path = "lower(http.request.uri.path)"

  always_blocked_suffixes = [
    ".sql", ".sql.gz", ".sql.zip", ".sqlite", ".db",
    ".bak", ".backup", ".old", ".orig", ".save", ".swp", ".tmp", "~",
    ".log", ".env",
  ]

  archive_suffixes = [".zip", ".tar", ".tar.gz", ".tgz", ".gz", ".rar", ".7z"]

  host_match = "http.host in {${join(" ", [for h in var.hosts : "\"${h}\""])}}"

  dotfile = "(${local.path} contains \"/.\" and not starts_with(${local.path}, \"/.well-known/\"))"

  suffix = "(${join(" or ", [for s in local.always_blocked_suffixes : "ends_with(${local.path}, \"${s}\")"])})"

  archive = "((${join(" or ", [for s in local.archive_suffixes : "ends_with(${local.path}, \"${s}\")"])}) and not starts_with(${local.path}, \"/wp-content/uploads/\") and not ends_with(${local.path}, \".xml.gz\"))"

  expression = "${local.host_match} and (${local.dotfile} or ${local.suffix} or ${local.archive})"
}

resource "cloudflare_ruleset" "this" {
  zone_id     = var.zone_id
  name        = "WordPress scanner block"
  description = "Block probes for secrets, dumps and backups; managed by Terraform (emcniece/homelab infra/cloudflare/modules/wordpress-waf)"
  kind        = "zone"
  phase       = "http_request_firewall_custom"

  rules = [{
    ref         = "wordpress_scanner_paths"
    description = "Scanner probes: dotfiles, dumps, backups, logs, root archives"
    expression  = local.expression
    action      = var.action
    enabled     = true
  }]

  lifecycle {
    precondition {
      # Free plan limit on a rule expression.
      condition     = length(local.expression) <= 4096
      error_message = "WAF expression is ${length(local.expression)} characters; the Free plan allows 4096."
    }
  }
}
