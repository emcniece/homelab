#!/bin/bash
# Retired 2026-12-11: Argo CD manages Immich (argocd/apps/immich.yaml).
# Change apps/immich/values.yaml or the chart version there and merge to main.
echo "Argo CD manages Immich now; see argocd/apps/immich.yaml. Not running." >&2
exit 1

# https://github.com/immich-app/immich-charts/blob/main/README.md

# Apply postgres and prerequisites
kubectl apply -f 01-namespace.yaml
# postgres-secret comes from OpenBao (externalsecret-postgres-secret.yaml)
kubectl apply -f externalsecret-postgres-secret.yaml
kubectl apply -f 03-postgres-pvc.yaml
kubectl apply -f 03a-postgres-init-configmap.yaml
kubectl apply -f 04-postgres-deployment.yaml
kubectl apply -f 05-postgres-service.yaml
kubectl apply -f 06-immich-pvc.yaml
kubectl apply -f 07-immich-middleware.yaml
kubectl apply -f 08-immich-servers-transport.yaml

# Wait for postgres to be ready
echo "Waiting for postgres to be ready..."
kubectl wait --for=condition=ready pod -l app=postgres -n immich --timeout=300s

# Install Immich via Helm
helm install --create-namespace \
 --namespace immich \
 immich oci://ghcr.io/immich-app/immich-charts/immich \
 -f values.yaml
