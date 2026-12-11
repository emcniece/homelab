# OpenBao + External Secrets

Secret values live in OpenBao, not in git. Git holds `ExternalSecret`
manifests that name a path in OpenBao; External Secrets (ESO) reads the path
and writes an ordinary Kubernetes Secret, so the apps don't change. Argo CD
syncs the `ExternalSecret`s like any other manifest.

```
OpenBao (openbao ns, 3 pods, Raft)  <-- ESO (ClusterSecretStore "openbao") --> Secret in the app's namespace
  homelab/<namespace>/<secret-name>       Kubernetes auth, read-only on homelab/
```

- **Version:** OpenBao 2.7.3, chart `openbao/openbao` 0.30.8; External Secrets 2.15.0.
- **Storage:** Raft on `local-path`, one pod per worker node (never k3s-01..03).
  Raft keeps three copies, and OpenBao doesn't depend on Ceph.
- **Unseal:** static key, auto-unseal on every start. The key is the Secret
  `openbao/openbao-seal`. **A copy must be kept off-cluster.** Without it the
  data can't be decrypted, even from a backup.
- **TLS:** a private CA from cert-manager (`tls.yaml`). The certificate renews
  60 days before its yearly expiry; pods load it at start, so restart them one
  at a time if none has restarted in that window.
- **UI and API:** https://openbao.lab.emc2.build (`ingress.yaml`), LAN only:
  anything outside 192.168.0.0/16 gets 403, including the internet and pods.
  From a pod, use `https://openbao.openbao.svc:8200` instead. Off the LAN:
  `kubectl -n openbao port-forward svc/openbao 8200` and https://localhost:8200.
- **Logins:** username and password (`userpass`). `emcniece` has the `admin`
  policy (everything), 8 h tokens. Add a person:
  `bao write auth/userpass/users/<name> password=... token_policies=admin`.
  Change your password: `bao write auth/userpass/users/<name>/password password=...`.

## Day to day

```sh
# A shell with the CLI (needs a token: export BAO_TOKEN=...)
kubectl -n openbao exec -it openbao-0 -- sh

bao kv get   -mount=homelab <ns>/<secret>
bao kv patch -mount=homelab <ns>/<secret> KEY=value   # ESO picks it up within refreshInterval (1h)
kubectl -n <ns> annotate externalsecret <secret> force-sync=$(date +%s) --overwrite   # or now
```

Apps read env vars at start, so restart the app after a value changes.

A new secret: `bao kv put -mount=homelab <ns>/<name> KEY=value ...`, then add
an `externalsecret-<name>.yaml` beside the app (copy an existing one).

## Install from scratch

```sh
# 1. Namespace and TLS
kubectl create namespace openbao
kubectl apply -f infra/openbao/tls.yaml

# 2. Seal key: 32 random bytes. Store a copy in your password manager NOW.
openssl rand 32 > key
kubectl -n openbao create secret generic openbao-seal --from-file=key
base64 < key   # this is the backup copy; then: rm key

# 3. OpenBao
helm repo add openbao https://openbao.github.io/openbao-helm
helm upgrade --install openbao openbao/openbao --version 0.30.8 \
  -n openbao -f infra/openbao/values.yaml

# 4. Initialize once openbao-0 is running (the other pods start after it).
#    Keep the recovery key and root token in your password manager.
kubectl -n openbao exec openbao-0 -- bao operator init -recovery-shares=1 -recovery-threshold=1
#    openbao-1 and -2 join by themselves (retry_join).
#    The first request to the active node creates the audit salt; until then
#    standbys answer API calls with "500 internal error".

# 5. Mounts, Kubernetes auth, ESO policy (run with BAO_TOKEN set, in a pod)
kubectl -n openbao exec -i openbao-0 -- sh -c 'export BAO_TOKEN=...; sh -s' < infra/openbao/configure.sh

# 6. External Secrets and the store
helm repo add external-secrets https://charts.external-secrets.io
helm upgrade --install external-secrets external-secrets/external-secrets --version 2.15.0 \
  -n external-secrets --create-namespace -f infra/external-secrets/values.yaml
kubectl apply -f infra/external-secrets/cluster-secret-store.yaml
kubectl get clustersecretstore openbao   # READY True

# 7. UI ingress (add openbao to infra/cloudflare/lab-dns.tf and apply it)
kubectl apply -f infra/openbao/ingress.yaml
```

Config changes (`values.yaml`) need `helm upgrade`, then deleting the pods
one at a time (`updateStrategy: OnDelete`); each unseals itself.

## Recovery

- **Lost a node:** the other two keep quorum. Its pod stays Pending until the
  node is back (local-path volume); or delete its PVCs and pod to rebuild it
  on another node, and it rejoins.
- **Backups:** daily Raft snapshots to B2; see "Backups" below.
- **Root token:** revoke it once you've set up a personal login; generate a
  new one with the recovery key: `bao operator generate-root`.

## Backups

`backup.yaml`: a CronJob takes a Raft snapshot every day at 03:17 Pacific
and uploads it to a Backblaze B2 bucket as `openbao/raft-<UTC time>.snap`.
Alerts `OpenBaoSnapshotStale` and `OpenBaoSnapshotNeverSucceeded`
(`infra/monitoring/prometheus-rules.yaml`) fire if it stops.

- The job logs in with Kubernetes auth (role `raft-snapshot`, policy: read
  `sys/storage/raft/snapshot` only; `configure.sh`) and revokes its token.
- The B2 key is **write-only** and restricted to the bucket: the cluster can
  add snapshots but can't read or delete them. The bucket's lifecycle rule
  removes old ones.
- The B2 key and bucket name are in OpenBao at
  `homelab/openbao/b2-raft-snapshots` (`B2_KEY_ID`, `B2_APP_KEY`,
  `B2_BUCKET`). **Keep a copy off-cluster too**: if OpenBao is gone, you
  need a key that can *read* the bucket to restore. Use your B2 account login
  or a separate read key.
- A snapshot is encrypted with OpenBao's barrier key, which the seal key
  protects. Restoring needs the **same seal key** (`openbao/openbao-seal`).

### Setting it up

1. B2: create a private bucket with default encryption (SSE-B2) on, and a
   custom lifecycle rule: hide files 30 days after upload, delete them 1 day
   after hiding
   (`daysFromUploadingToHiding: 30`, `daysFromHidingToDeleting: 1`).
2. B2: Application Keys -> Add: restricted to that bucket, access
   **Write Only**.
3. OpenBao: `bao kv put -mount=homelab openbao/b2-raft-snapshots
   B2_KEY_ID=... B2_APP_KEY=... B2_BUCKET=...`
4. `configure.sh` (adds the policy and role), then
   `kubectl apply -f infra/openbao/backup.yaml` and
   `kubectl apply -k infra/monitoring`.
5. Test: `kubectl -n openbao create job --from=cronjob/openbao-raft-snapshot snap-test`,
   then check the logs and that the file is in the bucket.

### Restoring

```sh
# Download the snapshot from B2 (web UI or a read key), then:
kubectl -n openbao cp raft-<time>.snap openbao-0:/tmp/raft.snap
kubectl -n openbao exec -it openbao-0 -- sh
export BAO_TOKEN=...   # admin login, or a root token from generate-root
bao operator raft snapshot restore /tmp/raft.snap
```

This replaces everything in OpenBao with the snapshot's contents, including
logins and policies. On a rebuilt cluster, install OpenBao with the same seal
key first (Install steps 1-3 and `bao operator init`), then restore. The
restore brings back the old data, auth and tokens; the init's new root token
stops working.
