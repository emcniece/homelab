# Stoat

Self-hosted [Stoat](https://stoat.chat) chat (formerly Revolt) at
**https://stoat.emc2.build**, translated from
[stoatchat/self-hosted](https://github.com/stoatchat/self-hosted)'s
`compose.yml`, `Caddyfile` and `generate_config.sh` (backend v0.16.5).

Sign-up is **invite-only**.

## Layout

```
Cloudflare (proxied) -> Traefik (TLS, LE cert) -> caddy:80 -> path routes
                                                    /api      api:14702
                                                    /ws       events:14703
                                                    /autumn   autumn:14704   (files -> minio)
                                                    /january  january:14705  (link previews)
                                                    /gifbox   gifbox:14706
                                                    /livekit  livekit:7880   (voice signalling)
                                                    /ingress  voice-ingress:8500
                                                    /         web:5000
Voice/video media: internet -> UDM port forward -> livekit-rtc LB 192.168.10.93
                   7881/tcp, 50000-50100/udp
```

| File | Purpose |
|------|---------|
| `00-namespace.yaml` | namespace `stoat` |
| `generate-secrets.sh` | creates `stoat-secrets` and `livekit-config` (run once) |
| `10-config.yaml` | `Revolt.toml`, `Caddyfile`, `stoat.json`, web client env |
| `20-mongo.yaml` | MongoDB 8, 10Gi RBD, pinned to the AVX node (k3s-04) |
| `21-redis.yaml` | Valkey 9, ephemeral |
| `22-rabbit.yaml` | RabbitMQ 4, 2Gi RBD |
| `23-minio.yaml` | Silo (MinIO fork) 25Gi RBD + `createbuckets` Job |
| `30-backend.yaml` | api, events, autumn, january, gifbox, crond, pushd, voice-ingress |
| `40-livekit.yaml` | LiveKit + `livekit-rtc` LoadBalancer (192.168.10.93) |
| `50-web.yaml` | web client + Caddy (assets cloned by an init container) |
| `60-ingress.yaml` | Traefik ingress for `stoat.emc2.build` |

DNS is `infra/cloudflare/stoat.tf` (proxied CNAME to the apex). The host is
also in `wordpress-cache.tf`'s bypass list so the WordPress HTML cache rule
can't cache API responses.

Differences from upstream:

- Secrets are random, not upstream's hardcoded `rabbitpass`/`minioautumn`.
  They reach the services as `REVOLT__SECTION__KEY` env vars from
  `stoat-secrets`, which override `Revolt.toml`.
- `path_style_buckets = true`, so no `revolt-uploads.minio` DNS aliases.
- `trust_cloudflare = true` (real client IPs from `CF-Connecting-IP`).
- Caddy listens on plain `:80`; Traefik does TLS.

## Install

```sh
kubectl --context homelab apply -f apps/stoat/00-namespace.yaml
apps/stoat/generate-secrets.sh
kubectl --context homelab apply -f apps/stoat/
(cd infra/cloudflare && terraform apply)
```

**Back up the secrets.** `REVOLT__FILES__ENCRYPTION_KEY` encrypts every
upload; without it the files in MinIO are unreadable:

```sh
kubectl --context homelab -n stoat get secret stoat-secrets livekit-config -o yaml
```

### Voice and video

Clients outside the LAN need a UDM port forward to `192.168.10.93`:
`7881/tcp` and `50000-50100/udp`. LiveKit advertises the WAN IP it finds by
STUN (`use_external_ip`). LAN clients reach it through NAT hairpinning.

## Invites

Registration needs an invite code. Create one:

```sh
kubectl --context homelab -n stoat exec deploy/database -- \
  mongosh --quiet revolt --eval "db.account_invites.insertOne({ _id: '$(openssl rand -hex 8)' })"
```

List them with `db.account_invites.find()`.

Email verification is off (no SMTP configured), so accounts are active as soon
as they're created.

## Clients

The web client at https://stoat.emc2.build works, and installs as a PWA. Most
official apps don't support self-hosted servers; the desktop app does with
`--force-server=https://stoat.emc2.build`.

## Upgrading

Bump the `v0.16.5` tags in `30-backend.yaml` together, and check upstream's
`compose.yml` for the matching `for-web` and `livekit-server` tags and any
`generate_config.sh` changes to `Revolt.toml`.

## Gotchas

- **MongoDB needs AVX** (5.0+). Only k3s-04 has it (`avx=true` label). If
  that node is down, Stoat is down.
- **`enableServiceLinks: false` on LiveKit.** The `livekit` Service would
  inject `LIVEKIT_PORT=tcp://...`, which LiveKit reads as its own `--port`.
- Changes to `stoat-config` need a `rollout restart` (it's mounted with
  `subPath`, which doesn't update in place).
