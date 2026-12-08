variable "zone_id" {
  description = "Zone to protect. The module owns the zone's WAF custom-rules entry point (one per zone)."
  type        = string
}

variable "hosts" {
  description = "WordPress hostnames in the zone. The rule only matches these, so other apps in the zone are untouched."
  type        = list(string)

  validation {
    condition     = length(var.hosts) > 0
    error_message = "List at least one host."
  }
}

variable "action" {
  description = "Rule action: block, or log/managed_challenge while testing. (log needs a paid plan.)"
  type        = string
  default     = "block"
}
