#!/bin/sh
# Run inside openbao-0 with a root token in BAO_TOKEN, after `bao operator init`.
# Idempotent: re-running it changes nothing that's already in place.
set -eu

# The audit log is set in the server config (values.yaml), not here.

# KV v2 at homelab/. Layout: homelab/<namespace>/<secret-name>, one field per
# Secret key.
bao secrets list | grep -q '^homelab/' || bao secrets enable -path=homelab -version=2 kv

# Kubernetes auth, checked against the API server with OpenBao's own service
# account (the chart grants it system:auth-delegator).
bao auth list | grep -q '^kubernetes/' || bao auth enable kubernetes
bao write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc:443

# External Secrets may read everything under homelab/, and nothing else.
bao policy write external-secrets-read - <<'HCL'
path "homelab/data/*"     { capabilities = ["read"] }
path "homelab/metadata/*" { capabilities = ["read", "list"] }
HCL
bao write auth/kubernetes/role/external-secrets \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=external-secrets-read \
  ttl=1h

# People log in with a username and password (auth/userpass). "admin" can
# do everything; the users themselves are created by hand (README.md).
bao auth list | grep -q '^userpass/' || bao auth enable userpass
bao policy write admin - <<'HCL'
path "*" { capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"] }
HCL

# Raft snapshots (backup.yaml): read the snapshot endpoint, nothing else.
bao policy write raft-snapshot - <<'HCL'
path "sys/storage/raft/snapshot" { capabilities = ["read"] }
HCL
bao write auth/kubernetes/role/raft-snapshot \
  bound_service_account_names=openbao-snapshot \
  bound_service_account_namespaces=openbao \
  policies=raft-snapshot \
  ttl=10m

echo "configured"
