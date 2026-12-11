# Argo CD

Pull-based GitOps for `apps/`. Argo CD runs in the cluster and watches
`main` of this (public) repo, so nothing outside the cluster needs API-server
credentials. This replaces `.github/workflows/deploy.yaml`, which only ever
applied `apps/example/nginx.yaml` and now fails on every push.

```
argocd/
  install/values.yaml        Helm values for Argo CD itself (installed by hand)
  bootstrap/root.yaml        app-of-apps, applied once by hand
  apps/project.yaml          AppProject homelab-apps
  apps/applicationset.yaml   one Application per apps/<dir>
  apps/immich.yaml           Immich: Helm chart + apps/immich manifests
  apps/shared.yaml           apps/shared-pvcs.yaml
```

`infra/` is not covered yet. See "Phase 2" below.

## Versions

Argo CD v3.6.6, chart `argo/argo-cd` **10.20.9**, on k3s v1.36.7 (upgraded
2026-12-10, PR #19). Argo CD 3.6 supports Kubernetes 1.32-1.37.

## Bootstrap

```sh
# 1. LAN DNS: argocd.lab.emc2.build is in infra/cloudflare/lab-dns.tf
(cd infra/cloudflare && terraform apply)

# 2. Install Argo CD
helm repo add argo https://argoproj.github.io/argo-helm
helm upgrade --install argocd argo/argo-cd \
  --kube-context homelab -n argocd --create-namespace \
  --version 10.20.9 -f argocd/install/values.yaml

# 3. Admin password, then log in at https://argocd.lab.emc2.build
kubectl --context homelab -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d

# 4. Hand apps/ to Argo (this branch must be merged to main first)
kubectl --context homelab apply -f argocd/bootstrap/root.yaml
```

This creates the Applications but **syncs nothing**. Every app starts as
manual sync.

## Adopting the apps, one at a time

For each Application in the UI (or `argocd app diff <name>`):

1. Read the diff. Expect some drift from hand fixes made with `kubectl`.
   Where the cluster is right, commit that to git. Where git is right, sync.
2. Sync by hand.
3. Once the app shows Synced and Healthy, add its directory name to the
   auto-sync list in `templatePatch` in `apps/applicationset.yaml`. Setting
   auto-sync on the Application itself doesn't stick: the ApplicationSet
   owns it and puts the template back.
   Leave `prune` off until you trust it. With prune on, deleting a PVC
   manifest deletes the PVC.

Adoption log: every app is adopted and on auto-sync (self-heal on, prune
off). 2026-12-10: the 43 ApplicationSet apps (list in
`apps/applicationset.yaml`). 2026-12-11: `immich` and `apps-shared`, whose
auto-sync is set in their own Applications (`apps/immich.yaml`,
`apps/shared.yaml`) since no ApplicationSet owns them. subarr and plex were
removed on 2026-12-11. Immich's `install.sh`, `update.sh` and `uninstall.sh`
now refuse to run: change `apps/immich/values.yaml` or the chart version in
`apps/immich.yaml` and merge to main.

With prune off, removing a manifest from git leaves the live object behind,
and the app shows OutOfSync ("requires pruning"). Delete the object by hand
once the removal is merged. Delete it before the merge and self-heal
recreates it from main.

An object that's in git but not in the cluster shows as Missing, and a sync
creates it. Read those before syncing: it's often something retired by hand
whose manifest was never deleted.

### What the ApplicationSet leaves out, and why

| Excluded | Why |
|---|---|
| `*example*` files | placeholder Secrets; syncing them would overwrite real ones |
| `*-job.yaml`, `*-transfer.yaml` (28 Jobs) | one-off migration Jobs. `database-import-job.yaml` would re-import an old dump over a live DB |
| `apps/migration/` | only those Jobs |
| `apps/example/`, `whoami/`, `whoami-media/` | not deployed; the two whoami dirs define the same objects |
| `apps/immich/` | has its own Application (Helm chart + manifests) |
| Deployment/StatefulSet `spec.replicas` | so `kubectl scale` (emby at 0) isn't reverted |

The Jobs stay in git as a record. Moving them to an `archive/` dir would make
the exclude globs unnecessary.

## Secrets

Secret values live in OpenBao, not git (`infra/openbao/README.md`). Each app
has `externalsecret-<name>.yaml` files, which Argo syncs like any manifest;
External Secrets turns them into the real Secrets. Argo never touches those
Secrets: External Secrets owns them (ownerReference), and Argo only prunes
objects that carry its own tracking label.

External Secrets fills in defaults on every ExternalSecret, so Argo uses
server-side diff (`controller.diff.server.side` in `install/values.yaml`);
otherwise all 64 would show OutOfSync forever.

ExternalSecrets for namespaces deployed from other repos are in
`infra/external-secrets/secrets/` and stay applied by hand until Phase 2.

## The GitHub Actions deploy

Already retired (PR #20): `deploy.yaml`, `ci/gh_actions/` and the repo
secrets are gone. `wordpress-image.yaml` stays: CI builds images, Argo deploys
manifests.

## Phase 2: infra/

`infra/` mixes Helm values, plain manifests, Terraform and scripts, so it
needs hand-written Applications, not a directory generator. In order:
cert-manager, metallb, traefik, openbao + external-secrets, ceph-csi, then the rest. Use sync waves
(`argocd.argoproj.io/sync-wave`) so CRDs and storage come before
apps. Argo CD itself stays a Helm install, or later becomes a self-managed
Application.
