# Monitoring Stack

This directory contains Kubernetes manifests for a complete monitoring stack including Prometheus, Grafana, and node_exporter.

## Components

### Prometheus
- **Deployment**: `prometheus-deployment.yaml` - Main Prometheus server
- **Service**: `prometheus-service.yaml` - ClusterIP service for Prometheus
- **ConfigMap**: `prometheus-configmap.yaml` - Prometheus configuration
- **PVC**: `prometheus-pvc.yaml` - Persistent storage for metrics data
- **ServiceAccount**: `prometheus-serviceaccount.yaml` - RBAC for Prometheus

### Grafana
- **Deployment**: `grafana-deployment.yaml` - Grafana dashboard server
- **Service**: `grafana-service.yaml` - ClusterIP service for Grafana
- **ConfigMap**: `grafana-configmap.yaml` - Grafana datasource configuration
- **Alert Rules**: `grafana-alert-rules.yaml` - Pre-configured Ceph alerting rules
- **PVC**: `grafana-pvc.yaml` - Persistent storage for Grafana data
- **Ingress**: `grafana-ingress.yaml` - External access via Traefik
- **Backup CronJob**: `grafana-backup-cronjob.yaml` - Automated daily backups at 2 AM
- **Backup PVC**: `grafana-backup-pvc.yaml` - Backup storage (5GB, keeps 7 days)
- **Backup/Restore Jobs**: `grafana-backup-job.yaml`, `grafana-restore-job.yaml` - Manual backup/restore

### Node Exporter
- **DaemonSet**: `node-exporter-daemonset.yaml` - Node metrics collection
- **Service**: `node-exporter-service.yaml` - Service for node metrics

### Kube State Metrics
- **Deployment**: `kube-state-metrics-deployment.yaml` - Kubernetes object metrics
- **Service**: `kube-state-metrics-service.yaml` - Service for kube-state-metrics
- **ServiceAccount**: `kube-state-metrics-serviceaccount.yaml` - RBAC for kube-state-metrics

### Proxmox Backup Server
- **Deployment / Service**: `pbs-exporter-*.yaml` — [natrontech/pbs-exporter](https://github.com/natrontech/pbs-exporter) scrapes PBS at `https://192.168.11.33:8007` (CT 110 on pve1).
- **Secret**: `externalsecret-pbs-exporter.yaml` → OpenBao `homelab/monitoring/pbs-exporter` (`PBS_USERNAME`, `PBS_API_TOKEN_NAME`, `PBS_API_TOKEN`). PBS user `prometheus@pbs!exporter` has `DatastoreAudit` + `Audit` only.
- **Dashboard**: Grafana folder **PBS** (`dashboards/pbs/pbs-overview.json`). Shows datastore fill and last `host/pv-*` backup age in namespace `k8s` (what `k8s-pv-backup` writes).
- Live job progress is still only in `journalctl -u k8s-pv-backup` on pve1; PBS metrics are the finished snapshots.

### Ceph Manager Metrics
- **Service**: `ceph-mgr/service.yaml` - Headless, selectorless, IPv4-only service for Ceph MGR metrics
- **Endpoints**: `ceph-mgr/endpoints.yaml` - Direct endpoints to all three Proxmox hosts (pve1, pve2, pve3)
- **Note**: The Ceph MGR Prometheus exporter runs on the active manager (port 9283). Prometheus scrapes all three hosts to handle MGR failover automatically.

## Deployment

Deploy the entire monitoring stack:

```bash
kubectl apply -k .
```

Or deploy individual components:

```bash
# Deploy namespace first
kubectl apply -f namespace.yaml

# Deploy Prometheus
kubectl apply -f prometheus-*.yaml

# Deploy Grafana
kubectl apply -f grafana-*.yaml

# Deploy node exporter
kubectl apply -f node-exporter-*.yaml

# Deploy kube-state-metrics
kubectl apply -f kube-state-metrics-*.yaml
```

## Alertmanager

`alertmanager.yaml` runs Alertmanager at `alertmanager:9093`, where Prometheus sends alerts. Every alert goes to:

- **Slack** `#prometheus-alerts` (the same webhook as the media cluster's kube-prometheus-stack)
- **Email** to emcniece@gmail.com, sent through Cloudflare Email Service from `alerts@alerts.emc2.build` (`smtp.mx.cloudflare.net:465`, implicit TLS; `smtp_require_tls: false` because a 465 server never offers STARTTLS)

Credentials live in the `alertmanager-secrets` Secret, created by hand, never committed:

```sh
kubectl -n monitoring create secret generic alertmanager-secrets \
  --from-literal=slack_api_url='https://hooks.slack.com/services/...' \
  --from-literal=smtp_password='<Cloudflare API token with Email Sending permission>'
```

The SMTP username is the literal `api_token`. `alerts.emc2.build` was onboarded for sending through the Cloudflare API (Email Sending → subdomains), which created its SPF, DKIM, bounce MX and DMARC records.

The pod sets `ndots: 1`: `hooks.slack.com` would otherwise resolve to Traefik through the `lab.emc2.build` search domain.

Send a test alert:

```sh
kubectl -n monitoring exec deploy/alertmanager -- wget -qO- --header='Content-Type: application/json' \
  --post-data='[{"labels":{"alertname":"Test","severity":"info"},"annotations":{"title":"Test","description":"Test alert"}}]' \
  http://localhost:9093/api/v2/alerts
```

### Alert rules

Prometheus rules live in `prometheus-rules.yaml` (mounted at `/etc/prometheus-rules`). `volumes.yml` there alerts on any PVC over 90% full (critical over 97%), on track to fill within a day, or out of inodes. Test them with `tests/run.sh`, which runs `promtool test rules` against `tests/*.test.yml`.

Grafana's own alert rules (`grafana-alert-rules.yaml`, Ceph) are separate and don't go through Alertmanager. They use Grafana Unified Alerting instead: a provisioned Slack contact point (`slack` → `#prometheus-alerts`) and a default notification policy, both in the same ConfigMap. The webhook URL is injected as `SLACK_WEBHOOK_URL` from `alertmanager-secrets`.

### Applying changes here

```sh
kubectl apply -k infra/monitoring            # everything except ceph-mgr
kubectl apply -k infra/monitoring/ceph-mgr   # the Ceph MGR Service + Endpoints
```

ceph-mgr has its own kustomization because this one's `commonLabels` would
add a selector to its Service, and Kubernetes would then replace the
hand-written Endpoints (the Proxmox hosts) with matching pods. Its Service is
pinned to `SingleStack`/IPv4: a headless Service without a selector defaults
to `RequireDualStack`, which this IPv4-only cluster rejects on every update.

After a `prometheus-config` or `prometheus-rules` change syncs, reload (there is no config reloader): `kubectl -n monitoring exec deploy/prometheus -- wget -qO- --post-data='' http://localhost:9090/-/reload`

## Access

- **Grafana**: https://grafana.lab.emc2.build (admin/admin)
- **Prometheus**: Access via port-forward: `kubectl port-forward -n monitoring svc/prometheus 9090:9090`

## Backup and Restore

### Grafana Backups

Automated daily backups protect against data loss:

- **Automated**: Daily backups at 2:00 AM via CronJob
- **Retention**: Last 7 daily backups kept
- **Storage**: 5GB backup PVC (`grafana-backup-storage`)
- **Contents**: All dashboards, datasources, users, settings, and alert state

#### Quick Backup Commands

```bash
# Create immediate backup
kubectl apply -f grafana-backup-job.yaml

# View backup status
kubectl get cronjob grafana-backup -n monitoring

# List available backups
kubectl run -it --rm backup-list --image=alpine:latest --restart=Never -n monitoring \
  --overrides='{"spec":{"containers":[{"name":"backup-list","image":"alpine:latest","command":["ls","-lh","/backups"],"volumeMounts":[{"name":"backup-storage","mountPath":"/backups"}]}],"volumes":[{"name":"backup-storage","persistentVolumeClaim":{"claimName":"grafana-backup-storage"}}]}}'
```

#### Restore from Backup

```bash
# 1. Scale down Grafana
kubectl scale deployment grafana -n monitoring --replicas=0

# 2. Restore from latest backup
kubectl apply -f grafana-restore-job.yaml
kubectl wait --for=condition=complete job/grafana-restore -n monitoring --timeout=5m

# 3. Scale back up
kubectl scale deployment grafana -n monitoring --replicas=1
```

**📚 Full Documentation**: See [GRAFANA-BACKUP-RESTORE.md](./GRAFANA-BACKUP-RESTORE.md) for detailed procedures and [BACKUP-QUICKSTART.md](./BACKUP-QUICKSTART.md) for quick reference.

## Storage

The monitoring stack uses the `ceph-rbd` storage class for persistent volumes. Ensure this storage class is available in your cluster.

## Configuration

### Prometheus
- Retention: 3 days
- Scrape interval: 30s
- Monitors: Kubernetes API, nodes, pods, services, and custom applications

### Grafana
- Pre-configured with Prometheus datasource
- Default admin credentials: admin/admin
- Persistent storage for dashboards and configuration

### Node Exporter
- Collects system metrics from all nodes
- Excludes certain filesystem types and mount points
- Runs with appropriate security context

### Scrutiny (disk S.M.A.R.T. monitoring)

Grafana has an InfluxDB datasource (`Scrutiny InfluxDB`) pointed at the
InfluxDB instance in `apps/scrutiny/` — that's where the actual per-disk
SMART data lives (Scrutiny's own `/api/metrics` only exposes two aggregate
counters, not enough for a real dashboard). Since Secrets don't cross
namespaces, Grafana needs its own copy of the InfluxDB token:

```sh
TOKEN=$(kubectl -n scrutiny get secret scrutiny-influxdb -o jsonpath='{.data.TOKEN}' | base64 -d)
kubectl -n monitoring create secret generic grafana-scrutiny-influxdb-token \
  --from-literal=token="$TOKEN"
```

Re-run this if the `scrutiny-influxdb` Secret's token ever changes (e.g. if
you wipe and re-provision that PVC).

## Monitoring Targets

The Prometheus configuration automatically discovers and monitors:
- Kubernetes API server
- Kubernetes nodes (via kubelet)
- Kubernetes pods (via cAdvisor)
- Node exporter metrics
- Kube-state-metrics
- Ceph cluster metrics (via MGR Prometheus exporter on pve1, pve2, pve3)
- Traefik ingress controller metrics
- Services with `prometheus.io/scrape: "true"` annotation

## Customization

To add custom monitoring targets, modify the `prometheus-configmap.yaml` file and add new scrape configurations.

To add custom dashboards to Grafana, you can:
1. Import dashboards through the Grafana UI
2. Add dashboard JSON files to a ConfigMap and mount them
3. Use Grafana's provisioning system for automated dashboard deployment

### Recommended Ceph Dashboards

Import these official Grafana dashboards for Ceph monitoring:
- **Ceph Cluster**: Dashboard ID 2842
- **Ceph OSD**: Dashboard ID 5336
- **Ceph Pools**: Dashboard ID 5342

```bash
# Access Grafana
https://grafana.lab.emc2.build

# Navigate to: Dashboards > Import > Enter Dashboard ID
```

## Ceph Metrics

The Ceph MGR Prometheus exporter provides comprehensive cluster metrics:

### Health Metrics
- `ceph_health_status` - Overall cluster health (0=ERR, 1=WARN, 2=OK)
- `ceph_mon_quorum_status` - Monitor quorum membership
- `ceph_mgr_status` - Manager active/standby status

### OSD Metrics
- `ceph_osd_up` - OSD up status (1=up, 0=down)
- `ceph_osd_in` - OSD in status (1=in, 0=out)
- `ceph_osd_metadata` - OSD metadata (hostname, device, etc.)
- `ceph_osd_stat_bytes` - OSD total capacity
- `ceph_osd_stat_bytes_used` - OSD used capacity
- `ceph_osd_perf_commit_latency_seconds` - OSD commit latency
- `ceph_osd_perf_apply_latency_seconds` - OSD apply latency

### Pool Metrics
- `ceph_pool_objects` - Number of objects per pool
- `ceph_pool_bytes_used` - Pool storage usage
- `ceph_pool_max_avail` - Pool maximum available space
- `ceph_pool_rd` - Pool read operations
- `ceph_pool_wr` - Pool write operations
- `ceph_pool_rd_bytes` - Pool read bytes
- `ceph_pool_wr_bytes` - Pool write bytes

### PG Metrics
- `ceph_pg_total` - Total placement groups
- `ceph_pg_active` - Active PGs
- `ceph_pg_clean` - Clean PGs
- `ceph_pg_degraded` - Degraded PGs
- `ceph_pg_undersized` - Undersized PGs
- `ceph_pg_backfilling` - PGs in backfill state

### Recovery Metrics
- `ceph_cluster_recovering_objects_per_sec` - Recovery rate
- `ceph_cluster_recovering_bytes_per_sec` - Recovery bandwidth
- `ceph_num_objects_degraded` - Number of degraded objects
- `ceph_num_objects_misplaced` - Number of misplaced objects

## High Availability

The Ceph monitoring setup is designed for high availability:

### MGR Failover Handling
- Prometheus scrapes all three Proxmox hosts (pve1, pve2, pve3)
- Only the active MGR responds with metrics (returns metrics on port 9283)
- Standby MGRs return connection refused (Prometheus ignores these)
- When MGR fails over, metrics automatically come from the new active MGR
- No manual intervention required

### Network Resilience
- If a Proxmox host becomes unreachable, Prometheus continues scraping the others
- Metrics remain available as long as the active MGR is reachable
- Each endpoint is labeled with `proxmox_host` for identification

### Example Queries

Check which MGR is currently active:
```promql
ceph_mgr_status{ceph_daemon=~"mgr.*"} == 1
```

Monitor OSD health across all OSDs:
```promql
count(ceph_osd_up == 1) / count(ceph_osd_up)
```

Track cluster health over time:
```promql
ceph_health_status
```

Monitor recovery progress:
```promql
rate(ceph_cluster_recovering_objects_per_sec[5m])
```

## Alerting

### Grafana Alert Rules

The monitoring stack includes pre-configured alert rules for critical Ceph events:

- **`grafana-alert-rules.yaml`**: Alert rules provisioned automatically on Grafana startup

#### Configured Alerts

1. **Ceph OSD Down** (Critical)
   - Triggers when any OSD goes down (`ceph_osd_up == 0`)
   - Severity: Critical
   - Wait time: 2 minutes
   - Includes runbook link to recovery documentation

2. **Ceph OSD Nearly Full** (Warning)
   - Triggers when OSD utilization exceeds 80%
   - Severity: Warning
   - Wait time: 5 minutes
   - Helps prevent cluster full conditions

3. **Ceph Cluster Health Warning** (Warning)
   - Triggers when cluster enters HEALTH_WARN state (`ceph_health_status == 1`)
   - Severity: Warning
   - Wait time: 10 minutes
   - Filters out transient warnings

4. **Ceph Cluster Health Error** (Critical)
   - Triggers when cluster enters HEALTH_ERR state (`ceph_health_status == 2`)
   - Severity: Critical
   - Wait time: 2 minutes
   - Immediate attention required

#### Viewing Alerts

Access Grafana alerts:
1. Navigate to https://grafana.lab.emc2.build
2. Go to **Alerting** > **Alert rules**
3. Look for the **Ceph Storage Alerts** folder

#### Alert States

- **OK**: No issues detected
- **Alerting**: Condition met for the specified duration
- **No Data**: Prometheus is not receiving Ceph metrics
- **Error**: Query or evaluation error

#### Customizing Alerts

To modify alert rules:
1. Edit `grafana-alert-rules.yaml`
2. Adjust thresholds, durations, or add new alerts
3. Apply changes: `kubectl apply -k .`
4. Restart Grafana: `kubectl rollout restart deployment/grafana -n monitoring`

#### Alert Notification Channels

Grafana Slack is provisioned (not UI-managed):

- **Contact point** `slack` → `#prometheus-alerts` (same webhook as Alertmanager)
- **Notification policy** routes all Grafana alerts to that contact point
- **Templates** (`homelab.slack.*`) include summary, description, labels, value, runbook, View in Grafana, and a silence link
- Webhook comes from `alertmanager-secrets` / OpenBao `monitoring/alertmanager-secrets`

The silence link opens Grafana’s create-silence form with matchers and a “24h from Slack” comment pre-filled. Grafana does not support a `duration` query param yet (defaults to 2h) — set **Duration** to `24h` before submit.

After changing contact points, templates, or policies, restart Grafana so provisioning reloads:

```sh
kubectl -n monitoring rollout restart deployment/grafana
```

Check under **Alerting** > **Contact points** / **Notification policies**. Prometheus/Loki alerts still go through Alertmanager, not this path.
