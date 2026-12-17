# k8s-pv-backup

A nightly, encrypted backup of the Kubernetes Ceph volumes (ceph-csi RBD
images and CephFS subvolumes) to PBS, taken from the Ceph side on pve1. No
agent runs in the cluster. Full operations and restore runbook: Outline,
*Backup & Restore Operations*.

## What it does

For every `csi-vol-*` RBD image in `cephpool1` and every subvolume in the
CephFS group `csi`, it reads the PVC namespace and name that ceph-csi stores
on the volume, skips the volumes in `k8s_pv_backup_exclude`, and then:

| Kind | Snapshot | Read through | Archive |
|------|----------|--------------|---------|
| RBD | `rbd snap create <image>@k8s-pv-backup` | `rbd-nbd map --read-only` (userspace librbd) | `disk.img` |
| CephFS | `ceph fs subvolume snapshot create` | a private read-only `ceph-fuse` mount of `/volumes/csi` | `data.pxar` (`--change-detection-mode metadata`: only files whose metadata changed are re-read) |

Each backup is crash-consistent, like a power cut, which databases recover
from. Snapshots, mappings and the fuse mount are removed afterwards, also
on failure.

* **Target:** datastore `pve1-ssd-backup`, PBS namespace `k8s`, group
  `host/pv-<namespace>-<pvc>`.
* **Encryption:** the same client key as `pve-host-backup`
  (`/etc/pve/priv/host-backup/enc.key`, copy in the password manager).
* **Schedule:** `k8s-pv-backup.timer`, 00:30. That's after vzdump (21:00),
  host backups (22:45), GC of `ceph-backup` (23:15) and the k3s etcd
  snapshot (00:00). Typical run ~5h. B2 pushes are later (`b2-push-vms`
  07:00, `b2-push-k8s` 14:00) so they don't contend for Ceph/SSD.
* **Retention:** 14 daily, 8 weekly, 12 monthly. "Daily" keeps the
  newest backup of each day, so extra manual runs replace that day's backup.
* **Alerts:** Pushbullet on any failed volume. Log:
  `journalctl -u k8s-pv-backup`.

### Why not the host's kernel clients

On 2026-12-12, reading a CephFS snapshot through pve1's kernel mount
(`/mnt/pve/cephfs/.../.snap`) hit a kernel client bug: a `ceph_fill_trace`
warning, an empty backup, then a hung mount. After that every kernel Ceph
client teardown on pve1 (RBD unmap, CephFS unmount) hung until a reboot,
and PBS's own datastore disks use that kernel RBD client. So the backup
reads only through userspace clients (`ceph-fuse`, `rbd-nbd`), which can't
wedge the kernel's Ceph state.

## Usage

```sh
systemctl start k8s-pv-backup                       # full run now
ONLY="planka/* immich/*" /usr/local/sbin/k8s-pv-backup   # some volumes
```

## Restore

Stop the workload first, then on pve1:

```sh
k8s-pv-restore <namespace>/<pvc>             # list backups
k8s-pv-restore <namespace>/<pvc> <time>      # restore in place (asks for the PVC name)
```

* **RBD:** refuses while the image has watchers, maps it read-write with
  `rbd-nbd` and writes the image back.
* **CephFS:** moves the current contents aside to
  `.k8s-pv-restore-old-<time>/` inside the volume, then restores. Delete
  that folder once the app checks out.
* **PVC gone:** create a PVC with the same namespace, name and storage
  class (at least the same size) first. Backups follow the PVC name, not
  the Ceph volume ID.
* **Single files:** `proxmox-backup-client catalog shell` (CephFS) or
  `proxmox-backup-client map` (RBD), with `--ns k8s --keyfile <enc.key>`.

Rehearsed 2026-12-12 on scratch RBD and CephFS volumes: checksums,
ownership and symlinks matched after restoring over deliberately damaged
data.

## Deploy

```sh
ansible-playbook playbooks/proxmox/provision-k8s-pv-backup.yml
```

It needs `/etc/pve/priv/storage/pbs.pw`, the encryption key and the Ceph
admin keyring on pve1. It installs `proxmox-backup-client`, `ceph-fuse` and
`rbd-nbd` and loads the `nbd` module.
