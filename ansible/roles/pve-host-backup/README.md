# pve-host-backup

A nightly, encrypted backup of each Proxmox node's **own configuration** to
PBS, as backup group `host/<hostname>` in the `ceph-backup` datastore. PBS
already pushes that datastore to Backblaze B2 at 02:00 and to `ssd-backup`
hourly, so these backups get both copies without any extra job.

VM and container disks are not included. The cluster-wide vzdump job
already backs those up.

## What's in each backup

| Archive | Contents |
|---|---|
| `etc.pxar` | `/etc`: network config, SSH host keys, apt sources, `/etc/lvm/backup`, fstab, GRUB defaults. Not `/etc/pve`, a FUSE mount that `pxar` doesn't cross into: see `state.pxar` |
| `root.pxar` | `/root` |
| `usr-local.pxar` | `/usr/local` (e.g. `ceph-osd-autoheal`) |
| `var-lib-ceph.pxar` | `/var/lib/ceph`: MDS, MGR and bootstrap keyrings, monitor keyring. Leaves out the monitor store (a live copy can't be restored, and a rebuilt monitor resyncs) and the OSD tmpfs mounts (OSDs re-activate from their own disks) |
| `state.pxar` | `pve-cluster-config.db` (a consistent copy of the cluster database behind `/etc/pve`), `pveversion -v`, package selections, `lsblk`/`blkid`/partition tables, `pvs`/`vgs`/`lvs`, `ceph-volume lvm list`, `ip addr`/routes, guest list, crontabs |

That comes to about 15 MB per node, deduplicated by PBS. Retention:
7 daily, 4 weekly, 6 monthly.

## Schedule and alerts

* `pve-host-backup.timer` fires at 01:30, ±10 minutes. That's after the
  00:00 vzdump job and before PBS's 02:00 push to B2.
* `Persistent=true`: a node that was off at 01:30 catches up at boot.
* A failure sends a Pushbullet push, using the same token as
  `ceph-osd-autoheal`. Logs: `journalctl -u pve-host-backup`.
* Run one now: `systemctl start pve-host-backup`.

## Secrets

Both live in `/etc/pve/priv/host-backup/`. That directory is root-only and
replicated to every node by the cluster filesystem, so any surviving node
can read a dead node's backup.

| File | What |
|---|---|
| `token` | Secret of PBS API token `backup@pbs!host-backup`. Its only permission is `DatastoreBackup` on `/datastore/ceph-backup`: create backups, and read or prune the ones it owns |
| `enc.key` | Client-side encryption key (`proxmox-backup-client key create --kdf none`). **Without it the backups can't be read.** Keep a copy outside the cluster, in the password manager |

### One-time setup (done once for the whole cluster)

Run on pve1, as root. PBS is container 110 on pve1.

```sh
umask 077; D=/etc/pve/priv/host-backup; mkdir -p $D

# PBS API token, written straight to the file (never printed)
pct exec 110 -- proxmox-backup-manager user generate-token backup@pbs host-backup \
    --comment "nightly Proxmox host config backups (pve-host-backup)" --output-format json \
  | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["value"])' > $D/token
pct exec 110 -- proxmox-backup-manager acl update /datastore/ceph-backup DatastoreBackup \
    --auth-id 'backup@pbs!host-backup'

# Encryption key
T=$(mktemp -d); proxmox-backup-client key create --kdf none $T/enc.key
cp $T/enc.key $D/enc.key; shred -u $T/enc.key; rmdir $T
```

Then copy the contents of `/etc/pve/priv/host-backup/enc.key` into the
password manager. Run the playbook:

```sh
ansible-playbook playbooks/proxmox/provision-host-backup.yml
```

## Restore

From any node that is still in the cluster:

```sh
export PBS_REPOSITORY='backup@pbs!host-backup@192.168.11.33:ceph-backup'
export PBS_PASSWORD_FILE=/etc/pve/priv/host-backup/token
export PBS_FINGERPRINT=$(awk '/^pbs: pbs/{f=1} f&&$1=="fingerprint"{print $2;exit}' /etc/pve/storage.cfg)
K=/etc/pve/priv/host-backup/enc.key

proxmox-backup-client snapshot list host/pve3
S=host/pve3/<timestamp from the list>
proxmox-backup-client restore $S state.pxar /root/restore-pve3/state --keyfile $K
proxmox-backup-client restore $S etc.pxar  /root/restore-pve3/etc   --keyfile $K
# or browse interactively:
proxmox-backup-client catalog shell $S etc.pxar --keyfile $K
```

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
