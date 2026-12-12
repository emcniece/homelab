# ceph-csi: Helm charts to the Ceph-CSI Operator

Status: **done** 2026-12-12 (PRs #44, #49, #50, #51). The cutover window was 38 seconds; verification is below the plan. Remove the safety snapshots after a day (step 11).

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
| Drivers | Helm charts 3.18.2 with the `-rocky9` image (PRs #42, #47), rendered by Argo CD apps `infra-ceph-csi-rbd` / `infra-ceph-csi-cephfs` into namespaces `ceph-csi-rbd` / `ceph-csi-cephfs` |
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
  differs (`cephcsi:v3.18.1`), so pin it to `v3.18.2-rocky9` with an imageSet ConfigMap.
  Every image is then already cached on the nodes, which keeps the cutover short.
- **CPU level:** the default cephcsi images from 3.18 on need x86-64-v3 (AVX2). The hosts
  behind k3s-04, k3s-05 and k3s-06 (Xeon E5-2696 v2, X5650) don't have it, and the 3.18.2
  rollout crash-looped on 2026-12-11 (fixed in PR #47). Always use the
  `-rocky9` tag (x86-64-v2), and check that it exists for every future version.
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
   - `ConfigMap ceph-csi-images` with `plugin: quay.io/cephcsi/cephcsi:v3.18.2-rocky9`. Sidecars are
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
   Then take the safety snapshots (see **Safety snapshots** below) and check the counts
   before going on.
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
11. **Remove the safety snapshots** once everything has run cleanly for a day (see below).

**Rollback (any step up to 8):** delete the two Driver CRs (remove the CSIDriver
annotation first so the operator doesn't touch the CSIDrivers), then put the Helm
apps back: `git revert` the cutover PR and sync. Argo recreates the chart DaemonSets and
Deployments from 3.18.2. A rendered copy of both charts is kept outside the repo as a last resort.

## Safety snapshots

The plan never touches volume data: every Ceph PV is `Retain`, and the cutover only
swaps the driver pods. The snapshots are insurance against a mistake nobody foresaw.
Run these on pve1 after step 1, before any driver pod is deleted.

```bash
S=pre-operator-$(date +%Y%m%d)
SUBVOLS=$(ceph fs subvolume ls cephfs csi --format json | python3 -c 'import sys,json; print(" ".join(d["name"] for d in json.load(sys.stdin)))')
IMAGES=$(rbd ls cephpool1 | grep '^csi-vol-')

# Take them (a few seconds each; copy-on-write, so almost no space at first)
for i in $IMAGES;  do rbd snap create "cephpool1/$i@$S"; done
for v in $SUBVOLS; do ceph fs subvolume snapshot create cephfs "$v" "$S" --group_name csi; done

# Check: expect 35 and 59 (one per PV; compare with kubectl get pv)
for i in $IMAGES;  do rbd snap ls "cephpool1/$i" | grep -c " $S "; done | paste -sd+ | bc
for v in $SUBVOLS; do ceph fs subvolume snapshot ls cephfs "$v" csi | grep -c "\"$S\""; done | paste -sd+ | bc
```

- **Crash-consistent only:** each snapshot is what the disk held at that instant, like a
  power cut. Databases (MySQL, MariaDB, CNPG Postgres) recover from that the same way they
  recover from a crash. That's fine for a safety net; it's not a backup.
- **Space:** nothing at first. Data that's overwritten or deleted while a snapshot exists
  stays in Ceph until the snapshot is removed. At current write rates (about 1 MiB/s) a
  day costs a few GiB at most; a big media delete would be held in full. The cluster has
  101 TiB raw free.
- **While they exist, don't free volumes:** don't patch Released PVs to `Delete`. ceph-csi
  can't remove an RBD image or a CephFS subvolume cleanly while it has a snapshot.
- **Restoring one volume:** stop the workload (scale to 0) first.
  - RBD: `rbd snap rollback cephpool1/<image>@$S`. The image must not be mapped anywhere.
  - CephFS: copy files back from the snapshot. It's visible read-only at
    `<subvolume path>/.snap/_${S}_<id>/` on any CephFS mount, and
    `ceph fs subvolume getpath cephfs <subvol> csi` gives the path. Or clone it into a
    new subvolume: `ceph fs subvolume snapshot clone cephfs <subvol> $S <new> --group_name csi --target_group_name csi`.
- **Remove them** (step 11), with the same `S`, `IMAGES` and `SUBVOLS`:

```bash
for i in $IMAGES;  do rbd snap rm "cephpool1/$i@$S"; done
for v in $SUBVOLS; do ceph fs subvolume snapshot rm cephfs "$v" "$S" --group_name csi; done
```

Snapshots that existed before this one are left alone. One is known:
`vm-109-disk-1@pre-k3s-upgrade-20261209`, a Proxmox VM disk from the k3s upgrade, not a CSI volume.

## Afterwards

- Argo CD docs and `argocd/README.md`: the ceph-csi row moves to the operator.
- Upgrades: change `install.yaml` (operator) and `ceph-csi-images` (driver) one minor at a time, as before.

## Result (2026-12-12)

- **Window:** 38 s, from deleting the Helm workloads to the operator's 4/4 nodeplugins and
  3/3 controllers per driver being Ready. No pod was stuck.
- **Pods:** all on `cephcsi:v3.18.2-rocky9` plus the pinned sidecars, with no restarts.
  The CSIDrivers were adopted in place: `seLinuxMount: true` and the ownerref annotation set.
- **Tests that passed:**
  - New RBD and CephFS volumes provisioned, mounted and written on k3s-05 (Xeon X5650) and k3s-07.
  - Online expansion from 1Gi to 2Gi on both drivers.
  - Patch-to-Delete removed the PVs and their Ceph data.
  - heimdall restarted onto k3s-04 with its existing CephFS volume.
  - scrutiny-web moved k3s-06 to k3s-04 with its existing RBD volume (detach and attach went through the new driver).
  - Jellyfin was untouched.
- **Difference from the charts:** the operator passes topology domain labels to the RBD
  nodeplugin only, not to CephFS. No Ceph PV has node affinity, so nothing uses them.
- **Cleanup:**
  - Removed: the Helm release secrets, the chart ServiceAccounts, Roles, ClusterRoles and bindings, and the metrics Services.
  - Kept: the namespaces, client secrets and ExternalSecrets (the PVs need them), and the old ConfigMaps (rollback reference; delete them with the snapshots).
