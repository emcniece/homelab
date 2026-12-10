# Homelab

## Recent Changes (October 2025)

### ✅ Home.emc2.build Services Configuration
- **SSL Certificates**: All `*.home.emc2.build` domains now have valid Let's Encrypt certificates
- **Authentication**: Organizr authentication middleware configured for all services
- **Public Access**: `home.emc2.build` (Organizr) is publicly accessible
- **Protected Services**: All other `*.home.emc2.build` services require authentication
- **Routing**: Homelab cluster → Media cluster → Services

### 📁 Configuration Files
- `infra/traefik/HOME_EMC2_BUILD_SETUP.md` - Complete setup guide
- `infra/traefik/home-emc2-build-ssl-certificates.yaml` - SSL certificates
- `infra/traefik/home-emc2-build-ingresses-with-tls.yaml` - Ingress resources
- `infra/traefik/home-emc2-build-services.yaml` - ExternalName services
- `infra/traefik/copy-ssl-certificates-to-default.sh` - Certificate copy script

### 🔧 Media Cluster Changes
- `media-srv-apps/media/MEDIA_CLUSTER_AUTH_SETUP.md` - Authentication setup guide
- Organizr authentication middleware configured for all services
- SSL certificates working for all domains

## Deploy Automation

Manifests are applied by hand with `kubectl --context homelab apply -f ...` until Argo CD takes over
(draft on the `argocd` branch). The GitHub Actions push deploy (`.github/workflows/deploy.yaml`,
`ci/gh_actions/`) was removed on 2026-12-10: it only ever applied `apps/example/nginx.yaml`, had been
failing on every push, and its cluster ServiceAccount no longer existed.
`.github/workflows/wordpress-image.yaml` (WordPress image build) is unaffected.
