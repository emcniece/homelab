# card-layers

Invite-only web app for card-layers: fetches Pokémon cards, typesets and traces
them, and writes layered laser-cut SVG and xTool `.xs` files for the M2. Users
edit the subject drawing, settings and masks in the browser; the pipeline runs in
a worker.

- `https://pokemon.emc2.build`
- Source, chart and runbook: https://github.com/emcniece/card-layers (private).
  Chart `deploy/k8s/card-layers`, this cluster's values
  `deploy/k8s/card-layers/values-homelab.yaml`, app docs `docs/WEB.md`.

## What runs where

| Piece | Where |
|---|---|
| Namespace, ExternalSecrets (`card-layers-secrets`, `ghcr-pull`) | this directory, Application `card-layers` (directory ApplicationSet) |
| Chart: web, worker, migrate hook, CNPG cluster, data PVC, nightly pg_dump | Application `card-layers-app` (`argocd/apps/card-layers-app.yaml`) |
| Image rollouts (digest pin `image.pins.app`) | `infra/argocd-image-updater/imageupdater-card-layers.yaml` |
| CI runners (`card-layers-arc-runners`) | `infra/actions-runner-controller/runner-values-card-layers.yaml`, Application `arc-card-layers-runners` |

- Postgres: CloudNativePG, 1 instance on `csi-rbd-sc`. Nightly `pg_dump` to
  `/data/backups` on the data volume (14 kept).
- Data: one `csi-cephfs-sc` RWX PVC (`card-layers-data`) shared by web and worker:
  user workspaces, fonts / icons, the rembg model, backups. Kept on prune.
- Ingress: traefik, `letsencrypt-prod`, http-to-https redirect, gzip (except the
  job event stream).
- DNS: a proxied Cloudflare record (`pokemon` in `infra/cloudflare/public-apps.tf`).
  The router only forwards 80/443 from Cloudflare, so the DNS-only wildcard
  doesn't reach it. Cloudflare caps request bodies at 100 MB, so split larger zip
  imports.
- Mail: `mail.hostedemail.com:587` with STARTTLS, like Scrutiny and Pocket ID.

Don't `helm upgrade` or `helm uninstall` the release: Argo owns it, and uninstall
deletes the database.

## First install

1. Repo access for Argo: add a read-only deploy key to emcniece/card-layers and
   store the private half:
   `bao kv put -mount=homelab argocd/repo-card-layers sshPrivateKey=@key`
2. Runner token: fine-grained PAT, only emcniece/card-layers, Administration
   read/write:
   `bao kv put -mount=homelab arc-runners/card-layers-arc-github-secret github_token=...`
3. GHCR pull secret (a token with read:packages), as a dockerconfigjson:
   `bao kv put -mount=homelab card-layers/ghcr-pull .dockerconfigjson=@config.json`
4. App secrets, read by the pods as environment variables:
   `bao kv put -mount=homelab card-layers/card-layers-secrets CARD_LAYERS_SMTP_USER=... CARD_LAYERS_SMTP_PASSWORD=... CARD_LAYERS_MAIL_FROM='card-layers <...>'`
5. Merge this branch. Sync Application `card-layers` by hand (namespace and
   secrets), then `card-layers-app` (auto-sync is on; the first sync creates the
   database, runs the migrate hook, then starts web and worker). After a clean
   first sync, add `card-layers` to the auto-sync list in
   `argocd/apps/applicationset.yaml`.
6. Push the app repo's main once so CI publishes the first image.
7. Fonts and energy icons aren't in the image. Copy them onto the data volume from
   a checkout of the app repo that has them (`kubectl cp` needs a pod name, not
   `deploy/...`). Done 2026-12-24:
   ```sh
   POD=$(kubectl -n card-layers get pod -l app.kubernetes.io/component=worker -o jsonpath='{.items[0].metadata.name}')
   kubectl -n card-layers cp -c worker fonts/. $POD:/data/shared/fonts/
   kubectl -n card-layers cp -c worker assets/icons/. $POD:/data/shared/icons/
   ```
8. First admin invite:
   ```sh
   kubectl -n card-layers exec deploy/card-layers-web -- \
     card-layers-web create-invite --admin --email <you>
   ```

## Day to day

- New image: push to main in the app repo. CI tests, builds and pushes `:main`;
  Image Updater pins the new digest and Argo rolls web and worker (the migrate hook
  runs first).
- Logs: `kubectl -n card-layers logs deploy/card-layers-worker` (jobs),
  `deploy/card-layers-web`.
- Restore a backup: `pg_restore --clean --if-exists -d "$uri" /data/backups/<file>.dump`
  (uri from Secret `card-layers-pg-app`).
