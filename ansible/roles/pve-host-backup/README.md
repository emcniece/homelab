# pve-host-backup

A nightly, encrypted backup of each Proxmox node's **own configuration** to
PBS, as backup group `host/<hostname>` in the `ceph-backup` datastore. PBS
already pushes that datastore to Backblaze B2 at 07:00 and copies it to
`pve1-ssd-backup` hourly, so these backups get both copies without any extra
job.

VM and container disks are not included. The cluster-wide vzdump job
already backs those up.

## What's in each backup

| Archive | Contents |
|---|---|
| `etc.pxar` | `/etc`: network config, SSH host keys, apt sources, `/etc/lvm/backup`, fstab, GRUB defaults. Not `/etc/pve`, a FUSE mount that `pxar` doesn't cross into: see `state.pxar` |
| `root.pxar` | `/root` |
| `usr-local.pxar` | `/usr/local` (e.g. `ceph-osd-autoheal`) |
| `var-lib-ceph.pxar` | `/var/lib/ceph`: MDS, MGR and bootstrap keyrings, monitor keyring. Leaves out the monitor store (a live copy can't be restored, and a rebuilt monitor resyncs) and the OSD tmpfs mounts (OSDs re-activate from their own disks) |
| `state.pxar` | `pve-cluster-config.db` (a consistent copy of the cluster database behind `/etc/pve`), `etc-pve/` (the same content as plain files: VM/CT configs, `storage.cfg`, `priv/`), `pveversion -v`, package selections, `lsblk`/`blkid`/partition tables, `pvs`/`vgs`/`lvs`, `ceph-volume lvm list`, `ip addr`/routes, guest list, crontabs |

That comes to about 15 MB per node, deduplicated by PBS. Retention:
7 daily, 4 weekly, 6 monthly.

## Schedule and alerts

* `pve-host-backup.timer` fires at 22:45, ±10 minutes. That's after the
  21:00 vzdump job and before GC of `ceph-backup` (23:15). PBS's B2 push
  of VMs is 07:00 (see Outline *Backup & Restore Operations*).
* `Persistent=true`: a node that was off at 22:45 catches up at boot.
* A failure sends a Pushbullet push, using the same token as
  `ceph-osd-autoheal`. Logs: `journalctl -u pve-host-backup`.
* Run one now: `systemctl start pve-host-backup`.

## Secrets

Both are under `/etc/pve/priv`, which is root-only and replicated to every
node by the cluster filesystem, so any surviving node can read a dead
node's backup.

| File | What |
|---|---|
| `/etc/pve/priv/storage/pbs.pw` | Password of `backup@pbs`, the account Proxmox's `pbs` storage (the vzdump job) already uses. Reused here, so there's nothing to create. Backups are owned by `backup@pbs`, like the VM backups |
| `/etc/pve/priv/host-backup/enc.key` | Client-side encryption key (`proxmox-backup-client key create --kdf none`). **Without it the backups can't be read.** Keep a copy outside the cluster, in the password manager |

### One-time setup (done once for the whole cluster)

Create the encryption key on any node, as root:

```sh
umask 077; mkdir -p /etc/pve/priv/host-backup
T=$(mktemp -d); proxmox-backup-client key create --kdf none $T/enc.key
cp $T/enc.key /etc/pve/priv/host-backup/enc.key; shred -u $T/enc.key; rmdir $T
```

Then copy the contents of `/etc/pve/priv/host-backup/enc.key` into the
password manager. Run the playbook:

```sh
ansible-playbook playbooks/proxmox/provision-host-backup.yml
```

## Restore

From any node that is still in the cluster:

```sh
export PBS_REPOSITORY='backup@pbs@192.168.11.33:ceph-backup'
export PBS_PASSWORD_FILE=/etc/pve/priv/storage/pbs.pw
export PBS_FINGERPRINT=$(awk '/^pbs: pbs/{f=1} f&&$1=="fingerprint"{print $2;exit}' /etc/pve/storage.cfg)
K=/etc/pve/priv/host-backup/enc.key

proxmox-backup-client snapshot list host/pve3
S=host/pve3/<timestamp from the list>
proxmox-backup-client restore $S state.pxar /root/restore-pve3/state --keyfile $K
proxmox-backup-client restore $S etc.pxar  /root/restore-pve3/etc   --keyfile $K
# or browse interactively:
proxmox-backup-client catalog shell $S etc.pxar --keyfile $K
```

### Restoring one VM or container config

The `etc-pve/` folder in `state.pxar` is `/etc/pve` as plain files. Each
node's guest configs are under `etc-pve/nodes/<node>/qemu-server/` (VMs) and
`.../lxc/` (containers). Any node's backup includes every node's configs,
because `/etc/pve` is cluster-wide.

```sh
proxmox-backup-client catalog shell $S state.pxar --keyfile $K
#   cd etc-pve/nodes/pve3/qemu-server
#   ls
#   find 116.conf --select
#   restore-selected /root/restore-pve3
cp /root/restore-pve3/etc-pve/nodes/pve3/qemu-server/116.conf /etc/pve/nodes/pve3/qemu-server/116.conf
```

`/etc/pve` is live and cluster-wide: copy a file back only after checking
it with `diff`, and only while that guest is stopped.

### Why `/etc/pve` isn't in `etc.pxar`

`/etc/pve` is a FUSE view of the cluster database, so a file-by-file read
of it isn't a consistent snapshot. Instead the backup keeps a consistent
database copy, plus the plain-file copy above for convenience.

* **One dead node:** it rejoins the cluster, and `/etc/pve` comes back
  from the other nodes.
* **Every node lost:** on a fresh install, stop `pve-cluster`, put
  `pve-cluster-config.db` back at `/var/lib/pve-cluster/config.db`, and
  restore `/etc/corosync` from `etc.pxar`. Then start `pve-cluster`.
* **Links from `/etc` into `/etc/pve`:** `/etc/ceph/ceph.conf` and
  `/etc/cron.d/vzdump` restore as links pointing into `/etc/pve`. They
  only work once `/etc/pve` is back.
* **The encryption key is inside the backup:** `enc.key` is in `priv/`, so
  a backup can't recover its own key. After a total loss, the only copy is
  the one in the password manager.

### Rebuilding a dead node

1. Reinstall Proxmox VE with the same hostname and IP. Take them from
   `etc/hostname`, `etc/hosts` and `etc/network/interfaces` in the
   restored backup.
2. Copy back `/etc/network/interfaces`, then `/etc/ssh/ssh_host_*`. Keeping
   the host keys avoids known-hosts warnings on every other machine.
3. Remove the dead node from the cluster (`pvecm delnode <name>` on a
   healthy node), then join the new one (`pvecm add <existing node IP>`).
   `/etc/pve` comes back from the cluster, `priv/` included.
4. Ceph OSD hosts: `ceph-volume lvm activate --all` brings the OSDs back
   from their own disks. Recreate MON/MGR/MDS with `pveceph mon create` and
   so on. Compare with `ceph-volume.json` in the backup.
5. Run the Ansible playbooks for that node: scrutiny, outline-mirror,
   ceph-autoheal, and this one.
6. Anything else, such as crontabs, `/root` or `/usr/local`, restores from
   the matching archive. `dpkg-selections.txt` and `apt-manual.txt` list
   the packages that were installed.
