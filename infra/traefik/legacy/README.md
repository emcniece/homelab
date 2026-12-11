# Legacy Traefik manifests (not synced)

Argo CD's `infra-traefik` Application reads only the top level of `infra/traefik/`,
so nothing here is applied. These files are from the October 2025 setup and no
longer match the cluster (checked 2026-12-11):

| File | State |
|---|---|
| `external-website-routing.yaml` | The WordPress sites' routes are now in each site's own namespace (`apps/<site>/`). Of its objects only `default/home-emc2-build*` (also defined in `../home-emc2-build-*.yaml`) and the Service `default/kamloopsdentalsociety-com` exist; the rest were never applied or were deleted. Syncing it would add competing routes for emc2.build, createsleeprepeat.ca, echoandflow.ca and kamloopsdentalsociety.com. |
| `home-external-routing.yaml` | Only the Service `traefik-system/home-cluster` exists; the Ingress doesn't. |
| `traefik-external-routing.yaml` | The ConfigMap doesn't exist. |
| `test-ingress.yaml` | The `test-app` namespace, Deployment, ConfigMap and Service exist (since 2025-10-13); the Ingress doesn't. |

Leftover live objects that nothing manages: the `test-app` namespace and its
contents, `default/kamloopsdentalsociety-com`, `traefik-system/home-cluster`.
Delete them by hand once you're sure nothing uses them, then delete this folder.
