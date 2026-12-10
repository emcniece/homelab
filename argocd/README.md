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

## Kubernetes version: decide this first

The cluster runs **k3s v1.25.12**. Argo CD 3.4-3.6 are tested only on
Kubernetes 1.32-1.37. The last release tested on 1.25 was **2.11**
(chart `argo/argo-cd` 6.x), which no longer gets security fixes.

The options:

1. **Upgrade k3s first (recommended).** 1.25 → 1.3x means one minor version
   at a time. It's overdue anyway: 1.25 has been end-of-life since late 2023.
2. **Install Argo CD 2.11 now**, and upgrade Argo along with k3s later. This
   works, but it puts an unpatched control plane next to cluster-admin
   credentials. Keep the UI LAN-only (it is: `*.lab.emc2.build`) if you do
   this.

Pick a chart version to match with `helm search repo argo/argo-cd --versions`
and pin it with `--version`.

## Bootstrap

```sh
# 1. LAN DNS: argocd.lab.emc2.build is in infra/cloudflare/lab-dns.tf
(cd infra/cloudflare && terraform apply)

# 2. Install Argo CD
helm repo add argo https://argoproj.github.io/argo-helm
helm upgrade --install argocd argo/argo-cd \
  --kube-context homelab -n argocd --create-namespace \
  --version <chart version> -f argocd/install/values.yaml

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
3. Once the app shows Synced and Healthy, turn on auto-sync. Add this to
   the ApplicationSet template, or per app with
   `argocd app set <name> --sync-policy automated --self-heal`:
   ```yaml
   syncPolicy:
     automated: { prune: false, selfHeal: true }
   ```
   Leave `prune` off until you trust it. With prune on, deleting a PVC
   manifest deletes the PVC.

Good first candidates are small, stateless apps: `searxng`, `homer`,
`heimdall`, `stegastamp`. Leave the WordPress sites and `immich` for last.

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
| Deployment/StatefulSet `spec.replicas` | so `kubectl scale` (emby, plex at 0) isn't reverted |

The Jobs stay in git as a record. Moving them to an `archive/` dir would make
the exclude globs unnecessary.

Gitignored Secrets (`secret.yaml`, `01-secret.yaml`, …) are invisible to Argo
and are never pruned, because Argo only deletes objects carrying its tracking
annotation. They keep being applied by hand until there's a secrets tool.

## Secrets (do before or alongside)

A few committed Secret manifests (in `apps/` and `infra/`) hold real values,
and this repo is public. Rotate those credentials, since anything committed
stays in git history. Then either gitignore those files like the others, or
move to SOPS + age (with the ksops plugin) or Sealed Secrets, so Argo can
manage Secrets too.

## Retiring the GitHub Actions deploy

After Argo is running:

- delete `.github/workflows/deploy.yaml`
- `kubectl delete -f ci/gh_actions/` and delete that dir
- remove the repo secrets `KUBERNETES_SECRET`, `TAILSCALE_OAUTH_CLIENT_ID`
  and `TAILSCALE_OAUTH_SECRET`, and revoke the Tailscale OAuth client

`wordpress-image.yaml` stays: CI builds images, Argo deploys manifests.

## Phase 2: infra/

`infra/` mixes Helm values, plain manifests, Terraform and scripts, so it
needs hand-written Applications, not a directory generator. In order:
cert-manager, metallb, traefik, ceph-csi, then the rest. Use sync waves
(`argocd.argoproj.io/sync-wave`) so CRDs and storage come before
apps. Argo CD itself stays a Helm install, or later becomes a self-managed
Application.
