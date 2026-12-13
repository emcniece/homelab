# Review: k3s-upgrade.sh

Reviewed 2026-12-09 against the live `homelab` cluster, the k3s release channels, and the GitHub release notes for the versions the script would actually install. The script is `infra/k3s-upgrade/k3s-upgrade.sh`.

The plan is the right shape for this cluster: one minor at a time from v1.25.12+k3s1 to 1.36, servers before agents, the systemd unit left alone, and a per-hop etcd snapshot. It will not get through hop 1 as written, and the containerd break is the v1.31 hop rather than v1.33.

## Where the cluster is

Three servers (k3s-01..03) and four agents (k3s-04..07), all on v1.25.12+k3s1 with containerd 1.7.1, Ubuntu 24.04, amd64. Channel latest is a real release for every minor from 1.26 through 1.36 (1.36 is v1.36.7+k3s1; 1.37 also exists).

The first `--plan` stops on kube-vip v0.5.12, which is below the script's 0.8.0 floor. That gate is right. Upgrade kube-vip before the first hop, and treat 0.8.0 as the floor for leaving 1.25. Check kube-vip's own matrix again around 1.29 and 1.32.

Servers are not DaemonSet-only:

- k3s-01 runs the only `local-path-provisioner`, plus one CoreDNS
- k3s-02 runs one CoreDNS
- k3s-03 runs the only `metrics-server`, plus one CoreDNS

CloudNativePG primaries, each with `disruptionsAllowed=0`:

- glyphdex on k3s-04
- utensil-maker on k3s-05
- belay on k3s-06

Other versions the gates look at: cert-manager v1.13.2 (one replica of controller, cainjector, and webhook), CloudNativePG 1.24.1 (one controller replica), MetalLB v0.13.9, Ceph CSI v3.15.0, Proxmox CSI v0.11.0. MetalLB and the CNPG validating webhooks are `failurePolicy: Fail`.

## What stops the first agent

`pods_on_node_ready` treats every non-Succeeded pod without `Ready=True` as fatal, then waits 15 minutes and fails the node. These pods are already Failed:

- k3s-04: three `wordpress-cron` jobs, and it is the first agent in sort order
- k3s-05: three more `wordpress-cron` jobs
- k3s-07: a Failed `jellyfin` and a Failed `ollama`

k3s-04 will take the new binary, come back Ready, and then the hop dies. `wait_until` throws away the error, so the message is only that pods did not become Ready. Delete those Failed pods first, or ignore `Failed` and `Succeeded` and require Ready only for `Running` pods.

## Resume can get stuck on the node you are recovering

`upgrade_node` refuses to continue unless every server is Ready, including the one being upgraded. After a server restart, a timeout, or a k3s that did not come back, the next run hits `control plane not healthy; not starting k3s-0N` and will not retry the restart or the health waits. The check has to ignore the node that is already in `swap`, or only require the other two servers.

A down server also makes the failure hard to see. Every `wait_until` discards stderr, and a bad etcd snapshot is discarded too (`>/dev/null 2>&1`). A TLS failure talking to `https://<node>:6443` looks like a two-minute timeout. k3s certificates usually include the node IP. Confirm that on k3s-02 before relying on it.

A multiline `die` (the PodDisruptionBudget message is one) inserts raw newlines into the tab-separated state file and can desync later steps.

## Containerd 2 is the v1.31 hop

`auto` drain compares the running `k3s ctr` with the staged binary. That part is sound. The version it will pick is not the containerd 2.0 introduction:

| Hop target | Release the script resolves | Containerd |
|---|---|---|
| v1.30 | v1.30.14+k3s2 | 1.7.27 |
| v1.31 | v1.31.14+k3s1 | 2.1.5 |
| v1.32 | v1.32.13+k3s1 | 2.1.5 |
| v1.33 | v1.33.13+k3s2 | 2.2.5 |

v1.31.5+k3s1 is the last 1.31 still on containerd 1.7. v1.31.6+k3s1 is the first with containerd 2.0. Channel latest skips that and goes 1.7 to 2.1 in one restart. Pin that single hop with `--version v1.31.6+k3s1`.

`--version` is sticky for the whole process, so it cannot be combined with `--all` or `--hops` greater than 1: the next minor fails the version check. After a pinned 1.31.6, the next run sees every node on minor 31 and starts 1.32. There is no second 1.31 patch hop. 1.32 is containerd 2.0 to 2.1, so `auto` will not drain again.

Read the log line `containerd v1.7 -> v2.0` before agents start. If that line says `v1.7 -> v1.7`, detection read the live socket and the drain will be skipped. `k3s ctr version` prints the client first and the server second; the script keeps the first `vX.Y`. A failed read becomes `?` and drains, which is the safe direction.

On that hop the script drains agents, and it will stop on purpose on k3s-04, k3s-05, and k3s-06 because of the CloudNativePG primaries. Promote or move them before the v1.31 hop. Earlier hops do not drain, on the assumption that a containerd 1.7 restart keeps containers. Check that on the first agent: k3s-04 is first and it hosts the glyphdex primary.

Servers are never drained on that hop either. Sort order upgrades k3s-01 first, which is also the node the etcd snapshot is written on. On the containerd 2 hop, local-path, metrics-server, and one CoreDNS are killed in place, because containerd 2 cannot restore 1.7 shims. There is no way to start with k3s-02.

## Gates that will not save you later

cert-manager v1.13.2 passes until the hop to 1.29 (`13 + 15`). That matches this install and then goes stale: after you upgrade cert-manager, `+15` still says "assumed good" well past that release's real matrix. CloudNativePG 1.24.1 is allowed through the v1.31 hop and only blocked at 1.32 (`24 + 7`), so the containerd break happens first. Upgrade the operator inside the overlap window, while the old and the new operator both still support the Kubernetes version you are on.

MetalLB v0.13.9 is printed as `info` and never blocks. Ceph CSI v3.15 and Proxmox CSI v0.11.0 are not checked at all. A storage break is worse than a webhook blip. Check those matrices before 1.29 and again before 1.32. MetalLB 0.14 changes CRD versions, so that upgrade is its own change, done between hops.

The removed-API check passes if `kubectl get --raw /metrics` fails, because the error is discarded. Helm manifests are only a partial net (they miss anything applied without Helm, and they only match a few beta groups). Run kubent or pluto before the 1.26, 1.29, and 1.32 hops.

Two workload notes the gates do not cover:

- Kubernetes 1.27 turns on `SeccompDefault`. A pod that then crash-loops does fail the per-node Ready wait. Watch the first agent of that hop before letting the rest proceed.
- The new k3s binary reconciles the packaged CoreDNS, local-path, and metrics-server manifests on first server start. The unit files stay put, which is what you want for `k3s-node.service` and for `--disable=traefik`.

## Rollback is thinner than the header says

The etcd snapshot is per hop and is the real rollback, and it stays on k3s-01 under `/var/lib/rancher/k3s/server/db/snapshots`. Copy it off the node as part of that step. Restoring one Proxmox snapshot of one server splits etcd. The three control-plane VMs have to go back together.

Those VM snapshots are taken once, under the state key `all`. Any existing `pre-k3s-upgrade-*` snapshot suppresses a new one, so a leftover from a failed attempt blocks a fresh rollback point. Across eleven hops that snapshot is also a rollback of local disks (local-path on k3s-01, anything pinned to a worker), which is a last resort for the k3s binary and a bad way to undo data written after the snapshot.

Single-node binary rollback (copy `/usr/local/lib/k3s-upgrade/k3s-<old>` back over `/usr/local/bin/k3s`) is safe only while the other servers are still on the old version. `do_cleanup` keeps that previous binary and the new one, and deletes the rest, after the hop verifies.

## What to keep

The hop sequence, servers before agents, the checksummed stage, leaving the systemd unit alone, the PDB stop, the local-volume warning, the cgroup v2 check before 1.35, the per-hop etcd snapshot, and the one-at-a-time quorum handling are all fit to keep. Default `--hops 1` is the right safety for eleven minors.

Do not run hop 1 until the Failed pods are cleared and kube-vip is upgraded. Do not run `--all` across v1.31.
