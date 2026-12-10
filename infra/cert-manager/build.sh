#!/usr/bin/env bash
# Upgrade path for this cluster's cert-manager, which is NOT a stock install.
#
# It was installed on 2025-10-13 from a hand-written manifest (infra/traefik/cert-manager.yaml)
# and then patched by hand (2025-10-14):
#   - the Deployments select on app=cert-manager / app=cainjector / app=webhook, not on
#     upstream's app.kubernetes.io/* labels (selectors are immutable, so upstream's
#     Deployments can't be applied over them)
#   - all three Deployments use hostNetwork; the webhook listens on 10251, the controller's
#     metrics port 9402 is a hostPort
#   - since v1.16 the cainjector and webhook also serve metrics on 9402; with hostNetwork they
#     collided with the controller (crash loop, 2026-12-10), so they were given
#     --metrics-listen-address=0.0.0.0:9405 (cainjector) and :9404 (webhook). Not 9403:
#     the controller's healthz listens there (cainjector crash-looped next to it on v1.18).
#     `set image` keeps these args; re-check them if the Deployments are ever recreated.
#   - there are NO cert-manager Validating/MutatingWebhookConfigurations, and the webhook
#     Service has no endpoints: the webhook is effectively disabled. Applying upstream's
#     webhook configurations (failurePolicy: Fail) would make every cert-manager API write
#     fail.
#
# So an upgrade applies only upstream's CRDs, ServiceAccounts and RBAC (same names as the
# live objects; additive), then bumps the three Deployments' images. Reworking the install
# into a stock one (new Deployments, a working webhook) is a separate job.
#
# Usage: ./build.sh v1.14.7          writes cert-manager-core.yaml (CRDs + SA + RBAC)
#        kubectl --context homelab apply -f cert-manager-core.yaml
#        ./build.sh v1.14.7 --images  prints the kubectl set image commands
# Upgrade one minor version at a time (cert-manager's advice) and skip v1.19.0.
set -euo pipefail
V=${1:?usage: build.sh vX.Y.Z [--images]}
cd "$(dirname "$0")"
if [ "${2:-}" = --images ]; then
  for c in cert-manager:controller cert-manager-cainjector:cainjector cert-manager-webhook:webhook; do
    d=${c%%:*} img=${c#*:}
    echo "kubectl --context homelab -n cert-manager set image deploy/$d '*=quay.io/jetstack/cert-manager-$img:$V'"
  done
  exit 0
fi
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/upstream.yaml" "https://github.com/cert-manager/cert-manager/releases/download/$V/cert-manager.yaml"
python3 - "$tmp/upstream.yaml" "$V" > cert-manager-core.yaml <<'PY'
import sys, yaml
src, ver = sys.argv[1], sys.argv[2]
keep = {"CustomResourceDefinition", "ServiceAccount", "ClusterRole", "ClusterRoleBinding", "Role", "RoleBinding"}
docs = [d for d in yaml.safe_load_all(open(src)) if d and d.get("kind") in keep]
print(f"# cert-manager {ver}: upstream CRDs, ServiceAccounts and RBAC only (see build.sh); generated, don't edit")
print(yaml.safe_dump_all(docs, sort_keys=False, width=1000), end="")
PY
echo "wrote cert-manager-core.yaml ($V): $(grep -c '^kind:' cert-manager-core.yaml) objects"
