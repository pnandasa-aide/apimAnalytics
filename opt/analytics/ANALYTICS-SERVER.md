# Analytics Server Reference — eanuat (192.168.12.15)

> Central log and metrics aggregation host. Replaces legacy ELK stack with Loki + Grafana + Thanos + Prometheus.

---

## 1. Architecture Overview

```mermaid
graph TB
    subgraph "APIM Server (MC03 — 192.168.12.242)"
        A[APIM JVM] -->|JMX Exporter :9100| B[Prometheus :9090]
        A2[APIM access_api.log] --> C[Promtail :9080]
        A3[Nginx apim_access.log] --> C
        A4[Tomcat http_access_*.log] --> C
    end

    subgraph "Analytics Server (eanuat — 192.168.12.15)"
        B -->|remote_write :19291| D[Thanos Receiver]
        C -->|push :3100| E[Loki]
        D --> F[Thanos Query :9090]
        F --> G[Grafana :3000]
        E --> G
    end

    subgraph "Consumers"
        H[Ops Team] -->|browser| G
        I[APIM Alerts] -->|webhook / email| G
    end

    style A fill:#4a90d9,color:#fff
    style B fill:#e6522c,color:#fff
    style C fill:#f9a825,color:#222
    style D fill:#009688,color:#fff
    style E fill:#3cad6b,color:#fff
    style F fill:#009688,color:#fff
    style G fill:#f5792c,color:#fff
```

### Data Flow

| Path | Protocol | Format | Latency |
|---|---|---|---|
| APIM logs → Promtail → Loki | HTTP gRPC (push) | LogQL structured metadata | Near real-time (< 5s) |
| JVM metrics → JMX Exporter → Prometheus → Thanos | HTTP scrape → remote_write | Prometheus exposition format | Every 15s |
| Grafana queries Loki (logs) + Thanos Query (metrics) | HTTP API | LogQL / PromQL | On demand |

---

## 2. Directory Structure

```
/opt/analytics/
├── docker-compose.yml              # Docker Compose manifest (all 4 services)
├── loki-config.yml                  # Loki configuration (retention, storage, schema)
├── grafana-datasource.yml           # Grafana provisioning: Loki + Thanos datasources
└── data/
    ├── loki/                        # Loki WAL, chunks, index (owner 10001:10001)
    │   ├── wal/
    │   ├── index/
    │   └── chunks/
    ├── grafana/                     # Grafana state (owner 472:472)
    │   ├── grafana.db               # SQLite — dashboards, alerts, users
    │   ├── plugins/
    │   └── alerting/
    └── thanos-receive/              # Thanos TSDB blocks (owner 1001:1001)
        ├── default/
        └── tsdb/
```

### Data Sizes (current)

| Component | Size | Growth Rate (est.) |
|---|---|---|
| Loki | 4.5 MB | ~30 MB/day per 100 req/s |
| Thanos | 2.3 MB | ~10 MB/day per 100 targets |
| Grafana DB | 1.0 MB | Negligible (< 1 MB/year) |

---

## 3. Service Details

### 3.1 Loki (2.9.2) — Log Aggregation

**Port:** 3100  
**Image:** `grafana/loki:2.9.2`

**Config:** `/opt/analytics/loki-config.yml`

```yaml
auth_enabled: false                     # No auth — internal network only
server:
  http_listen_port: 3100

ingester:
  lifecycler:
    address: 127.0.0.1
    ring:
      kvstore:
        store: inmemory                # Single-instance; no Consul/ETCD needed
      replication_factor: 1            # Single replica (no HA)
  chunk_idle_period: 5m                # Flush idle chunks after 5 min
  chunk_retain_period: 30s             # Keep chunks 30s after flush for queries
  wal:
    dir: /loki/wal                     # Write-ahead log for durability

schema_config:
  configs:
    - from: 2020-10-24
      store: boltdb-shipper             # Ship index via object storage (filesystem here)
      object_store: filesystem
      schema: v11
      index:
        prefix: index_
        period: 24h

storage_config:
  boltdb_shipper:
    active_index_directory: /loki/index
    cache_location: /loki/cache
    shared_store: filesystem
  filesystem:
    directory: /loki/chunks             # Log data stored here

limits_config:
  reject_old_samples: false             # Accept logs with past timestamps
  retention_period: 720h                # 30-day retention

compactor:
  working_directory: /loki/compactor
  shared_store: filesystem
```

**Key parameters explained:**
- `store: boltdb-shipper` — Index engine; ships index alongside chunks (no separate DB needed)
- `replication_factor: 1` — Single-instance mode; no high availability
- `retention_period: 720h` — Logs retained for 30 days
- `chunk_idle_period: 5m` — Controls memory-to-disk flush cadence; 5 min balances freshness vs I/O
- `reject_old_samples: false` — Allows logs with past timestamps (needed for backfilled data)

**Volume mount:** `./data/loki:/loki` maps to container's `/loki` (WAL, chunks, index)

---

### 3.2 Grafana (10.2.3) — Visualization

**Port:** 3000  
**Image:** `grafana/grafana:10.2.3`

**Environment variables:**
```yaml
  environment:
    - GF_AUTH_ANONYMOUS_ENABLED=true       # No login required (internal network)
    - GF_AUTH_ANONYMOUS_ORG_ROLE=Admin     # Anonymous user = Admin for provisioning
```

**Datasource provisioning:** `/opt/analytics/grafana-datasource.yml`

```yaml
apiVersion: 1
datasources:
  - name: Loki
    type: loki
    access: proxy
    url: http://loki:3100                  # Docker-compose DNS resolution
    isDefault: true

  - name: Thanos
    type: prometheus
    access: proxy
    url: http://thanos-query:9090          # Thanos Query (Prometheus-compatible API)
    isDefault: false
```

**Volume mounts:**
- `./grafana-datasource.yml → /etc/grafana/provisioning/datasources/datasource.yml` — Auto-provisions datasources on startup
- `./data/grafana → /var/lib/grafana` — Persistent state (dashboards, alerts, users)

**Dashboards deployed:**
| Dashboard | UID | URL Path |
|---|---|---|
| APIM — API Operations (Real-Time) | `apim-api-operations` | `/d/apim-api-operations/` |
| APIM — Business Analytics | `apim-business-analytics` | `/d/apim-business-analytics/` |

**Alerts deployed (5 rules):**
| Rule | Source | Condition | Severity |
|---|---|---|---|
| Heap Near Capacity | Thanos | Used/Max > 85% for 5m | Warning |
| Heap Critical | Thanos | Used/Max > 95% for 2m | Critical |
| High Error Rate | Loki | 5xx rate > 5% for 5m | Critical |
| High P95 Latency | Loki | Latency > 5s for 5m | Warning |
| GC Pressure | Thanos | Pause time > 1s/sec for 5m | Warning |

---

### 3.3 Thanos — Metrics Backend

Thanos is deployed as two components that work together to receive and serve Prometheus metrics.

#### Thanos Receiver

**Role:** Receives Prometheus `remote_write` from the APIM server Prometheus instance.

**Ports:** 19291 (remote_write), 10909 (HTTP)  
**Image:** `quay.io/thanos/thanos:v0.33.0`

```
command:
  - receive                                    # Thanos component: receiver
  - --tsdb.path=/thanos/receive                # Local TSDB storage
  - --grpc-address=0.0.0.0:10901               # gRPC for Thanos Query store API
  - --http-address=0.0.0.0:10909               # HTTP API (health, metrics, debug)
  - --receive.default-tenant-id=default        # Single tenant
  - --label=receive_replica="analytics-eanuat" # External label for deduplication
  - --remote-write.address=0.0.0.0:19291       # Prometheus remote_write endpoint
```

**Volume mount:** `./data/thanos-receive:/thanos/receive` — TSDB blocks persisted here

**Data flow:** Prometheus (MC03) → `remote_write` POST → Thanos Receiver :19291 → TSDB `/thanos/receive` → gRPC store API :10901

#### Thanos Query

**Role:** Prometheus-compatible query API that fans out to connected store nodes.

**Port:** 9090  
**Image:** `quay.io/thanos/thanos:v0.33.0`

```
command:
  - query                                      # Thanos component: query frontend
  - --grpc-address=0.0.0.0:10902               # gRPC listener for store nodes
  - --http-address=0.0.0.0:9090                # HTTP API (PromQL, Prometheus-compatible)
  - --store=thanos-receiver:10901              # Connect to the receiver's store API
```

**Why Thanos instead of direct Prometheus?** Thanos provides:
- **Long-term retention** — Prometheus has 7-day local retention; Thanos stores metrics indefinitely
- **Global view** — Thanos Query can aggregate multiple Prometheus instances (future nodes)
- **Downsampling** — Older metrics become less granular, saving storage

---

## 4. Setup Steps

### 4.1 Initial Deployment

```bash
# On the analytics server (eanuat — 192.168.12.15)

# 1. Create directory structure
sudo mkdir -p /opt/analytics/data/{loki,grafana,thanos-receive}

# 2. Set correct ownership for container volumes
sudo chown -R 10001:10001 /opt/analytics/data/loki      # Loki runs as UID 10001
sudo chown -R 472:472 /opt/analytics/data/grafana        # Grafana runs as UID 472
sudo chown -R 1001:1001 /opt/analytics/data/thanos-receive # Thanos runs as UID 1001

# 3. Copy config files
#   Place docker-compose.yml, loki-config.yml, grafana-datasource.yml in /opt/analytics/

# 4. Start all services
cd /opt/analytics
sudo docker-compose up -d

# 5. Verify all containers are UP
sudo docker ps --format 'table {{.Names}}\t{{.Status}}'
```

### 4.2 Expected Output

```
NAMES                         STATUS
analytics_loki_1              Up 2 days
analytics_grafana_1           Up 2 days
analytics_thanos-receiver_1   Up 2 days
analytics_thanos-query_1      Up 2 days
```

### 4.3 Smoke Tests

```bash
# Loki
curl http://192.168.12.15:3100/ready
# → "ready"

# Grafana
curl http://192.168.12.15:3000/api/health
# → {"version":"10.2.3","database":"ok"}

# Thanos Receiver
curl http://192.168.12.15:10909/-/healthy
# → HTTP 200

# Thanos Query
curl http://192.168.12.15:9090/-/healthy
# → HTTP 200
```

### 4.4 Data Ingestion Verification

```bash
# Check Loki has received log labels
curl -s -G 'http://192.168.12.15:3100/loki/api/v1/label/app/values'
# → {"status":"success","data":["apim-access-api","apim-gateway","apim-tomcat"]}

# Check Thanos has received metrics
curl -s 'http://192.168.12.15:9090/api/v1/query?query=up'
# → {"status":"success","data":{"result":[{"metric":{"job":"apim-jmx"},"value":[...]}]}}
```

### 4.5 Deploying Dashboards & Alerts

**Option A — API deployment (recommended, no restart):**
```bash
# From MC03:
bash /home/ubuntu/_newAnalytic/opt/analytics/scripts/deploy-dashboards.sh 192.168.12.15
bash /home/ubuntu/_newAnalytic/opt/analytics/scripts/deploy-alerts.sh 192.168.12.15
```

**Option B — File provisioning (requires Grafana restart):**
```yaml
# Add to docker-compose.yml grafana volumes:
volumes:
  - ./grafana-datasource.yml:/etc/grafana/provisioning/datasources/datasource.yml
  - ./data/grafana:/var/lib/grafana
  - ./provisioning/dashboards/dashboard-prov.yml:/etc/grafana/provisioning/dashboards/dashboard-prov.yml
  - ./dashboards:/etc/grafana/provisioning/dashboards/definitions
  - ./provisioning/alert-rules.yml:/etc/grafana/provisioning/alerting/rules.yml
```

---

## 5. Network Map

```
APIM Server (MC03)                    Analytics Server (eanuat)
────────────────────                  ────────────────────────
Prometheus :9090  ──remote_write──▶   Thanos Receiver :19291
                                       └─ gRPC :10901 ──▶ Thanos Query :9090
Promtail :9080    ──Loki push──────▶   Loki :3100
                                       │
                                       └── Grafana :3000
```

**Note:** All inter-service communication uses Docker Compose DNS names (`loki`, `thanos-query`, `thanos-receiver`). External clients (browsers, Prometheus on MC03) connect via the host IP `192.168.12.15`.

---

## 6. Maintenance & Troubleshooting

### Permission Fixes

```bash
sudo chown -R 10001:10001 /opt/analytics/data/loki
sudo chown -R 472:472 /opt/analytics/data/grafana
sudo chown -R 1001:1001 /opt/analytics/data/thanos-receive
```

### Restart All Services

```bash
cd /opt/analytics && sudo docker-compose restart
```

### View Container Logs

```bash
sudo docker logs analytics_loki_1 -f
sudo docker logs analytics_grafana_1 -f
sudo docker logs analytics_thanos-receiver_1 -f
```

### Resource Limits (docker-compose.yml)

```yaml
services:
  loki:
    deploy:
      resources:
        limits:
          memory: 2G
    # Add similarly for grafana, thanos-receiver, thanos-query
```

---

## 7. Related Project Files

| File | Purpose |
|---|---|
| `~/newAnalytic/opt/analytics/docker-compose.yml` | Docker Compose manifest |
| `~/newAnalytic/opt/analytics/loki-config.yml` | Loki configuration reference |
| `~/newAnalytic/opt/analytics/grafana-datasource.yml` | Grafana datasource provisioning |
| `~/newAnalytic/opt/analytics/dashboards/api-operations.json` | API Operations dashboard definition |
| `~/newAnalytic/opt/analytics/dashboards/business-analytics.json` | Business Analytics dashboard definition |
| `~/newAnalytic/opt/analytics/provisioning/alert-rules.yml` | Alert rules (provisioning format) |
| `~/newAnalytic/opt/analytics/scripts/deploy-dashboards.sh` | Dashboard deployment script |
| `~/newAnalytic/opt/analytics/scripts/deploy-alerts.sh` | Alert deployment script |
| `~/newAnalytic/IMPLEMENTATION.md` | Full migration runbook |
| `~/newAnalytic/PLAN.md` | Migration strategy |
