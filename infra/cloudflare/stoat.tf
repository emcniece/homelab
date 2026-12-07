# Public hostname for Stoat chat (apps/stoat/). Proxied CNAME to the apex like
# indigo.tf, music.tf and utensil.tf; Cloudflare passes the /ws and /livekit
# websockets through. wordpress-cache.tf's bypass hosts keep the WordPress page
# cache off it.
#
# Voice/video media can't go through the proxy: it goes to the home IP on
# 7881/tcp and 50000-50100/udp, port-forwarded on the UDM to the livekit-rtc
# LoadBalancer (192.168.10.93). LiveKit finds that IP itself by STUN, so no
# DNS record is needed for it.

resource "cloudflare_dns_record" "stoat" {
  zone_id = data.cloudflare_zone.main.zone_id
  name    = "stoat.${var.zone_name}"
  type    = "CNAME"
  content = var.zone_name
  proxied = true
  ttl     = 1 # automatic (required when proxied)
  comment = "Stoat chat; managed-by: terraform emcniece/homelab"
}
