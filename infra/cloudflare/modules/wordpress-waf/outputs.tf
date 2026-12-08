output "ruleset_id" {
  description = "ID of the zone's WAF custom-rules entry point."
  value       = cloudflare_ruleset.this.id
}

output "expression" {
  description = "The rule expression, for checking in the dashboard's expression editor."
  value       = local.expression
}
