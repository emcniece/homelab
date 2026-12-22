# files: LAN network drive (SMB)

A guest SMB share on CephFS for moving files between Linux, macOS and Windows.

| | |
|---|---|
| Share | `shared` (200Gi CephFS PVC `files/files-shared`, expandable) |
| Access | guest, no password, read/write, LAN only |
| Stable address | `192.168.10.94` (MetalLB) = `files.lab.emc2.build` |
| Bonjour name | `files.local` (shown as **files** in Finder / Nautilus / Dolphin) |
| Image | `ghcr.io/servercontainers/samba` (smbd, nmbd, avahi, wsdd2) |

```bash
kubectl --context homelab apply -f apps/files/
```

DNS: `files.lab.emc2.build` is in Cloudflare (`infra/cloudflare/lab-dns.tf`),
which Pi-hole and pods use. Clients on 192.168.1.x ask the UDM, whose
`*.lab.emc2.build` wildcard points at Traefik (192.168.10.91), so the UDM also
needs a local DNS record `files.lab.emc2.build -> 192.168.10.94` (in the UniFi
Network controller's local DNS records, next to pve1-4).

## Connecting

| OS | How |
|---|---|
| macOS | Finder sidebar, Network, **files**; or Go > Connect to Server, `smb://files.lab.emc2.build/shared`, Connect as Guest |
| Linux (GNOME/KDE) | Files, Other Locations / Network, **files**; or `smb://files.lab.emc2.build/shared` |
| Linux (fstab) | `//files.lab.emc2.build/shared /mnt/files cifs guest,uid=1000,gid=1000,vers=3.1.1,_netdev,nofail 0 0` (needs `cifs-utils`) |
| Windows | Map network drive, `\\files.lab.emc2.build\shared` (see the guest caveat below) |

## Discovery: how it works and its limits

mDNS (Bonjour/Avahi) and WS-Discovery are link-local multicast, so the pod uses
`hostNetwork: true` to announce on the node's 192.168.10.x LAN. Clients sit on
192.168.1.x. The UDM's mDNS reflector copies Bonjour between the two (Home
Assistant's advert already crossed this way before the share was added), so
**macOS and Linux discover the share automatically**. Checked from a Mac on
192.168.1.x on 2026-12-22: `files` shows under `_smb._tcp`, and a guest mount could
write files.

**Windows "Network" discovery only works on 192.168.10.x.** The Explorer
Network view uses WS-Discovery (UDP 3702 multicast), and the UDM doesn't reflect
it. From 192.168.1.x, map the drive by name instead. Windows 10/11 can resolve `.local`
names over mDNS, so `\\files.local\shared` should also work (not tested).

Bonjour gives the node IP that the pod is on, and it follows the pod if the pod
moves. The MetalLB IP and DNS name stay the same: use them for fstab and mapped drives.

## Windows and guest access

By default, Windows 10/11 refuse unauthenticated guest SMB logons, and Windows 11 24H2 and
later also require SMB signing, which a guest session can't do. Windows shows
"You can't access this shared folder because your organization's security
policies block unauthenticated guest access". On each Windows client, in an
admin PowerShell:

```powershell
Set-SmbClientConfiguration -EnableInsecureGuestLogons $true -RequireSecuritySignature $false -Force
```

(Group Policy equivalent: *Lanman Workstation > Enable insecure guest logons* =
Enabled, and *Microsoft network client: Digitally sign communications (always)*
= Disabled.) If you'd rather not weaken Windows clients, the alternative is a
shared login: add `ACCOUNT_<user>` from an OpenBao-backed ExternalSecret and drop
`guest only` from the share.

## Design notes

- **Pod placement**: worker nodes only, not the control plane and not k3s-07 (where wolf
  already uses hostNetwork). The pod binds 445, 137-139, 5353, 3702 and 5357 on its
  node, so `replicas: 1` with `Recreate`. smbd/nmbd answer only on `lo,eth0`
  (`bind interfaces only`), not on cni0/flannel.
- **Permissions**: guests map to `nobody` (65534). An init container chowns the
  volume root to 65534, and `force user/group = nobody` keeps every file owned by
  it. Masks are 0664 for files and 2775 for dirs.
- **`wide links = no`** on the share (the image sets it to yes globally).
- **Config env quirk**: `SAMBA_GLOBAL_CONFIG_<key>=<value>` takes the key from
  the variable name (`_SPACE_` becomes a space). The entrypoint word-splits `env`, so values
  can't contain spaces (hence `interfaces = lo,eth0`).
- **Backups**: the PVC isn't covered by the PBS VM backups (CephFS lives in
  Ceph, not in a VM disk). Treat it as a transfer area, not the only copy.
- **Not internet-facing**: never port-forward 445 on the UDM.

## Resizing

```bash
kubectl --context homelab -n files patch pvc files-shared \
  -p '{"spec":{"resources":{"requests":{"storage":"500Gi"}}}}'
```
and update `pvc.yaml` to match.
