#!/usr/bin/env bash
# Check cert-manager after an upgrade: Deployments rolled out on the expected version,
# every Certificate still Ready, and a throwaway self-signed Certificate gets issued.
set -uo pipefail
V=${1:?usage: verify.sh vX.Y.Z}
k() { command kubectl --context "${KUBE_CONTEXT:-homelab}" "$@"; }
fail=0
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
  k -n cert-manager rollout status deploy/$d --timeout=300s >/dev/null || { echo "FAIL rollout $d"; fail=1; }
  img=$(k -n cert-manager get deploy $d -o jsonpath='{.spec.template.spec.containers[0].image}')
  case "$img" in *":$V") ;; *) echo "FAIL $d image $img"; fail=1 ;; esac
done
total=$(k get certificates -A --no-headers | wc -l | tr -d ' ')
notready=$(k get certificates -A --no-headers | awk '$3!="True"' | wc -l | tr -d ' ')
echo "certificates: $total, not Ready: $notready"
[ "$notready" = 0 ] || { k get certificates -A --no-headers | awk '$3!="True"'; fail=1; }
ns=cm-verify-$$
k create namespace $ns >/dev/null
cat <<YAML | k apply -f - >/dev/null
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: verify, namespace: $ns}
spec:
  secretName: verify-tls
  commonName: verify.cert-manager.test
  dnsNames: [verify.cert-manager.test]
  issuerRef: {name: selfsigned-issuer, kind: ClusterIssuer}
YAML
if k -n $ns wait certificate/verify --for=condition=Ready --timeout=120s >/dev/null; then
  echo "test certificate issued"
else
  echo "FAIL test certificate not issued:"; k -n $ns describe certificate verify | tail -8; fail=1
fi
k delete namespace $ns --wait=false >/dev/null
errs=$(k -n cert-manager logs deploy/cert-manager --since=5m 2>/dev/null | grep -cE '^E[0-9]{4}|level=error|"level":"error"')
echo "controller error lines in last 5m: $errs"
[ $fail = 0 ] && echo "OK cert-manager $V" || { echo "cert-manager $V: CHECKS FAILED"; exit 1; }
