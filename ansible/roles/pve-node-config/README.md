# pve-node-config

Base configuration for the Proxmox nodes (pve1–pve4) that isn't owned by a
service role. Each part has its own tag.

## Ceph apt repo (`ceph-repo`)

Writes `/etc/apt/sources.list.d/ceph.sources` for `pve_ceph_release`
(`tentacle`, no-subscription). It only sets the repo. It doesn't install
packages or restart daemons, so a release upgrade still follows the Proxmox
guide. The Squid → Tentacle upgrade on 2026-12-16 is written up in Outline:
*Ceph Squid → Tentacle upgrade (2026-12-16)*.

## Bond hash policy (`bond`)

pve1 (`bond0`), pve2 and pve3 (`bond1`) each have a 4 × 2.5 GbE 802.3ad
bond to the USW Enterprise 24 PoE. The switch already hashes its LAGs on
source/destination IP and TCP/UDP port ("Load Balance Option 6"). The Linux
default, `layer2`, sent every flow between two given hosts out of one link,
capping Ceph host-to-host traffic at about 290 MB/s. With `layer3+4`, Ceph's
many connections spread over all four links.

The role:

- adds `bond-xmit-hash-policy layer3+4` after `bond-mode 802.3ad` in
  `/etc/network/interfaces`, keeping a backup copy; it refuses if the file
  has more than one bond.
- applies the policy to the running bond through
  `/sys/class/net/<bond>/bonding/xmit_hash_policy`. That changes it without
  taking the bond down. `ifreload -a` isn't used, because it might restart
  the bond and drop Ceph and corosync traffic.

`pve_bond_name` comes from `host_vars/`. pve4 has a single NIC and no bond,
so the bond tasks are skipped there.

## Ceph pool settings (`ceph-pools`)

Runs once, from the first host. It sets only the pool settings listed in
`pve_ceph_pool_settings`, and only where they differ:

| Pool | Setting | Why |
|------|---------|-----|
| `cephpool1` | `pg_num_min 256` | Stops the autoscaler shrinking it now the target is gone. |
| `cephpool1` | `target_size_bytes 0` | The old 30 TB target made the autoscaler reserve ~32% of the cluster for it and keep `cephfs_data` too small. |
| `cephfs_data` | `pg_num_min 128` | It holds ~2/3 of the data. At 32 PGs, each PG was ~300 GiB. |

`pg_num` itself isn't managed, so the autoscaler can still raise it. Ceph
refuses a `pg_num_min` above the current `pg_num`: on a new cluster, raise
`pg_num` first (`ceph osd pool set <pool> pg_num <n>`).

Temporary recovery tuning (mClock profile, `osd_max_backfills`, scrub flags)
doesn't belong here. Set it by hand for one job, and revert it afterwards.

## Running

```sh
ansible-playbook playbooks/proxmox/provision-node-config.yml --check --diff
ansible-playbook playbooks/proxmox/provision-node-config.yml
ansible-playbook playbooks/proxmox/provision-node-config.yml --tags bond
```
