#!/bin/bash
# Retired 2026-12-11: Argo CD manages Immich (argocd/apps/immich.yaml).
# Change apps/immich/values.yaml or the chart version there and merge to main.
echo "Argo CD manages Immich now; see argocd/apps/immich.yaml. Not running." >&2
exit 1

# Update Immich deployment with new values from values.yaml

echo "Upgrading Immich..."
helm upgrade immich oci://ghcr.io/immich-app/immich-charts/immich \
  --namespace immich \
  -f values.yaml

if [ $? -eq 0 ]; then
  echo ""
  echo "✓ Upgrade completed successfully!"
  echo ""
  echo "Waiting for pods to be ready..."
  kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=server -n immich --timeout=300s
  
  echo ""
  echo "Current pods:"
  kubectl get pods -n immich
  
  echo ""
  echo "Immich is available at: https://immich.lab.emc2.build"
else
  echo ""
  echo "✗ Upgrade failed!"
  exit 1
fi
