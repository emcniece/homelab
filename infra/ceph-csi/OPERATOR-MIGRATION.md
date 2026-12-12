# ceph-csi: Helm charts to the Ceph-CSI Operator

Status: **plan**, written 2026-12-11. Nothing in this file has been done yet.

The ceph-csi Helm charts are deprecated in 3.18 and removed in 3.19 (ceph/ceph-csi#6512).
This plan moves the two drivers (`rbd.csi.ceph.com`, `cephfs.csi.ceph.com`) to
[ceph-csi-operator](https://github.com/ceph/ceph-csi-operator) v1.1.0. Existing PVs,
StorageClasses, secrets and kernel mounts stay as they are.

Upstream guide: https://ceph.github.io/ceph-csi-operator/migration/ (thin: no CSIDriver
handover, no Helm-specific steps). The details below come from the v1.1.0 source and
this cluster.

## Starting point (2026-12-11)

| | Now |
|---|---|
| Drivers | Helm charts 3.18.2 (PR #42), rendered by Argo CD apps `infra-ceph-csi-rbd` / `infra-ceph-csi-cephfs` into namespaces `ceph-csi-rbd` / `ceph-csi-cephfs` |
| clusterID | `1ba546be-dc2f-48d2-b3dd-b232d0877403` (in both StorageClasses and every PV's `volumeAttributes`) |
| Secrets | `ceph-csi-rbd/csi-rbd-secret`, `ceph-csi-cephfs/csi-cephfs-secret`, from OpenBao through the ExternalSecrets in `externalsecrets.yaml`. Every PV references them by namespace, and these fields are immutable. |
| StorageClasses | `csi-rbd-sc`, `csi-cephfs-sc`, created by the charts. `reclaimPolicy` and `parameters` are immutable. |
| Encryption / KMS | Not used (no `encrypted` parameter). The `ceph-csi-encryption-kms-config` ConfigMaps are empty chart defaults. |
| Nodes | Ubuntu 24.04, AppArmor, **no SELinux**; kubelet at `/var/lib/kubelet` |
| Old operator | v0.2.0 in `ceph-csi-operator-system`, installed by hand in 2025 (`kubectl create -f install.yaml`). It has failed since then with "Desired name already in use by a different CSI Driver". Argo CD app `infra-ceph-csi` still applies its `v1alpha1` Driver, CephConnection and ClientProfile CRs (from `ceph-osi-operator-resources.yaml`), with clusterID `storage`. |
| Argo CD | No finalizers on any of these Applications, prune off everywhere. Deleting an Application, or removing it from git, leaves its objects running. |

## What v1.1.0 does (from the source, `internal/controller/driver_controller.go`)

- **CSIDriver ownership:** the operator refuses to work if a CSIDriver with the same name
  exists without the annotation `csi.ceph.io/ownerref: {"Namespace":"<ns>","Name":"<driver CR name>"}`.
  With the annotation it **adopts** the object (CreateOrUpdate) and sets
  `podInfoOnMount: true`, `attachRequired: true`, `fsGroupPolicy: File` (all as today) and
  `seLinuxMount: true`. `seLinuxMount` is mutable, and kubelet ignores it on nodes without
  SELinux, so this has no effect here. The CSIDriver never needs to be deleted.
- **Default images** match the 3.18.2 chart's sidecars exactly (provisioner 6.3.0,
  attacher 4.13.0, resizer 2.2.1, snapshotter 8.6.0, registrar 2.18.0). Only the plugin
  differs (`cephcsi:v3.18.1`), so pin it to `v3.18.2` with an imageSet ConfigMap. Every
  image is then already cached on the nodes, which keeps the cutover short.
- **API:** v1.x serves only `csi.ceph.io/v1`. The `v1alpha1` CRDs and CRs from v0.2.0
  can't be upgraded in place; delete them and create new ones.
- **ClientProfile name = clusterID.** The new ClientProfile must be named
  `1ba546be-dc2f-48d2-b3dd-b232d0877403`.
- **Secret RBAC:** the operator's ctrlplugin and nodeplugin ClusterRoles can read secrets
  cluster-wide, so the secrets stay in `ceph-csi-rbd` and `ceph-csi-cephfs`.

## Phase 0: remove the dead v0.2.0 operator (PR, no effect on volumes)

If it stays, it takes over the moment the Helm drivers go and deploys its own drivers
with old images and the wrong clusterID (`storage`).

1. Git: drop `ceph-osi-operator-resources.yaml` from the `infra-ceph-csi` include in
   `argocd/tools/gen-infra-apps.py` and delete the file. Regenerate and merge.
2. Live (prune is off, so this is manual):
   - `kubectl -n ceph-csi-operator-system delete driver.csi.ceph.io --all`, then the same for cephconnection and clientprofile.
     The v0.2.0 operator never created any workloads, so there is nothing to cascade.
   - Delete the v0.2.0 operator Deployment and its RBAC, ConfigMap `ceph-csi-config`
     (clusterID `storage`), and the five `*.csi.ceph.io` CRDs.
   - Keep the namespace: v1.1.0 installs into it.
3. Check: Helm drivers untouched, `kubectl get csidriver` unchanged.

## Phase 1: install operator v1.1.0, no drivers yet (PR, no effect on volumes)

1. Vendor `deploy/all-in-one/install.yaml` from tag v1.1.0 into `infra/ceph-csi-operator/`.
2. Add `infra/ceph-csi-operator/config.yaml`:
   - `ConfigMap ceph-csi-images` with `plugin: quay.io/cephcsi/cephcsi:v3.18.2`. Sidecars are
     the same as the defaults; list them anyway so an operator upgrade can't change them silently.
   - `OperatorConfig` with `driverSpecDefaults.imageSet.name: ceph-csi-images`.
   - `CephConnection ceph-connection`: monitors 192.168.10.3/4/6:6789.
   - `ClientProfile 1ba546be-dc2f-48d2-b3dd-b232d0877403`: `cephConnectionRef: ceph-connection`,
     `cephFs.subVolumeGroup: csi`, `rbd.radosNamespace: ""`.
3. New Argo CD app `infra-ceph-csi-operator` (generator), `ServerSideApply=true` because the CRDs are large.
   Auto-sync can wait until after the cutover.
4. Check: operator pod Running and its log clean. No Driver CRs exist, so it creates no workloads.

## Phase 2: cutover (one sitting, about 10 minutes)

**What breaks during it:** for about 1–3 minutes no new CephFS/RBD volume can be
provisioned, mounted or expanded. Pods that are already running keep their mounts:
kernel CephFS and krbd mounts don't depend on the plugin pods, which the three
rolling upgrades on 2026-12-11 showed. A pod that starts during the window waits and
retries.

Before you start: PR #42 merged and healthy; no PVC Pending; no deploys in flight.

1. **Quiet the cluster:** `kubectl -n kube-system patch cronjob descheduler -p '{"spec":{"suspend":true}}'`.
2. **Git (PR, merge it first, then do the rest by hand):**
   - Remove `infra-ceph-csi-rbd` and `infra-ceph-csi-cephfs` from the generator.
   - Add `infra/ceph-csi-operator/storageclasses.yaml` with both StorageClasses **byte-for-byte
     as live** (clusterID, pool/fsName, all `*-secret-name/namespace` pairs including
     controller-publish, `imageFeatures: layering`, `fstype: ext4`, `reclaimPolicy: Retain`,
     `allowVolumeExpansion`), so Argo adopts them with no diff.
   - Add `infra/ceph-csi-operator/drivers.yaml` with the two `Driver` CRs (`csi.ceph.io/v1`):
     `nodePlugin.topology.domainLabels` region/zone (as the charts had), `cephFsClientType: kernel`,
     `controllerPlugin.replicas: 3`, `deployCsiAddons: false`.
   - Keep `infra-ceph-csi` (the ExternalSecrets in the two old namespaces).
3. **Delete the two old Applications** (no finalizer, so the objects stay):
   `kubectl -n argocd delete application infra-ceph-csi-rbd infra-ceph-csi-cephfs`.
4. **Sync `infra-ceph-csi-operator`.** The Driver CRs are created but blocked: the
   CSIDrivers aren't annotated yet, so the operator changes nothing.
5. **Window starts:** delete the Helm workloads only:
   `kubectl -n ceph-csi-rbd delete ds,deploy -l release=ceph-csi-rbd` and the same for cephfs.
   Keep namespaces, secrets, ExternalSecrets, ConfigMaps, StorageClasses, CSIDrivers.
6. **Hand over the CSIDrivers:**
   `kubectl annotate csidriver rbd.csi.ceph.com csi.ceph.io/ownerref='{"Namespace":"ceph-csi-operator-system","Name":"rbd.csi.ceph.com"}'`
   (and the same for cephfs). Then touch each Driver CR (add any annotation) so the
   operator reconciles right away instead of waiting out its error backoff.
7. **Window ends** when the operator's nodeplugin DaemonSets are Ready on all 4 nodes and
   the controller Deployments are Ready. Check CSIDriver annotations and `seLinuxMount: true`.
8. **Verify:**
   - Smoke test: new RBD and CephFS PVCs on one node, write to them, delete them, then patch
     the Released PVs to Delete and confirm the image, subvolume and journal entries are gone.
   - Restart one pod that uses an existing CephFS PVC and one that uses an RBD PVC (low-stakes,
     for example heimdall), to prove NodeStage works with the old secrets.
   - Jellyfin playback untouched.
9. **Clean up:** the Helm release secrets (`sh.helm.release.v1.*`) and the leftover chart
   ServiceAccounts, Roles and ClusterRoles in/for `ceph-csi-rbd` and `ceph-csi-cephfs`.
   The namespaces stay for good because the PVs reference their secrets.
10. Unsuspend the descheduler. Turn on auto-sync for `infra-ceph-csi-operator`.

**Rollback (any step up to 8):** delete the two Driver CRs (remove the CSIDriver
annotation first so the operator doesn't touch the CSIDrivers), then put the Helm
apps back: `git revert` the cutover PR and sync. Argo recreates the chart DaemonSets and
Deployments from 3.18.2. A rendered copy of both charts is kept outside the repo as a last resort.

## Afterwards

- Argo CD docs and `argocd/README.md`: the ceph-csi row moves to the operator.
- Upgrades: change `install.yaml` (operator) and `ceph-csi-images` (driver) one minor at a time, as before.
