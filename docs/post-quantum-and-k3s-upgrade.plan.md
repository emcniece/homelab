# Post-quantum crypto and the k3s upgrade

Status (2026-12-10): **section 2, the k3s upgrade, is done**, except the final
hop to 1.37. Sections 2.8, 3 and 4 are still open.

- k3s went from v1.25.12 to **v1.36.7+k3s1** (go1.26.11, containerd 2.3.7) on
  2026-12-10, through `infra/k3s-upgrade/k3s-upgrade.sh` (PR #19). The hop log
  and lessons learned are in the Outline runbook "Runbook: k3s upgrade
  v1.25 → v1.36". The last hop to v1.37 wasn't taken; it's optional.
- Add-ons moved along with it: kube-vip v1.3.2, cert-manager v1.21.3, MetalLB
  v0.15.3 and CloudNativePG 1.30.2.
- The 2.7 crypto check passes. On 2026-12-10 the API (VIP :6443), etcd peer
  (k3s-01 :2380) and kubelet (k3s-04 :10250) all negotiated
  `X25519MLKEM768` over TLS 1.3, tested with OpenSSL 4.1. Certificate
  signatures are still `ecdsa_secp256r1_sha256` (the P-256 cluster CA, 2.8).

The plan below is kept as written on 2026-12-02. Version numbers and "now"
columns describe the cluster before the upgrade.

## Why

On 2026-12-01 the NSA published an advisory telling operators to move to
ML-KEM and ML-DSA "immediately". It also asks for an inventory of anything
CNSA doesn't approve, including elliptic curves other than P-384/P-521 and
EdDSA. Filippo Valsorda's reading (https://words.filippo.io/nsa-advisory/)
is that 256-bit curves (P-256, X25519, Ed25519) are probably broken or much
weaker than believed, by a classical attack. That is his inference; the
advisory doesn't say it outright. He suggests:

1. Use hybrid post-quantum key exchange (X25519MLKEM768) everywhere.
2. Get ready to require ML-DSA, or RSA-3072/P-384, for authentication.
3. OpenSSH 10.6 with `ssh-mldsa44-ed25519` keys.

Key exchange matters most. Traffic recorded now can be decrypted later,
whereas a weak signature only helps an active attacker at the time of the
connection.

## Inventory (measured 2026-12-02)

| Area | Now | Status | Action | Section |
|---|---|---|---|---|
| Traefik TLS (`*.lab.emc2.build`, `id.emc2.build`) | X25519MLKEM768; Let's Encrypt **RSA-2048** certs | key exchange OK, cert legacy | cert-manager upgrade, then `privateKey` RSA-3072 or ECDSA-384 on all 76 Certificates | 3 |
| Cloudflare edge (`emc2.build`) | X25519MLKEM768; ECDSA P-256 edge cert | Cloudflare's job | none | — |
| cert-manager | v1.13.2 (2023) → **v1.21.3** (2026-12-10) | done | section 3 (key types) still open | 3 |
| k3s | was v1.25.12+k3s1; **v1.36.7+k3s1** since 2026-12-10 (go1.26.11, containerd 2.3.7), cluster CA **P-256** | **done**: API, kubelet and etcd negotiate X25519MLKEM768 | optional hop to 1.37; CA (2.8) | 2 |
| SSH, k3s nodes | OpenSSH 9.6p1; kex `sntrup761x25519` (PQ); host key Ed25519 | kex OK | OpenSSH 10.6 when Ubuntu ships it; ML-DSA host keys | 4 |
| SSH, Proxmox | OpenSSH 10.0p2; kex `mlkem768x25519`; host key Ed25519 | kex OK | 10.6 + ML-DSA host keys when Debian ships it | 4 |
| SSH client keys | `emc_sshkey`, `github_rsa` are ssh-rsa | check sizes | `ssh-mldsa44-ed25519` keys, roll out, retire RSA | 4 |
| Tailscale | WireGuard (Curve25519), no PQ mode | can't change | track upstream; keep TLS/SSH inside the tunnel | — |
| cloudflared, Pocket ID token signing | not checked | — | check | 4 |

## 2. k3s: v1.25.12 → v1.37.2

### 2.1 Current cluster

- 3 servers, embedded etcd: k3s-01/02/03 (192.168.10.38-40), tainted
  `node-role.kubernetes.io/master=true:NoSchedule`.
- 4 agents: k3s-04..07 (192.168.10.41-44). k3s-07 is the GPU node on pve4.
- API VIP 192.168.10.30 from **kube-vip v0.5.12** (DaemonSet, ARP, leader
  election). Every agent and kubeconfig points at the VIP.
- All nodes run Ubuntu 24.04, kernel 7.0, **cgroup v2**. The OS work in
  `infra/k3s-os-upgrade/` was finished 2026-11-13.
- Not installed with the k3s install script:
  - servers run `k3s.service` with flags in `ExecStart`:
    `--flannel-iface=eth0 --node-ip=… --node-taint … --tls-san 192.168.10.30 --disable servicelb --disable traefik`
  - agents run **`k3s-node.service`**, with the **join token in plain text in
    `ExecStart`**
  - no `/etc/rancher/k3s/config.yaml`, no `registries.yaml`, no custom
    containerd template
- etcd is 423 MB, with snapshots on k3s-01. `/` has 12-13 GB free on servers.
- Disabled bundled components: servicelb (MetalLB instead) and traefik
  (Helm chart in `traefik-system`). Still bundled: CoreDNS, local-path,
  metrics-server.
- Only one deprecated API is still called: MetalLB's controller watches
  `metallb.io/v1beta1 AddressPool` (a CRD, not core). Our manifests already
  use `IPAddressPool`/`L2Advertisement`.
- Pods with local-path volumes are pinned to a node and go down with it:
  `dev-registry` and `glyphdex-arc-registry-mirror` (k3s-04), the deluge and
  sabnzbd incomplete-download volumes (k3s-04, k3s-06), createsleeprepeat
  mysql/wp.
- PDBs that block a drain: the CNPG primaries `belay-pg`, `glyphdex-pg` and
  `utensil-maker-pg`. The OS-upgrade script already prints the switchover
  commands.

### 2.2 Constraints

- **Control plane: one minor at a time.** Kubernetes doesn't support skipping
  minors on kube-apiserver or etcd. There are 12 hops, each to the **latest
  patch** of that minor:

  | Hop | k3s | Notes |
  |---|---|---|
  | 1 | v1.26.15+k3s1 | `flowcontrol/v1beta1` and `autoscaling/v2beta2` removed (we don't use them) |
  | 2 | v1.27.16+k3s1 | `storage.k8s.io/v1beta1 CSIStorageCapacity` removed |
  | 3 | v1.28.15+k3s1 | kubelet may lag the API server by 3 minors from here on (was 2) |
  | 4 | v1.29.15+k3s1 | `flowcontrol/v1beta2` removed |
  | 5 | v1.30.14+k3s2 | |
  | 6 | v1.31.14+k3s1 | |
  | 7 | v1.32.13+k3s1 | `flowcontrol/v1beta3` removed |
  | 8 | v1.33.13+k3s2 | |
  | 9 | v1.34.13+k3s1 | |
  | 10 | v1.35.10+k3s1 | kubelet refuses cgroup v1 by default (we're on v2) |
  | 11 | v1.36.6+k3s1 | |
  | 12 | v1.37.2+k3s1 | current `stable` channel |

  Before each hop, read that minor's k3s release notes
  (https://docs.k3s.io/release-notes/) and the Kubernetes "urgent upgrade
  notes". The table lists only what I know applies; it isn't complete.
  Bundled etcd and containerd (currently 1.7.1, 2.x later) change underneath.
  Taking every hop at its last patch is what keeps etcd's own upgrade path
  supported.
- **Agents can lag.** From 1.28 on, the kubelet can be 3 minors behind the
  API server (2 before that). Agents therefore only need upgrading at
  **1.27, 1.30, 1.33, 1.36, 1.37**: 5 rounds instead of 12. Servers always go
  first.
- **Add-ons must be ready before the API they depend on changes.** Upgrade
  them at the points below, not all at the end.

### 2.3 Add-ons

| Add-on | Now | When | Why |
|---|---|---|---|
| kube-vip | v0.5.12 | **before hop 1** | It holds the API VIP. If it breaks, every agent loses the API. Move to a current release with the same env settings and test VIP failover (stop the leader's k3s, the VIP should move) |
| cert-manager | v1.13.2 | before hop 4, then again near 1.35 | Each release supports a limited range of k8s versions. Follow its upgrade notes; it may need several steps. Also needed for section 3 |
| MetalLB | v0.13.9 | before hop 4 | Old; still watches the deprecated `AddressPool`. Upgrade to the current release (manifests in `infra/metallb/` are already current) |
| CloudNativePG | 1.24.1 | before hop 7 | Supported k8s range. Upgrade the operator; the clusters roll their instances |
| kube-state-metrics | v2.9.2 | around hop 4 | Older KSM reads removed APIs and misses new ones |
| Prometheus | v2.45.0 | any time | not blocking |
| Grafana | `latest` | any time | pin a version |
| ceph-csi 3.15, proxmox-csi 0.11, Traefik 3.5.3 (chart 37.1.2), ARC 0.14.2, Tailscale 1.102.4, metrics-server/CoreDNS/local-path (bundled with k3s) | — | before hops 9-12 | Check each one's supported k8s range when you get there |

### 2.4 How: a resumable script, like the OS upgrade

(Built: `infra/k3s-upgrade/k3s-upgrade.sh`, PR #19.)

Add `infra/k3s-upgrade/k3s-upgrade.sh`, reusing the scaffolding of
`k3s-os-upgrade.sh`: state file, resume, `--plan`, `--yes`, the PDB/CNPG
pre-check, Proxmox snapshots and `systemd-run` jobs. Usage would be
`k3s-upgrade.sh --to v1.26.15+k3s1 [--servers|--agents] [node …]`.

**Not system-upgrade-controller (SUC).** SUC needs Plans and a controller
that itself has to stay compatible across 12 hops. It also gives no Proxmox
snapshot or CNPG handling, and the units here aren't standard. A script we
already trust is the smaller step.

**Not the install script.** It would create `k3s-agent.service` next to the
existing `k3s-node.service`, so two agents would fight. Replacing the binary
keeps the units as they are.

Phases per node:

```
precheck → backup (once per hop, see 2.6) → drain → vm-snapshot → binary → restart → verify → uncordon
```

The script **refuses to start a hop** until that hop's backup set (2.6) exists,
has been copied off the cluster and passes its checksum check. `--plan` shows
the backup and rollback status for each hop.

- **precheck**
  - Node Ready, and for servers all 3 etcd members healthy.
  - Planned version is exactly one minor above the current server version
    (servers), or within the skew limit (agents).
  - Servers: none ahead. Agents: all servers already on the target.
  - Enough free disk space.
- **backup** (once per hop, before the first server): the full set in 2.6.
- **drain**: same PDB logic as the OS script. Servers carry only DaemonSets
  because of the taint, so draining them is quick.
- **vm-snapshot**: Proxmox snapshot `pre-k3s-<version>`. For agents, take it
  only on the first hop of a session; it's optional.
- **binary**
  - Download `k3s` and `sha256sum-amd64.txt` from the GitHub release to the
    workstation, verify the checksum, then copy to the node.
  - On the node, keep each version side by side as
    `/usr/local/bin/k3s-<version>`. `/usr/local/bin/k3s` is a symlink to the
    one in use. Reverting the binary means pointing the symlink back.
    Keep the last three versions (~70 MB each).
- **restart**: `systemctl restart k3s` or `k3s-node`.
- **verify**
  - `kubectl get node` shows the new kubelet version and Ready.
  - Servers: etcd member healthy, `/readyz` OK through the VIP.
  - All pods on the node Ready.
- **uncordon**, then wait `SETTLE_SECONDS`.

Order within a hop: k3s-01, k3s-02, k3s-03. At most one server is down at a
time, so etcd keeps quorum (2 of 3). Start with whichever server is **not**
the current kube-vip leader, to avoid an extra VIP move.

Time: a server hop takes about 10 min per node, plus ~15 min for the backup
set and 30 min of watching afterwards, so ~75 min per hop and ~15 h for 12
hops. An agent round is ~10-15 min per node (k3s-04 takes longer
because of CNPG switchovers and local-path pods), so ~1 h per round and
~5 h for 5 rounds. Plan for 6-8 sessions, with at most 2-3 hops each.

### 2.5 Clean up as we go (hop 1)

- Move the flags and the join token from the systemd units into
  `/etc/rancher/k3s/config.yaml` (mode 600) on every node. The token in the
  agent units can be read by anyone with `systemctl cat` access on those
  nodes.
- Optionally rotate the join token afterwards:
  `k3s token rotate` (1.28+). Do it after hop 3, when the command exists.
- Add the config files to Ansible (a `k3s-node` role) so new nodes match.

### 2.6 Backups and reversion at every hop

Every version step, whether a server hop (1-12) or an agent round, has its
own backup set and a written way back. Nothing moves forward until both
exist.

#### What can and can't be reverted

- **Servers can't be downgraded by swapping the binary back.** The new
  kube-apiserver rewrites objects in newer storage versions, and the bundled
  etcd may update its data format. The way back for a server hop is **restore
  the etcd snapshot together with the old binary on all three servers**. It
  loses every cluster change made after the snapshot.
- **Agents can be downgraded by swapping the binary back.** The kubelet
  holds no cluster state, and the older kubelet is still within the skew
  limit.
- **Never roll back just one server's Proxmox VM snapshot into a running
  cluster.** Its etcd member would rejoin with old Raft state and can corrupt
  or wedge the cluster. Use VM snapshots only to recover a VM that won't
  boot. If you roll back the server VMs, roll back all three and then run
  the etcd restore below.
- **App data isn't touched by k3s.** It lives on Ceph RBD/CephFS and in the
  CNPG volumes, which no k3s hop changes. Two caveats:
  - Restoring an **agent** VM snapshot also reverts that VM's local-path
    volumes: `dev-registry` and the ARC registry mirror on k3s-04, and the
    deluge/sabnzbd incomplete downloads on k3s-04 and k3s-06.
  - CNPG keeps its own backups (below).

#### One-time, before hop 1

1. **Save the server token.** Restoring a snapshot onto a rebuilt server
   needs the original token (`/var/lib/rancher/k3s/server/token`), because
   the snapshot's bootstrap data is encrypted with it. Store it in
   `ansible/group_vars/…/vault.yml` (Ansible Vault). Never put it in git in
   plain text.
2. **Back up `server/tls` and `server/cred`** from k3s-01 (the CA keys and
   the encryption config). Put them in the same vault or in an encrypted
   archive off-cluster. Without them, a restore onto rebuilt VMs means new
   CAs and broken kubeconfigs.
3. **Rehearse a restore.** Clone the k3s-01 VM in Proxmox onto an isolated
   bridge with no route to the LAN, so it can't reach the real etcd members.
   On the clone:
   - `k3s server --cluster-reset --cluster-reset-restore-path=<latest snapshot>`
   - start k3s
   - `kubectl get nodes,pods -A` against the clone's local API should show
     the cluster's objects

   Then destroy the clone. Write the exact commands and timings into
   `infra/k3s-upgrade/RESTORE.md`. If the rehearsal fails, stop: nothing
   below can be relied on.
4. **Agree on a change freeze for each hop window.** While a hop is in
   progress:
   - no `kubectl apply` or Helm upgrades
   - scale the ARC runner sets to 0, so CI doesn't write to the cluster

   Anything done during the window is lost if the hop is rolled back.

#### Backup set, taken before every hop

The script takes all of these in the `backup` phase, writes them to
`BACKUP_DIR/<hop version>/` on the workstation, and also copies them to a
second place: PBS or a NAS share, so they're off the cluster and off the
laptop. The last step writes a `MANIFEST.sha256`. The hop doesn't start
until the copy is verified against that manifest.

| # | What | How | Why |
|---|---|---|---|
| B1 | etcd snapshot | `k3s etcd-snapshot save --name pre-<version>` on k3s-01, then `k3s etcd-snapshot ls` to confirm it, then copy the file off the node | the server-hop rollback |
| B2 | Proxmox snapshots of **all three** servers | `qm snapshot <vmid> pre-k3s-<version>`, taken back to back after B1 | recover a VM that won't boot (see the rule above) |
| B3 | Current k3s binary | already on each node as `k3s-<old version>`; the workstation keeps the checksum-verified download too | binary reversion |
| B4 | Node config | `/etc/rancher/k3s/config.yaml` and the systemd unit from every node | in case a hop changes flags |
| B5 | Resource dump | for every API resource except Secrets: `kubectl get -A -o yaml` into one file per resource type; also `kubectl get crd -o yaml` | diff before/after, and recover single objects without a full restore |
| B6 | Helm state | `helm list -A` plus `helm get values/manifest` for every release | add-on rollback (`helm rollback`) and reference |
| B7 | Database backups | belay-pg and utensil-maker-pg: an on-demand CNPG `Backup` to their Backblaze B2 stores (both have barman and nightly ScheduledBackups); wait for `completed`. **glyphdex-pg has no backup configured:** `pg_dumpall` from its primary to `BACKUP_DIR`, and give it a barman store before hop 1. Immich's Postgres isn't CNPG-managed: `pg_dumpall` it too | the databases are the data a bad hop could hurt most |
| B8 | Agent VM snapshots | `qm snapshot` for each agent, **only on agent rounds** | agent node won't boot |

On-node retention: keep the last 3 `pre-*` etcd snapshots (~420 MB each; the
servers have 12-13 GB free). Keep every hop's full set off the cluster until
the migration is finished and has run cleanly for 2 weeks.

#### Go/no-go checks after each node and each hop

Check these after every node, and again after the whole hop. If any fails,
stop and decide: fix forward or revert.

- Node `Ready` with the new kubelet version, and all its pods `Ready`.
- Servers: all 3 etcd members healthy (`k3s etcd-snapshot ls` works,
  `/readyz?verbose` passes through the VIP), and the VIP answers from every
  server.
- `kubectl get --raw /metrics | grep apiserver_requested_deprecated_apis` is
  unchanged or smaller.
- Cluster-wide: no new `CrashLoopBackOff`; every Ingress returns its normal
  status. Use a curl loop over the hosts in `apps/*/ingress*.yaml`. The
  script saves the baseline result in B5.
- Watch it for at least 30 minutes before starting the next hop. After an
  agent round, wait until the next day.

#### Reversion by where it failed

| Failure point | Revert |
|---|---|
| **A server, before its restart finished** (download, checksum or swap failed) | Point the symlink back to `k3s-<old>`, `systemctl restart k3s`. Nothing in the cluster has changed |
| **The first server is on the new version and unhealthy; the other two are still old** | Stop k3s on that server. Point its binary back. Remove it from etcd (`kubectl delete node`; if needed, remove the member using the bundled etcdctl from a healthy server). Wipe `/var/lib/rancher/k3s/server/db` on it and start it so it rejoins as a fresh member. The other two kept quorum and never ran the new version, so no snapshot restore is needed |
| **Two or three servers are on the new version, or the cluster misbehaves after the hop** | **Full server rollback:** (1) stop k3s on all three servers. (2) Point all three binaries back to `k3s-<old>`. (3) On k3s-01, run `k3s server --cluster-reset --cluster-reset-restore-path=<B1 snapshot>` and wait for "reset successful". (4) On k3s-02 and k3s-03, move `server/db` aside, then start k3s so they rejoin. (5) Start k3s-01 normally. (6) Restart the agents (`systemctl restart k3s-node`) so they reconnect. (7) Run the go/no-go checks, and diff against B5 |
| **A server VM won't boot** | Roll back that VM's B2 snapshot **only if the cluster already went back to B1** (row above). Otherwise rebuild it as a fresh member: install the old binary, restore B4, wipe `db`, and join with the token |
| **An agent is unhealthy after its round** | Point the symlink back to the old version, `systemctl restart k3s-node`. The older kubelet is still within skew, so this is safe |
| **An agent VM won't boot** | Roll back its B8 snapshot (agents hold no etcd state). Local-path volumes on it go back to snapshot time |
| **An add-on upgrade broke** (kube-vip, cert-manager, MetalLB, CNPG, …) | `helm rollback <release> <rev>` from B6, or reapply the old manifests from git. **CRDs aren't rolled back by Helm.** If the new version changed a CRD's stored version, put the old CRD back from B5. Do every add-on upgrade as its own change, with its own B5 and B6, **not** in the same window as a k3s hop |
| **kube-vip broke and the VIP is gone** | Agents and kubectl lose the API. Point kubectl directly at a server (`https://192.168.10.38:6443`), roll back the DaemonSet from B5/B6, and confirm the VIP comes back |
| **Data damage found after the fact** | Restore that app's volume or database from B7 or Ceph snapshots. Don't roll back etcd for an app-data problem |

Reverting one hop goes back exactly one hop. To go back further, you'd
restore an earlier B1 snapshot with that hop's binary, and every cluster
change since then would be lost. That's why each hop gets its own window and
freeze, and why you don't start the next hop until the current one has
passed its checks.

Once the migration has run cleanly for 2 weeks, clean up:

- delete the `pre-k3s-*` Proxmox snapshots (thin-LVM snapshots keep growing)
- delete the old `k3s-<version>` binaries except the last one
- delete the on-node `pre-*` etcd snapshots
- keep the off-cluster sets for hops 1 and 12

### 2.7 Done when (the crypto part)

- `kubectl version` shows v1.37.2+k3s1 and a Go version of 1.24 or later.
  Go 1.24+ offers X25519MLKEM768 by default.
- These all report `Negotiated TLS1.3 group: X25519MLKEM768`:
  ```sh
  openssl s_client -connect 192.168.10.30:6443 -groups X25519MLKEM768 </dev/null 2>/dev/null | grep group   # API
  openssl s_client -connect 192.168.10.38:2380  -groups X25519MLKEM768 </dev/null 2>/dev/null | grep group   # etcd peer
  openssl s_client -connect 192.168.10.41:10250 -groups X25519MLKEM768 </dev/null 2>/dev/null | grep group   # kubelet
  ```
  If one doesn't, that component pins its curve preferences. Check its TLS
  flags before going further.

### 2.8 Afterwards: cluster CA (optional, disruptive)

The k3s CA is P-256. `k3s certificate rotate-ca` can switch to CAs you
generate yourself (RSA-3072 or P-384). This needs:

- every node restarted
- service-account tokens reissued
- kubeconfigs redistributed

As far as I know, k3s still issues its **leaf** certificates as P-256
whatever the CA is, so this fixes only half of it. Check the k3s version in
use at the time before planning. Do this last, and only if the advisory's
concern holds up.

## 3. Web certificates (cert-manager)

1. Upgrade cert-manager (see 2.3).
2. Add `privateKey: {algorithm: RSA, size: 3072, rotationPolicy: Always}`
   to the Certificates and Ingress annotations. ECDSA 384 is the other
   option, but RSA-3072 is the safer choice for old clients.
3. Renew: `cmctl renew --all -A`. That's 76 Certificates, so watch Let's
   Encrypt rate limits (50 per registered domain per week); spread them over
   a few days if needed.
4. Later, switch to ML-DSA certificates once Let's Encrypt and browsers
   support them.

## 4. SSH and the rest

- Check your key sizes: `ssh-keygen -lf ~/.ssh/emc_sshkey.pub`. If they're
  2048-bit, they count as legacy.
- When OpenSSH 10.6 is on the Mac and the servers:
  - `ssh-keygen -t mldsa44-ed25519` (check the exact `-t` name in 10.6)
  - deploy the new key with Ansible and UDM `10-ssh-authorized-keys.sh`
  - add ML-DSA host keys
  - drop RSA and ECDSA-256 host keys
- Check `cloudflared` (tunnel PQ status in its logs and metrics) and the
  Pocket ID OIDC signing key algorithm.
