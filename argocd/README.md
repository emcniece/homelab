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
  apps/moneymaker.yaml       moneymaker, deployed from its own repo (see below)
  apps/minutes.yaml          minutes, deployed from its own (public) repo, same pattern
  apps/glyphdex-app.yaml     glyphdex chart, deployed from its own (private) repo
  apps/infra-project.yaml    AppProject homelab-infra (cluster-scoped kinds allowed)
  apps/infra-*.yaml          one Application per infra/ component (Phase 2)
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

## Apps deployed from their own repos

`moneymaker` moved out of `apps/` on 2026-12-11. Its manifests live in
`k8s/` of github.com/emcniece/moneymaker (private), and `apps/moneymaker.yaml`
deploys them:

- **AppProject `moneymaker`:** that repo only, the `moneymaker` namespace
  only, and no cluster-scoped kinds but `Namespace`. A merge in the app repo
  can't touch anything else.
- **Repo access:** a read-only GitHub deploy key. The private key is in
  OpenBao at `homelab/argocd/repo-moneymaker` (key `sshPrivateKey`), and the
  ExternalSecret `repo-moneymaker` turns it into an Argo repository Secret
  scoped to the project.
- **ApplicationSet `moneymaker`** (one list element) generates the
  Application, with the same name as before, so Argo's tracking annotations
  still matched and nothing was re-created at the move.

Cluster-side pieces stay here: the runners (`infra/actions-runner-controller`),
the SMS webhook tunnel's Terraform (`infra/cloudflare/sms-webhook.tf`), the
Grafana dashboards (`infra/monitoring/dashboards/moneymaker`) and
`infra/argocd-image-updater/imageupdater-moneymaker.yaml`.

`minutes` moved the same way on 2026-12-11 (`apps/minutes.yaml`): its app, CI runners, BuildKit daemon,
ExternalSecrets and Grafana dashboard ConfigMap come from `deploy/homelab` and `deploy/grafana` of
github.com/LangfordOGSociety/minutes. The repo is public, so there is no deploy key; the AppProject
`minutes` limits it to the `minutes`, `arc-runners` and `monitoring` namespaces. Images are not
updated by Image Updater: that repo's CI commits the tags after waiting out any live meeting capture.

`glyphdex` chart moved the same way on 2026-12-12 (`apps/glyphdex-app.yaml`):
`deploy/k8s/glyphdex` of github.com/emcniece/Glyphdex (private), values
`values-homelab.yaml`, release name `glyphdex`. AppProject `glyphdex` is that
repo and the `glyphdex` namespace only. The read-only deploy key is in OpenBao
at `homelab/argocd/repo-glyphdex` (ExternalSecret `repo-glyphdex`). What stays
under `apps/glyphdex` (Application `glyphdex`, from the directory
ApplicationSet): the ExternalSecrets and the database tunnel. Image pins are
`infra/argocd-image-updater/imageupdater-glyphdex.yaml` (Helm parameters
`image.pins.*`, not Kustomize). Postgres is not pinned.

To add another repo the same way, copy `apps/moneymaker.yaml`: new deploy key
(`gh repo deploy-key add --repo <repo> <key>.pub`, read-only), the private key in OpenBao, and
a project limited to the app's namespace.

## Image deploys: Argo CD Image Updater

Argo deploys manifests from git, but some apps run a moving tag (`:latest`)
that CI pushes on every merge. Their deploy used to be a GitHub Actions job
running `kubectl rollout restart` with a long-lived ServiceAccount token.
Argo CD Image Updater (`infra/argocd-image-updater/`) replaces that from
inside the cluster:

1. Every 2 minutes it reads the digest behind each tracked tag (GHCR
   credentials: `ghcr-pull` in `argocd`, from OpenBao).
2. When it changes, it writes the digest into the Application (write-back
   `argocd`: nothing is committed). Kustomize apps get
   `spec.source.kustomize.images`. Helm apps get
   `spec.source.helm.parameters`.
3. Argo auto-syncs, and every workload using that image rolls.

What it tracks is one `ImageUpdater` resource per app,
`infra/argocd-image-updater/imageupdater-<app>.yaml`. Currently:
`moneymaker` (the engine image only, not OpenD) and `glyphdex` (the five
app images, not Postgres or Ollama). Whatever owns the Application must
leave that write-back field alone, or it reverts the digest. For an
ApplicationSet that's `ignoreApplicationDifferences` (see
`apps/moneymaker.yaml` and `apps/glyphdex-app.yaml`). A plain Application
in `apps/` doesn't work, because the root app would reset it.

The pinned digest lives in the Application, not git. If the Application is
recreated, pods fall back to the tag until the next check re-pins it.
Status: `kubectl -n argocd get imageupdater` and
`kubectl -n argocd logs deploy/argocd-image-updater-controller`.

## Phase 2: infra/ (adopted 2026-12-11)

Each `infra/` component has an Application in `apps/infra-*.yaml`, project
`homelab-infra`, generated by `tools/gen-infra-apps.py` (edit its table and
regenerate). Self-heal on, prune off, same as the apps.

| Application | Source |
|---|---|
| `infra-metallb`, `infra-kube-vip`, `infra-coredns`, `infra-cnpg-config` | the matching `infra/` dir |
| `infra-descheduler` | descheduler chart 0.37.0 + `infra/descheduler/values.yaml` (added 2026-12-11; see the values file for the policy) |
| `infra-device-plugins` | `infra/amd-gpu-device-plugin` + `infra/generic-device-plugin` |
| `infra-traefik` | traefik chart 37.1.2 + `traefik-values.yaml`, and the top level of `infra/traefik` (not `cert-manager.yaml` or the values files) |
| `infra-openbao` | openbao chart 0.30.8 + `values.yaml`, and `infra/openbao` |
| `infra-external-secrets` | external-secrets chart 2.15.0 + `values.yaml`, and `infra/external-secrets` (recursive) |
| `infra-ceph-csi-operator` | Ceph-CSI Operator v1.1.0 (`install.yaml`, vendored upstream) + `config.yaml` (images `v3.18.2-rocky9`: the default ones need x86-64-v3, which k3s-04..06 lack; CephConnection; ClientProfile named after the clusterID) + `drivers.yaml` + `storageclasses.yaml`. Replaced the ceph-csi Helm charts; see `infra/ceph-csi/OPERATOR-MIGRATION.md`. |
| `infra-ceph-csi` | `externalsecrets.yaml` (the Ceph client secrets for both drivers) |
| `infra-proxmox-csi`, `infra-tailscale`, `infra-monitoring`, `infra-monitoring-ceph-mgr` | the kustomizations |
| `infra-arc` | gha-runner-scale-set-controller 0.14.2 + `controller-values.yaml`, and the manifests in `infra/actions-runner-controller` |
| `arc-<name>-runners` | gha-runner-scale-set 0.14.2 + `runner-values-<name>.yaml` (trailwave-e2e: trailwave's file, then the e2e one) |
| `infra-argocd-image-updater` | argocd-image-updater chart 1.5.1 + `values.yaml`, and the manifests in `infra/argocd-image-updater` (added 2026-12-11; see "Image deploys" below) |

**Helm releases:** Argo CD renders the charts with the same release names, so
it adopted the objects Helm created. The Helm release records (`helm list`) are
now stale: **don't run `helm upgrade` on these**. Change the chart version in
the Application or the values file, and merge.

**Not under Argo CD:**
- **cert-manager.** The install is hand-patched (custom selectors, hostNetwork,
  moved metrics ports) and upgraded with `infra/cert-manager/build.sh`, whose
  output is gitignored. `infra/traefik/cert-manager.yaml` is the stale 2025
  original; don't apply it.
- **Operators installed from upstream release manifests:** MetalLB itself
  (v0.15.3), CloudNativePG (1.30.2), and the ARC and Traefik CRDs. Their
  configuration is managed (pools, operator config, charts), the operators
  aren't. `infra/k3s-upgrade/k3s-upgrade.sh` gates their versions.
- **Argo CD itself** (Helm, `install/values.yaml`).
- **k3s addons** (CoreDNS, metrics-server, local-path, the old `vip` addons).
- **Terraform** (`infra/cloudflare`), scripts, `infra/k3s/server-config.yaml`.
- **The ceph-mgr Endpoints**: Argo CD excludes Endpoints by default; apply
  `infra/monitoring/ceph-mgr` with kubectl after changing them.

**Exceptions:**
- **`arc-trailwave-runners`:** the hand deploy of 2026-11-24 (`minRunners: 2`,
  lower CPU requests) was replaced by `runner-values-trailwave.yaml` on
  2026-12-11. To keep an app on manual sync, add it to `AUTO_EXCLUDE` in
  `tools/gen-infra-apps.py` and regenerate.
- **Runner `values-hash`:** the runner Applications ignore
  `actions.github.com/values-hash` and set `controllerServiceAccount`, because
  the chart's `lookup` of the controller is empty under `helm template`.

**Fixed while adopting:**
- The two ClusterIssuers were DNS-01 only live; git now matches. HTTP-01 can't
  work since port 80 only answers Cloudflare.
- Four October 2025 Traefik files that never matched the cluster were removed
  (in git history before 2026-12-12 under `infra/traefik/legacy/`). Syncing
  them would have added competing routes for the WordPress sites; their live
  leftovers were deleted on 2026-12-11.
- The ceph-csi values pin `CSIDriver.seLinuxMount: false` to match the live
  CSIDrivers.

**Ceph StorageClasses use `reclaimPolicy: Retain`** (2026-12-11). Deleting a
PVC leaves its PV `Released` and the Ceph image or subvolume in place. To free
the space once you're sure, switch that PV back to `Delete` and ceph-csi
removes the PV, the image or subvolume, and its journal entries (tested
2026-12-11):

```sh
kubectl get pv | grep Released
kubectl patch pv <pv-name> -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
```

Don't delete the PV and then `rbd rm` the image by hand: that leaves stale
entries in ceph-csi's journal (`csi.volumes.default`). To restore instead,
bind a new PVC to the Released PV (clear `spec.claimRef`, set the PVC's
`volumeName`). `reclaimPolicy` can't be changed on
an existing StorageClass: delete the StorageClass and let Argo CD recreate it
(PVs and PVCs that already exist are not affected).

**Syncing by hand:** a sync started by patching `.operation` ignores the
Application's `syncOptions` unless you repeat them in the operation (the CLI
and UI do this for you). Without `ServerSideApply=true`, External Secrets'
two largest CRDs fail with "metadata.annotations: Too long".
