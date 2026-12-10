#!/usr/bin/env bash
# Creates the stoat-secrets and livekit-config Secrets with fresh random values,
# the same way stoatchat/self-hosted's generate_config.sh does. Nothing is
# written to disk (this repo is public).
#
# Run once. It refuses to replace existing secrets: a new
# REVOLT__FILES__ENCRYPTION_KEY makes every stored upload unreadable.
#
#   apps/stoat/generate-secrets.sh
set -euo pipefail

CTX=(--context homelab -n stoat)

if kubectl "${CTX[@]}" get secret stoat-secrets >/dev/null 2>&1; then
  echo "stoat-secrets already exists; not overwriting." >&2
  exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# pushd web push (VAPID) keys
openssl ecparam -name prime256v1 -genkey -noout -out "$tmp/vapid.pem"
vapid_private=$(base64 < "$tmp/vapid.pem" | tr '/+' '_-' | tr -d '\n=')
vapid_public=$(openssl ec -in "$tmp/vapid.pem" -outform DER 2>/dev/null | tail -c 65 | base64 | tr '/+' '_-' | tr -d '\n=')

lk_key=$(openssl rand -hex 6)
lk_secret=$(openssl rand -hex 24)

kubectl "${CTX[@]}" create secret generic stoat-secrets \
  --from-literal=REVOLT__PUSHD__VAPID__PRIVATE_KEY="$vapid_private" \
  --from-literal=REVOLT__PUSHD__VAPID__PUBLIC_KEY="$vapid_public" \
  --from-literal=REVOLT__FILES__ENCRYPTION_KEY="$(openssl rand -base64 32)" \
  --from-literal=REVOLT__API__LIVEKIT__NODES__WORLDWIDE__KEY="$lk_key" \
  --from-literal=REVOLT__API__LIVEKIT__NODES__WORLDWIDE__SECRET="$lk_secret" \
  --from-literal=REVOLT__RABBIT__PASSWORD="$(openssl rand -hex 20)" \
  --from-literal=REVOLT__FILES__S3__ACCESS_KEY_ID="stoat-$(openssl rand -hex 4)" \
  --from-literal=REVOLT__FILES__S3__SECRET_ACCESS_KEY="$(openssl rand -hex 24)"

cat > "$tmp/livekit.yml" <<YAML
rtc:
  use_external_ip: true
  port_range_start: 50000
  port_range_end: 50100
  tcp_port: 7881

redis:
  address: redis:6379

turn:
  enabled: false

keys:
  $lk_key: $lk_secret

webhook:
  api_key: $lk_key
  urls:
  - "http://voice-ingress:8500/worldwide"
YAML

kubectl "${CTX[@]}" create secret generic livekit-config --from-file=livekit.yml="$tmp/livekit.yml"

echo "Created stoat-secrets and livekit-config. Back them up:"
echo "  kubectl --context homelab -n stoat get secret stoat-secrets livekit-config -o yaml"
