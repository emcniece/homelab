# Silo

Self-hosted media server (films, series; audiobooks/ebooks in beta) with a
Jellyfin/Emby-compatible API. https://github.com/Silo-Server/silo-server

- UI: `https://silo.lab.emc2.build` (LAN only). The first visit runs
  onboarding and creates the admin account.
- Omnibus image: Silo plus its own PostgreSQL (pgvector) and Redis in one
  container, all state in `/config` (`silo-config`, RBD). Hence `Recreate`
  and one replica.
- Pre-release: pinned to `build-3569` by digest. Before bumping, back up
  `/config` (DB migrations run on start and can't be rolled back).
- Runs on k3s-07 with a shared `devic.es/dri-render` slot (VAAPI), like
  Jellyfin.

## Before the first sync

The ExternalSecret needs its OpenBao entry, or the pod sits in
`CreateContainerConfigError`:

    bao kv put -mount=homelab media/silo SECRET_KEY="$(openssl rand -base64 48)"

Also keep a copy of `SECRET_KEY` in the password manager: without it the
credentials stored in Silo's DB (the *arr API keys) can't be decrypted, even
from a restored backup.

## Paths

`media-library` is mounted read-only at `/downloads`, the same path Radarr,
Sonarr, SABnzbd and Jellyfin use, so paths reported by the *arrs match Silo's
libraries with no mapping.

| Library | Path |
|---|---|
| Movies | `/downloads/movies` |
| Series | `/downloads/tv` |
| (SABnzbd complete dir, visible, not a library) | `/downloads/completed` |

## Settings to enter in the UI (stored in Silo's DB, not in git)

Use fully qualified service names (`ndots: 1`, see deployment.yaml).

- **Requests plugin:** Admin > Integrations > Plugins > Catalog, turn on
  **Include approved community plugins**, install **Sonarr / Radarr**
  (`silo.requests.arr`). Without it, Admin > Requests > Settings says
  "Install a plugin in Plugins first". The similarly named **Sonarr & Radarr
  autoscan** (`silo.autoscan.arr`) is a different plugin and doesn't
  provide request servers.
- **Requests > Servers > Radarr:** `http://radarr.media.svc.cluster.local:7878`,
  Radarr's API key (Radarr > Settings > General). Root folder
  `/downloads/movies`.
- **Requests > Servers > Sonarr:** `http://sonarr.media.svc.cluster.local:8989`,
  Sonarr's API key. Root folder `/downloads/tv`.
- **Autoscan (required, see below):** Admin > Autoscan > Sources, add one
  source for Radarr and one for Sonarr. No path rewrites needed. Either:
  - *Silo polls the arr:* reuse the Requests connection; nothing to set in
    Radarr/Sonarr.
  - *Webhook:* Silo shows a URL ending `/api/v2/autoscan/webhooks/<token>`.
    In Radarr/Sonarr, Settings > Connect > + > **Webhook** (not "Emby /
    Jellyfin", which fails with 404 on `/System/Configuration`), method
    POST, no username/password, URL
    `http://silo.media.svc.cluster.local:8080/api/v2/autoscan/webhooks/<token>`
    (swap the `https://silo.lab.emc2.build` prefix for the in-cluster one
    so it doesn't hit Traefik's LAN-only filter). Triggers: On File
    Import, On File Upgrade, On Rename, plus On Movie File Delete / On
    Movie Delete (Radarr) or On Episode File Delete / On Series Delete
    (Sonarr).

  `/downloads` is CephFS, which Silo can't watch for changes
  (`unsupported_filesystem` in Admin > Libraries). Without an autoscan
  source, new files only appear after the nightly 02:00 library scan, and a
  fulfilled request keeps showing "Request Movie". To pick up a file now,
  scan the library from Admin > Libraries.
- **SABnzbd:** Silo has no SABnzbd client of its own; download progress for
  requests comes from the Radarr/Sonarr queues, which already use SABnzbd
  (`http://sabnzbd.media.svc.cluster.local:8080`). No setup needed.
- **Transcoding:** hardware acceleration VAAPI, device `/dev/dri/renderD128`.

No NetworkPolicies exist in `media`, so Silo reaches every service in the
namespace and they reach it.

## Which address for which app

| App | Address |
|---|---|
| Browser, Silo's own apps (Roku, iOS/tvOS, Android) | `https://silo.lab.emc2.build` |
| Jellyfin apps (Jellyfin for Roku, Infuse, Findroid, VidHub) | `https://silo-jellyfin.lab.emc2.build` |

- `silo.lab.emc2.build` (`ingress.yaml`) is Silo's web app and native API
  on port 8080. Jellyfin paths there return the web UI, so a Jellyfin app
  can't connect.
- `silo-jellyfin.lab.emc2.build` (`ingress-jellyfin.yaml`) is the
  Jellyfin-compatible API on port 8096. Silo's own apps probe
  `/api/v2/system/info` when connecting; this host answers 404, and they
  report "Server update required / older Silo release" even though the
  server is current.
- Both are LAN only.

The Audiobookshelf-compatible API (13378) is on the Service but has no
ingress.

## DNS

Both hosts are in `infra/cloudflare/lab-dns.tf`. A device that uses public
DNS (the Roku did) can't resolve a `.lab` host missing from that list, even
though the UDM answers it on the LAN.
