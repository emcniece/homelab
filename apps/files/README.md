# files: LAN network drive (SMB)

A password-protected SMB share on CephFS for moving files between Linux, macOS and Windows.

| | |
|---|---|
| Share | `shared` (200Gi CephFS PVC `files/files-shared`, expandable) |
| Access | one account per person, read/write, LAN only; SMB3 only, signing required, encryption when the client supports it |
| Accounts | OpenBao `homelab/files/samba` (`ACCOUNT_<user>` = password, `UID_<user>`), username map in `homelab/files/samba-usermap`; names kept out of this public repo |
| Audit | every connect, create/open, rename and delete, with user and client IP, in Loki for 14 days |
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

People type **only the password**. Each OS sends its own default username,
and the username map (OpenBao) maps it to the person's account:

| OS | How | Username sent |
|---|---|---|
| macOS | Finder sidebar, Network, **files**; or Go > Connect to Server, `smb://files.lab.emc2.build/shared`. Enter the password, tick *Remember this password in my keychain* | the Mac account's **full name** (`id -F`): needs a map entry |
| Linux (GNOME/KDE) | Files, Other Locations / Network, **files**; or `smb://files.lab.emc2.build/shared` | the Linux username |
| Linux (fstab) | `//files.lab.emc2.build/shared /mnt/files cifs credentials=/etc/files.cred,uid=1000,gid=1000,vers=3.1.1,seal,_netdev,nofail 0 0`, `/etc/files.cred` (mode 600) with `username=<user>` and `password=...` (needs `cifs-utils`) | as written |
| Windows | Explorer: `\\files.lab.emc2.build\shared` (see below) | the Windows username, or the Microsoft account email |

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
logons, and signing is required on both ends. Use `net use`, not
`New-SmbMapping`: a drive mapped with `New-SmbMapping` doesn't show in an open
Explorer until Explorer restarts. A mapping made in an admin PowerShell is
invisible to the normal Explorer session.

Instructions to hand to users:

1. Press the **Windows key**, type **powershell**, and press **Enter**. (On
   Windows 11 the result may be called **Terminal**, which is fine.)
2. Run this, replacing `<your-username>` with the share username you were given:
   ```powershell
   net use S: \\files.lab.emc2.build\shared /user:<your-username> /persistent:yes
   ```
3. Enter the share password when asked.
4. Open File Explorer, **This PC**. The drive is listed as **S:** under "Network
   locations", and it reconnects automatically after each login.

**If you used the guest-access setup earlier**, restore the Windows defaults
first. Do this once, before step 2:

- Press the **Windows key**, type **powershell**, press **Ctrl+Shift+Enter**,
  and click **Yes**.
- Run:
  ```powershell
  Set-SmbClientConfiguration -EnableInsecureGuestLogons $false -RequireSecuritySignature $true -Force
  ```

**Troubleshooting**

- **Drive doesn't appear:** run `Stop-Process -Name explorer -Force`. Explorer
  restarts with the drive showing.
- **"The specified network password is not correct":** check the username and
  password.
- **"The local device name is already in use":** use another letter instead of
  `S:`, e.g. `T:`.

Notes: each person needs an account first (see below). `whoami` shows the name
Windows sends. If the share password matches the Windows password, Windows can
connect without `/user` or a prompt.

## Accounts and the username map

```bash
# list accounts
bao kv get -mount=homelab -format=json files/samba | jq '.data.data|keys'
# add a person (next free UID, never reuse one; no "-" in the name, map it instead)
bao kv patch -mount=homelab files/samba ACCOUNT_<user>="$PW" UID_<user>=<uid>
kubectl --context homelab -n files annotate externalsecret samba force-sync=$(date +%s) --overwrite
kubectl --context homelab -n files rollout restart deploy/samba   # accounts are made at start
# username map: <account> = <other names>, quote names with spaces
bao kv get -mount=homelab -field=USERNAME_MAP files/samba-usermap > map
#   e.g.  someone = "Their Full Name" them@outlook.com
bao kv put -mount=homelab files/samba-usermap USERNAME_MAP=@map
kubectl --context homelab -n files annotate externalsecret samba-usermap force-sync=$(date +%s) --overwrite
```

Passwords can't contain spaces or backslashes: the image runs `ACCOUNT_*` through a
word-splitting `env` loop and `echo -e`. Account names can't contain `-`,
because the entrypoint `unset`s `ACCOUNT_<name>` and a hyphen makes that a fatal
error that kills startup. Use `_` and map the hyphenated name.

## Tracing a file

- **Who created it**: `kubectl -n files exec deploy/samba -c samba -- ls -l /shares/shared/<path>`
  (owner = account; UIDs are in OpenBao).
- **Who touched it** (last 14 days): Grafana Explore, Loki,
  `{namespace="files"} |= "<filename>"`. Lines look like
  `user|client IP|client name|shared|op|ok|...|path`. Useful ops are `create_file` (the
  disposition `create`/`overwrite_if` means written; `open` usually means read), `renameat`, and
  `unlinkat` (delete).

## Design notes

- **Pod placement**: worker nodes only, not the control plane and not k3s-07 (where wolf
  already uses hostNetwork). The pod binds 445, 137-139, 5353, 3702 and 5357 on its
  node, so `replicas: 1` with `Recreate`. smbd/nmbd answer only on `lo,eth0`
  (`bind interfaces only`), not on cni0/flannel.
- **Permissions**: files are owned by the account that created them, and all
  of them share group `files` (GID 1000, `force group`), so anyone can edit, rename
  or delete anything. Masks: 0664 for files, 2775 for dirs. The init container sets the
  volume root to group 1000 and mode 2775. `map to guest = Never` and `restrict anonymous = 2`: no
  guests, and no share listing without a login.
- **No vfs_fruit on the share** (and `nt acl support = no`). With fruit, macOS
  chmods every new file to 0644 straight after creating it: fruit applies its
  Unix-mode request whatever `fruit:nfs_aces` is set to. Other people then
  couldn't edit those files. `streams_xattr` still keeps resource forks and
  Finder info, so no `._` files.
- **Logging**: smbd runs under runit with stdout on /dev/null, so the image's
  `log file = /dev/stdout` went nowhere. `log file = /proc/1/fd/1` (the
  container log), `max log size = 0`, and `debug prefix timestamp = yes` give one line per entry.
  The audit uses `full_audit:syslog = false`, so it goes into that log.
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
