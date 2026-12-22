# files: LAN network drive (SMB)

A password-protected SMB share on CephFS for moving files between Linux, macOS and Windows.

| | |
|---|---|
| Share | `shared` (200Gi CephFS PVC `files/files-shared`, expandable) |
| Access | one shared login `files`, read/write, LAN only; SMB3 only, signing required, encryption when the client supports it |
| Password | OpenBao `homelab/files/samba` (`bao kv get -mount=homelab -field=PASSWORD files/samba`), via `externalsecret.yaml` |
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
| macOS | Finder sidebar, Network, **files**; or Go > Connect to Server, `smb://files.lab.emc2.build/shared`. Log in as `files` and save it in the Keychain |
| Linux (GNOME/KDE) | Files, Other Locations / Network, **files**; or `smb://files.lab.emc2.build/shared`, user `files` |
| Linux (fstab) | `//files.lab.emc2.build/shared /mnt/files cifs credentials=/etc/files.cred,uid=1000,gid=1000,vers=3.1.1,seal,_netdev,nofail 0 0` with `/etc/files.cred` (mode 600) holding `username=files` and `password=...` (needs `cifs-utils`) |
| Windows | Map network drive, `\\files.lab.emc2.build\shared`, tick *Connect using different credentials*, user `files` (see below) |

## Discovery: how it works and its limits

mDNS (Bonjour/Avahi) and WS-Discovery are link-local multicast, so the pod uses
`hostNetwork: true` to announce on the node's 192.168.10.x LAN. Clients sit on
192.168.1.x. The UDM's mDNS reflector copies Bonjour between the two (Home
Assistant's advert already crossed this way before the share was added), so
**macOS and Linux discover the share automatically**. Checked from a Mac on
192.168.1.x on 2026-12-22: `files` shows under `_smb._tcp`, and a guest mount could
write files (before the switch to a password).

**Windows "Network" discovery only works on 192.168.10.x.** The Explorer
Network view uses WS-Discovery (UDP 3702 multicast), and the UDM doesn't reflect
it. From 192.168.1.x, map the drive by name instead. Windows 10/11 can resolve `.local`
names over mDNS, so `\\files.local\shared` should also work (not tested).

Bonjour gives the node IP that the pod is on, and it follows the pod if the pod
moves. The MetalLB IP and DNS name stay the same: use them for fstab and mapped drives.

## Windows

Windows works with its default SMB security settings: no insecure guest
logons, and signing is required on both ends. In PowerShell (not admin):

```powershell
New-SmbMapping -LocalPath 'S:' -RemotePath '\\files.lab.emc2.build\shared' `
  -UserName 'files' -Password '<password>' -Persistent $true
```

or `cmdkey /add:files.lab.emc2.build /user:files /pass:<password>` and then
map it in Explorer. A PC that ran the guest workaround while the share was
guest-only (2026-12-22) should go back to the defaults:

```powershell
Set-SmbClientConfiguration -EnableInsecureGuestLogons $false -RequireSecuritySignature $true -Force
```

The guest setup failed with "The specified network password is not correct",
and that led to the switch: Windows 11 24H2 requires signing, which a guest
session can't do.

## Design notes

- **Pod placement**: worker nodes only, not the control plane and not k3s-07 (where wolf
  already uses hostNetwork). The pod binds 445, 137-139, 5353, 3702 and 5357 on its
  node, so `replicas: 1` with `Recreate`. smbd/nmbd answer only on `lo,eth0`
  (`bind interfaces only`), not on cni0/flannel.
- **Permissions**: the `files` user is UID/GID 1000. An init container chowns
  the volume root to 1000, and `force user/group = files` keeps every file owned
  by it. Masks are 0664 for files and 2775 for dirs. `map to guest = Never` and
  `restrict anonymous = 2`: no guests, and no share listing without a login.
- **Password**: the image puts `ACCOUNT_files` through a word-splitting `env`
  loop and `echo -e`, so keep it free of spaces and backslashes. After changing
  it in OpenBao: `kubectl -n files annotate externalsecret samba
  force-sync=$(date +%s) --overwrite`, then `kubectl -n files rollout restart
  deploy/samba` (the account is created at container start).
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
