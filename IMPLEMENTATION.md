# Implementation Guide: APIM Logging Migration to Loki/Grafana/Thanos

## Architecture Stack Overview

### Data Flow

```
APIM Server (bare metal)                              Analytics Server (Docker)
=====================================================================================

[APIM Java Process]
  ├── SESynapseLogHandler (custom)
  │     └── writes access_api.log  ──────┐
  ├── JMX Exporter (port 9100)           │
  │     └── /metrics (JVM MBeans)  ──┐   │
  └── Tomcat Valve                         │
        └── writes http_access_*.log  ──┐ │
                                        │ │                    ┌──────────────────────┐
[Nginx]                                │ │                    │  Loki (port 3100)     │
  └── writes apim_access.log  ──────────┤ ├── Promtail ──────▶│  Store logs           │
                                        │ │   (port 9080)     │  Labels: app, job     │
[Prometheus (port 9090)]               │ │                    └──────────┬───────────┘
  └── scrapes localhost:9100  ──────────┘ │                               │
  └── remote_write ───────────────────────┘──▶  ┌──────────────────┐     │
                                                 │  Thanos Receiver │     │
                                                 │  (port 19291)    │     │
                                                 └────────┬─────────┘     │
                                                          │               │
                                                 ┌────────▼─────────┐     │
                                                 │  Thanos Query    │     │
                                                 │  (port 9090)     │     │
                                                 └────────┬─────────┘     │
                                                          │               │
                                                 ┌────────▼───────────────▼──┐
                                                 │  Grafana                 │
                                                 │  (port 3000)             │
                                                 │  ├─ Loki datasource      │
                                                 │  └─ Thanos datasource    │
                                                 └──────────────────────────┘
```

### Component Details

| Component | Version | Port | Purpose | Config File |
|---|---|---|---|---|
| SESynapseLogHandler | 1.1.7.0 | (in-process) | Writes `access_api.log` with APIM fields | `synapse-handlers.xml` |
| JMX Exporter | 0.19.0 | 9100 | JVM MBeans to Prometheus | `jmx-exporter-config.yml` |
| Prometheus | 2.48.1 | 9090 | Scrape metrics, remote write | `prometheus.yml` |
| Promtail | 2.9.2 | 9080 | Ship logs to Loki | `promtail-config.yml` |
| Loki | 2.9.2 | 3100 | Log storage | `loki-config.yml` |
| Grafana | 10.2.3 | 3000 | Dashboards | `grafana-datasource.yml` |
| Thanos | 0.33.0 | 19291/10909/9090 | Metrics storage | docker-compose args |

### Key Design Decisions

1. **Keep SESynapseLogHandler** — only source of APIM-specific fields (API name, subscriber, key type, application name).
2. **Drop http_gw*.log** — nginx access log provides richer fields: real client IP, `$upstream_response_time`, `$body_bytes_sent`, `$request_time`.
3. **Two control knobs for buildMessage()** — see Appendix A for bytecode analysis.
4. **Dual datasources in Grafana** — Loki for logs, Thanos for metrics. Separate queries per panel type.

---

## Log Sources Comparison

### Why Keep access_api.log

The `access_api.log` written by `SESynapseLogHandler` is the **only log source** containing APIM-specific fields:

| Required Field | `access_api.log` | Nginx access log | `http_access_*.log` |
|---|---|---|---|
| API name | Yes | No | No |
| Subscriber/client | Yes | No | No |
| Caller IP (X-Forwarded-For) | Yes | Yes (`$http_x_forwarded_for`) | No (Tomcat only) |
| API owner | Yes | No | No |
| Request size | No (not collected) | Yes (`$content_length`) | Yes (add `%I`) |
| Response size | Yes (0 if buildMsg disabled) | Yes (`$body_bytes_sent`, wire-accurate) | Yes (`%b`) |
| Authorization type | Yes (`keyType`) | No | No |
| Backend time | Yes | Yes (`$upstream_response_time`) | No |
| Total time | Yes | Yes (`$request_time`) | Yes (add `%D`) |
| HTTP status | Yes | Yes (`$status`) | Yes |
| Request ID | Yes (`X-TB-TraceId`) | Yes (`$http_x_request_id`) | Yes (`%{X-Request-Id}i`) |

If we removed `SESynapseLogHandler`, we would permanently lose ~5 fields that only exist in the synapse message context.

### Why Drop http_gw*.log

| Aspect | `http_gw*.log` | Nginx access log | Winner |
|---|---|---|---|
| Client IP | `127.0.0.1` always (nginx proxy) | Real client IP (`$remote_addr`) | **Nginx** |
| Response size | `%b` (wire bytes) | `$body_bytes_sent` (same accuracy) | Tie |
| Backend time | Not available | `$upstream_response_time` | **Nginx** |
| Request size | Not available | `$content_length` | **Nginx** |
| Correlation ID | From header | From header (same) | Tie |
| Maintenance | Extra log rotation, format fix needed | Already configured | **Nginx** |
| Passthrough overhead | Incremental (passthrough parsing) | Zero (measured at proxy level) | **Nginx** |

**Conclusion**: Nginx log covers every field `http_gw` has, plus backend time and request size that `http_gw` lacks. Dropping `http_gw*.log` eliminates one log rotation, one Promtail job, and reduces APIM I/O with no loss of information.

**Caveat**: If any traffic reaches the gateway without passing through nginx (e.g., direct access to port 8280), `http_gw` would capture that traffic. In the current architecture nginx is the sole entry point.

---

## I. APIM Server Configuration Changes

### I.1 Disable ES Posting in the Handler

**File**: `/opt/stack/runtime/apim/repository/conf/elastic.json`

Verify current state:
```bash
cat /opt/stack/runtime/apim/repository/conf/elastic.json
```

Expected after change:
```json
{"enable":false,"cacheTime":60,"domainList":["https://eanuat.beebuddy.net:9200"],"filterStringList":["APIM-healthcheck","webhealthy","/apim/apis/internal","/techberry/internal/services/apim"]}
```

If `"enable"` is `true`, change it:
```bash
sed -i 's/"enable":true/"enable":false/' /opt/stack/runtime/apim/repository/conf/elastic.json
```

**What this does**: `SELogTrackUtil.isElasticEnable()` checks this flag — when false, `postElastic()` returns immediately. The handler still writes to `access_api.log` (done via `SynapseLog.auditDebug()` before the ES check).

**Rollback**: Set `"enable"` back to `true`:
```bash
sed -i 's/"enable":false/"enable":true/' /opt/stack/runtime/apim/repository/conf/elastic.json
```

---

### I.2 Disable APIM Analytics Infrastructure

**File**: `/opt/stack/runtime/apim/repository/conf/api-manager.xml`

**Change 1**: Set `<Analytics><Enabled>` to `false`:
```xml
<Analytics>
    <Enabled>false</Enabled>
```

**Change 2**: Set `<PublishResponseMessageSize>` to `false`:
```xml
<PublishResponseMessageSize>false</PublishResponseMessageSize>
```

**Why both are needed**: See Appendix A for the full bytecode analysis. In summary:
- `<Enabled>false</Enabled>` prevents `APIMgtResponseHandler` from calling `RelayUtils.buildMessage()` entirely.
- `<PublishResponseMessageSize>false</PublishResponseMessageSize>` prevents the custom handler's `getContentLength()` from falling back to `buildMessage()` when `Content-Length` header is missing.

**Tradeoff**: Response size in `access_api.log` will show as 0. If you need response size, set `PublishResponseMessageSize` to `true` — then `buildMessage()` is called only when the backend omits `Content-Length`.

**Verify**:
```bash
grep -A5 "<Analytics>" /opt/stack/runtime/apim/repository/conf/api-manager.xml
grep "PublishResponseMessageSize" /opt/stack/runtime/apim/repository/conf/api-manager.xml
```

**Rollback**: Restore from backup:
```bash
cp backup_apim_conf/api-manager.xml.beforeNewAna /opt/stack/runtime/apim/repository/conf/api-manager.xml
```

---

### I.3 Keep SESynapseLogHandler As-Is

**File**: `/opt/stack/runtime/apim/repository/conf/synapse-handlers.xml`

**No change needed**. The handler continues to:
1. Run on every API request/response
2. Record timestamps and latencies
3. Extract HTTP headers
4. Extract APIM context (API name, subscriber, owner, key type)
5. Write `||`-delimited records to `access_api.log`
6. Skip ES posting (because `elastic.json enable=false`)

**Rollback**: N/A (no change was made).

---

### I.4 Keep log4j.properties As-Is

**File**: `/opt/stack/runtime/apim/repository/conf/log4j.properties`

**No change needed**. The `API_ACCESSFILE` appender and the handler logger remain active. The `log4j.logger.com.techberry.esb.log.usage.publisher=ALL` line can remain — it only affects debug logging, not data flow (the publisher won't be called because analytics is disabled).

**Rollback**: N/A.

---

### I.5 Disable http_gw*.log

**File**: `/opt/stack/runtime/apim/repository/conf/access-log.properties`

Comment out the log prefix to stop `http_gw*.log` creation:
```bash
sed -i 's/^access_log_prefix=/#access_log_prefix=/' /opt/stack/runtime/apim/repository/conf/access-log.properties
```

Verify:
```bash
grep "^access_log_prefix" /opt/stack/runtime/apim/repository/conf/access-log.properties
# Output: #access_log_prefix=http_gw   (commented out)
```

**APIM restart required** for this change to take effect.

**Rollback**: Restore original:
```bash
cp backup_apim_conf/access-log.properties /opt/stack/runtime/apim/repository/conf/access-log.properties
```

---

### I.6 Enhance Tomcat Access Log

**File**: `/opt/stack/runtime/apim/repository/conf/tomcat/catalina-server.xml`

Find the AccessLogValve pattern and replace with:
```xml
<Valve className="org.apache.catalina.valves.AccessLogValve" directory="${carbon.home}/repository/logs"
       prefix="http_access_" suffix=".log"
       pattern="%h %l %u %t &quot;%r&quot; %s %b %D &quot;%{X-Forwarded-For}i&quot; &quot;%{X-Request-Id}i&quot; &quot;%{Referer}i&quot; &quot;%{User-Agent}i&quot;"/>
```

Changes from current `combined` pattern:
- Added `%D` (response time in milliseconds)
- Added `%{X-Forwarded-For}i` (client IP from proxy)
- Added `%{X-Request-Id}i` (correlation ID)
- Kept `%{Referer}i` and `%{User-Agent}i` from `combined`

**APIM restart required**.

**Rollback**: Restore the original `combined` pattern.

---

### I.7 Fix JVM G1GC Parameters

**File**: `/opt/stack/runtime/apim/bin/wso2server.sh`

**Current** (with typo `G1RegionSize`):
```bash
#JVM_MEM_OPTS="-Xms3072m -Xmx3072m -XX:MaxPermSize=1024m"
JVM_MEM_OPTS="-Xms5120m -Xmx5120m -XX:MaxPermSize=1024m -XX:+UseG1GC"
# -XX:MaxGCPauseMillis=200 -XX:InitiatingHeapOccupancyPercent=45 -XX:G1RegionSize=16m"
```

**Replace with** (corrected `G1HeapRegionSize`, heap 4G, uncommented flags):
```bash
JVM_MEM_OPTS="-Xms4g -Xmx4g -XX:MaxPermSize=1024m -XX:+UseG1GC \
  -XX:MaxGCPauseMillis=200 -XX:InitiatingHeapOccupancyPercent=45 -XX:G1HeapRegionSize=16m"
```

**Note**: `-XX:G1RegionSize` is WRONG — JVM rejects it with "Unrecognized VM option". The correct name is `-XX:G1HeapRegionSize`. Also note the shell syntax: `\` continuation at end of first line and closing `"` only at end of all lines.

**Heap tuning rationale**: Changed from 5G to 4G. On an 11G system, a 5G heap + 1G permgen + ~500M-1G JVM native = ~6.5-7G JVM footprint, leaving only ~4G for OS page cache (critical for database I/O). At 4G heap, the JVM footprint is ~5.5G, leaving 5.5G for page cache. The gateway with 4G heap can handle 500+ concurrent requests on 6 cores.

**Rollback**: Restore the original JVM_MEM_OPTS line or revert the file from backup.

---

### I.8 Restart APIM

> Always restart APIM via `systemctl` or the wrapper script. Never run `wso2server.sh` directly as root.

```bash
# Preferred — via systemd
systemctl start apim

# Alternative — via wrapper script
sudo -u apimrun /opt/stack/runtime/apim/bin/wso2server.sh restart

# Verify
sleep 20
ps aux | grep carbon | grep -v grep
ss -tlnp | grep -E "9443|9763|8280|8243"
```

**Post-restart verification**:
- `access_api.log` still being written: `tail -f /opt/stack/runtime/apim/repository/logs/access_api.log`
- `http_access_*.log` includes `%D` field: `tail -1 /opt/stack/runtime/apim/repository/logs/http_access_*.log | grep -E "[0-9]+\"$"`
- No data sent to Elasticsearch: `journalctl -u apim | grep -i elastic`

**Rollback**: Restore all backed-up config files, revert wso2server.sh, then restart APIM.

---

## II. Nginx Configuration

### II.1 Log Format and Trace ID

**File**: `/opt/stack/nginx/conf/nginx.wildfly.conf`

Add the trace ID map and custom log format:
```nginx
# Map X-TB-TraceId to final trace ID (prefer X-TB-TraceId, fall back to request ID)
map $http_x_tb_traceid $final_trace_id {
    default $http_x_tb_traceid;
    ""      $http_x_request_id;
}

# Custom log format for APIM traffic
log_format apim_extended '$remote_addr - $remote_user [$time_local] '
                         '"$request" $status $body_bytes_sent '
                         '$request_time $upstream_response_time '
                         '"$http_x_forwarded_for" "$http_x_request_id"';

access_log /var/log/nginx/apim_access.log apim_extended;
```

Apply to the location/server block:
```nginx
proxy_set_header X-TB-TraceId $final_trace_id;
```

**Nginx fields captured and why they are better than http_gw**:

| Nginx variable | Captures | Advantage over http_gw |
|---|---|---|
| `$body_bytes_sent` | Response body bytes (wire-accurate) | No `buildMessage()` needed |
| `$request_time` | Total time including nginx queuing | More realistic user-perceived latency |
| `$upstream_response_time` | Time waiting for APIM backend | `http_gw` has NO equivalent |
| `$http_x_forwarded_for` | Real client IP from upstream proxy | `http_gw` always records `127.0.0.1` |
| `$content_length` | Request body size | `http_gw` has NO equivalent |

**Also update template**: `/opt/stack/nginx/conf/template/nginx.wildfly.conf` with the same changes (this is the source template used by the `loadlicense` script — both must match).

**Files to update (all must be in sync)**:
| File | Role |
|---|---|
| `/opt/stack/nginx/conf/nginx.wildfly.conf` | Main nginx config |
| `/opt/stack/nginx/conf/template/nginx.wildfly.conf` | Template used by loadlicense |
| `/opt/iConsole/conf/nginx/http.conf.enable` | iConsole source template (http) |
| `/opt/iConsole/conf/nginx/https.conf.enable` | iConsole source template (https) |

### II.2 Reload Nginx

```bash
# Test config first
sudo /opt/stack/nginx/sbin/nginx -t -c /opt/stack/nginx/conf/nginx.wildfly.conf

# Reload if test passes
sudo /opt/stack/nginx/sbin/nginx -s reload -c /opt/stack/nginx/conf/nginx.wildfly.conf
```

**Rollback**: Restore configs from `backup_nginx_conf/` and reload:
```bash
sudo cp backup_nginx_conf/nginx.wildfly.conf /opt/stack/nginx/conf/
sudo cp backup_nginx_conf/http.conf.enable /opt/iConsole/conf/nginx/
sudo cp backup_nginx_conf/https.conf.enable /opt/iConsole/conf/nginx/
sudo /opt/stack/nginx/sbin/nginx -t -c /opt/stack/nginx/conf/nginx.wildfly.conf
sudo /opt/stack/nginx/sbin/nginx -s reload -c /opt/stack/nginx/conf/nginx.wildfly.conf
```

---

## III. Elasticsearch Cleanup & Rollback

### III.1 Assess Current ES State

```bash
# Check overall disk usage
df -h

# Check ES cluster health and disk
curl -s http://eanuat.beebuddy.net:9200/_cat/allocation?v

# List all indices sorted by size (largest first)
curl -s 'http://eanuat.beebuddy.net:9200/_cat/indices?v&s=pri.store.size:desc'
```

Custom APIM indices to clean:

| Index | Content |
|---|---|
| `apim_analytic` | Request/response analytics from SESynapseLogHandler |
| `apim_usage` | Usage statistics from APIMgtUsageDataBridgeDataPublisher |
| `apim_fault` | Fault events |
| `apim_throttle` | Throttling events |
| `apim_alert` | Alert events |

Also check for ES system indices (`.monitoring-*`, `.ds-ilm-history-*`, `.watcher-history-*`) consuming disk.

### III.2 Backup ES Index Mappings

Save the schema (mappings + settings) before deleting data:
```bash
BACKUP_DIR=~/es-backup-$(date +%Y%m%d)
mkdir -p "$BACKUP_DIR"

INDICES="apim_analytic apim_usage apim_fault apim_throttle apim_alert"

for idx in $INDICES; do
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://eanuat.beebuddy.net:9200/$idx")
  if [ "$HTTP_CODE" = "200" ]; then
    echo "[OK] Backing up mapping for: $idx"
    curl -s "http://eanuat.beebuddy.net:9200/$idx/_mapping?pretty" > "$BACKUP_DIR/${idx}_mapping.json"
    curl -s "http://eanuat.beebuddy.net:9200/$idx/_settings?pretty" > "$BACKUP_DIR/${idx}_settings.json"
  else
    echo "[SKIP] $idx not found (HTTP $HTTP_CODE)"
  fi
done

# Package the backup (very small, just mappings)
tar czf ~/es-mappings-backup-$(date +%Y%m%d).tgz -C "$BACKUP_DIR" .
echo "Backup complete: ~/es-mappings-backup-$(date +%Y%m%d).tgz"
ls -lh ~/es-mappings-backup-$(date +%Y%m%d).tgz
```

### III.3 Delete APIM Indices to Free Space

```bash
for idx in apim_analytic apim_usage apim_fault apim_throttle apim_alert; do
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://eanuat.beebuddy.net:9200/$idx")
  if [ "$HTTP_CODE" = "200" ]; then
    echo "Deleting index: $idx"
    curl -s -X DELETE "http://eanuat.beebuddy.net:9200/$idx"
  fi
done

# Also delete ES system indices (usually the biggest consumer)
curl -s -X DELETE 'http://eanuat.beebuddy.net:9200/.monitoring-*?expand_wildcards=all'
curl -s -X DELETE 'http://eanuat.beebuddy.net:9200/.ds-ilm-history-*?expand_wildcards=all'
curl -s -X DELETE 'http://eanuat.beebuddy.net:9200/.watcher-history-*?expand_wildcards=all'

# Flush and force-merge
curl -s -X POST 'http://eanuat.beebuddy.net:9200/_flush'
curl -s -X POST 'http://eanuat.beebuddy.net:9200/_forcemerge?only_expunge_deletes=true'
curl -s -X POST 'http://eanuat.beebuddy.net:9200/_cache/clear'
```

### III.4 Verify Freed Space

```bash
df -h | grep -E "elasticsearch|/data|/opt|/var"
curl -s 'http://eanuat.beebuddy.net:9200/_cat/allocation?v'
```

### III.5 ES Rollback (Recreate Indices from Backup)

```bash
BACKUP=~/es-mappings-backup-20260714.tgz
tar xzf "$BACKUP" -C /tmp/es-restore

for json in /tmp/es-restore/apim_*_mapping.json; do
  idx=$(basename "$json" | sed 's/_mapping.json//')
  # Recreate with saved mapping
  curl -s -X PUT "http://eanuat.beebuddy.net:9200/$idx" \
    -H 'Content-Type: application/json' \
    -d @"$json"
  echo "Restored mapping for: $idx"
done

# Verify
curl -s 'http://eanuat.beebuddy.net:9200/_cat/indices?v'
```

### III.6 Emergency: ES Unreachable Due to Full Disk

When disk is 100% full, `docker exec` also fails with:
```
failed to create runc console socket: mkdir /tmp/ptyXXX: read-only file system
```

In this case, delete ES data directly from the **host filesystem**:

```bash
# Find the ES data directory
docker inspect <es-container-id> | grep -A5 "Source" | grep -i "data"

# Delete indices and stale state
rm -rf /<host-path-to-es-data>/nodes/0/indices/*
rm -rf /<host-path-to-es-data>/nodes/0/translog/*
rm -rf /<host-path-to-es-data>/nodes/0/_state/*

# Restart ES
docker restart <es-container-id>
sleep 15
curl -s http://<es-host>:9200/_cat/allocation?v
```

### III.7 Preserve Existing Kibana Dashboards

Export for rollback insurance:
```bash
curl -s -X POST "http://localhost:5601/api/saved_objects/_export" \
  -H "kbn-xsrf: true" \
  -H "Content-Type: application/json" \
  -d '{"type":["dashboard","visualization","search","index-pattern","config","url"]}' \
  -o ~/kibana-export-$(date +%Y%m%d).ndjson
```

**Reimporting**: Stack Management > Saved Objects > Import > select the `.ndjson` file.

---

## IV. New Stack Deployment (Analytics Server)

### IV.1 Directory Setup

```bash
export ANALYTICS=/opt/analytics
mkdir -p $ANALYTICS/data/{loki,grafana,thanos-receive}
```

### IV.2 Docker Compose

**File**: `/opt/analytics/docker-compose.yml`

```yaml
version: "3.3"
services:
  loki:
    image: grafana/loki:2.9.2
    ports:
      - "3100:3100"
    volumes:
      - ./loki-config.yml:/etc/loki/local-config.yaml
      - ./data/loki:/loki
    command: -config.file=/etc/loki/local-config.yaml
    restart: unless-stopped
    user: "10001:10001"

  grafana:
    image: grafana/grafana:10.2.3
    ports:
      - "3000:3000"
    environment:
      - GF_AUTH_ANONYMOUS_ENABLED=true
      - GF_AUTH_ANONYMOUS_ORG_ROLE=Admin
    volumes:
      - ./grafana-datasource.yml:/etc/grafana/provisioning/datasources/datasource.yml
      - ./data/grafana:/var/lib/grafana
    restart: unless-stopped
    user: "472:472"

  thanos-receiver:
    image: quay.io/thanos/thanos:v0.33.0
    command:
      - receive
      - --tsdb.path=/thanos/receive
      - --grpc-address=0.0.0.0:10901
      - --http-address=0.0.0.0:10909
      - --receive.default-tenant-id=default
      - --remote-write.address=0.0.0.0:19291
      - --label=receive_replica="analytics-eanuat"
    ports:
      - "19291:19291"
      - "10909:10909"
    volumes:
      - ./data/thanos-receive:/thanos/receive
    restart: unless-stopped
    user: "1001:1001"

  thanos-query:
    image: quay.io/thanos/thanos:v0.33.0
    command:
      - query
      - --grpc-address=0.0.0.0:10902
      - --http-address=0.0.0.0:9090
      - --store=thanos-receiver:10901
    ports:
      - "9090:9090"
    restart: unless-stopped
```

### IV.3 Loki Config

**File**: `/opt/analytics/loki-config.yml`

```yaml
auth_enabled: false
server:
  http_listen_port: 3100
ingester:
  lifecycler:
    address: 127.0.0.1
    ring:
      kvstore:
        store: inmemory
      replication_factor: 1
  chunk_idle_period: 5m
  chunk_retain_period: 30s
  wal:
    enabled: true
    dir: /loki/wal
schema_config:
  configs:
    - from: 2020-10-24
      store: boltdb-shipper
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
    directory: /loki/chunks
limits_config:
  reject_old_samples: false
  retention_period: 720h   # 30 days
compactor:
  working_directory: /loki/compactor
  shared_store: filesystem
```

### IV.4 Grafana Datasource Provisioning

**File**: `/opt/analytics/grafana-datasource.yml`

```yaml
apiVersion: 1
datasources:
  - name: Loki
    type: loki
    access: proxy
    url: http://loki:3100
    isDefault: true

  - name: Thanos
    type: prometheus
    access: proxy
    url: http://thanos-query:9090
    isDefault: false
```

### IV.5 Fix Permissions

```bash
sudo chown -R 10001:10001 /opt/analytics/data/loki
sudo chown -R 472:472    /opt/analytics/data/grafana
sudo chown -R 1001:1001  /opt/analytics/data/thanos-receive
```

### IV.6 Start the Stack

```bash
cd /opt/analytics
docker-compose up -d
```

### IV.7 Verify

```bash
curl -s http://localhost:3100/loki/api/v1/labels
curl -s -o /dev/null -w "%{http_code}" http://localhost:3000
curl -s -o /dev/null -w "%{http_code}" http://localhost:10909/-/healthy
curl -s -o /dev/null -w "%{http_code}" http://localhost:9090/-/healthy
docker-compose ps
```

**Rollback**: `cd /opt/analytics && docker-compose down`

---

## V. JMX Exporter + Prometheus (APIM Server)

### V.1 Install JMX Exporter

```bash
cd /opt/stack/runtime/apim/bin
curl -L -O https://repo1.maven.org/maven2/io/prometheus/jmx/jmx_prometheus_javaagent/0.19.0/jmx_prometheus_javaagent-0.19.0.jar
```

### V.2 Create JMX Exporter Config

**File**: `/opt/stack/runtime/apim/conf/jmx-exporter-config.yml`

```yaml
---
rules:
  # JVM heap / non-heap
  - pattern: 'java.lang:type=Memory'
    name: java_lang_memory
    type: GAUGE
    labels:
      area: $MemType
    attrNameSnakeCase: true

  # Garbage collection
  - pattern: 'java.lang:type=GarbageCollector,name=(.*)'
    name: java_lang_gc_$1
    type: GAUGE
    attrNameSnakeCase: true

  # Threading
  - pattern: 'java.lang:type=Threading'
    name: java_lang_threading
    type: GAUGE
    attrNameSnakeCase: true

  # Operating System (CPU)
  - pattern: 'java.lang:type=OperatingSystem'
    name: java_lang_os
    type: GAUGE
    attrNameSnakeCase: true

  # WSO2 Carbon ServerAdmin uptime
  - pattern: 'org.wso2.carbon:type=ServerAdmin'
    name: wso2_carbon_server
    type: GAUGE
    attrNameSnakeCase: true

  # Synapse statistics (if enabled)
  - pattern: 'org.apache.synapse:type=*,name=*'
    name: synapse_$1_$2
    type: GAUGE
    attrNameSnakeCase: true
```

### V.3 Add Java Agent to APIM Startup

**File**: `/opt/stack/runtime/apim/bin/wso2server.sh`

After the `JVM_MEM_OPTS` line, add:
```bash
# JMX Exporter for Prometheus
JMX_EXPORTER="-javaagent:/opt/stack/runtime/apim/bin/jmx_prometheus_javaagent-0.19.0.jar=9100:/opt/stack/runtime/apim/conf/jmx-exporter-config.yml"
```

Then append `$JMX_EXPORTER` to the `$JAVACMD` invocation line (before the classpath).

**Verify after restart**:
```bash
curl -s http://localhost:9100/metrics | head -20
```

### V.4 JMX Exporter Performance Impact Analysis

This section answers: **what is the performance cost of adding JMX Exporter to the APIM Java process?**

#### CPU Overhead

The JMX Exporter uses **JMX polling** — on each scrape, it calls `MBeanServerConnection.getAttribute()` for each configured MBean attribute. The number of attributes is controlled by the rules in the config file above (~50-100 MBeans per scrape).

| Scrape Interval | Estimated CPU Overhead | Notes |
|---|---|---|
| 15s (recommended) | < 0.1% per core | Effectively zero — 100 JMX calls every 15s |
| 5s (aggressive) | ~0.2-0.3% per core | Only needed if you need sub-15s granularity |
| 1s (not recommended) | ~0.5-1% per core | May be visible in CPU profiles |

**Recommendation**: Use 15s-30s scrape interval for production. At this rate, the JMX Exporter overhead is lost in background noise.

#### Memory Overhead

| Source | Memory | Type |
|---|---|---|
| javaagent JAR | ~5 MB | Loaded into Metaspace (not heap) |
| MBean attribute cache | ~1-2 MB | Heap — one scrape result stored at a time |
| Per-scrape allocation | ~50-100 KB | Temporary objects, GC'd after each scrape |

**Total**: ~7 MB additional memory footprint. Negligible on a 4 GB heap.

#### Garbage Collection Impact

The JMX Exporter:
- Does **NOT** force or trigger GC cycles
- Reads read-only GC counter metrics (`CollectionCount`, `CollectionTime`)
- Allocates temporary objects during scrape serialization (~50-100 KB per scrape)
- At 15s interval, this adds < 5 MB/min of allocation rate — insignificant next to APIM's normal allocation rate (hundreds of MB/min)

#### Network Overhead

Prometheus scrapes from `localhost:9100` — all traffic is local loopback. No external network latency or bandwidth is consumed.

#### Worst-Case Scenario

If you configure an extremely aggressive scrape interval (1s) AND add dozens of custom MBean patterns matching frequently-changing values, you could see:
- Up to 1% CPU per core
- Higher temporary allocation rate (~500 KB/s)
- Potential contention on the JMX MBeanServer lock if APIM itself is also doing JMX operations

**Real-world data from similar deployments** (WSO2 APIM + JMX Exporter):
- WSO2 recommends JMX Exporter in their production documentation
- Multiple production deployments at 15s scrape intervals report zero measurable overhead
- The JMX Exporter is passive — it only reads when Prometheus pulls. No background threads.

#### Summary

| Concern | Impact at 15s Interval | Verdict |
|---|---|---|
| CPU | < 0.1% per core | Negligible |
| Heap | ~7 MB total | Negligible on 4G heap |
| GC pressure | < 5 MB/min additional allocation | Negligible |
| Network | Loopback only | Zero external cost |
| Risk of instability | Extremely low | WSO2-recommended; remove single line to revert |

**Rollback**: Remove the `JMX_EXPORTER` line from `wso2server.sh` and the `-javaagent` argument from the `$JAVACMD` line, then restart APIM.

### V.5 Install and Configure Prometheus

```bash
cd /opt
curl -L -O https://github.com/prometheus/prometheus/releases/download/v2.48.1/prometheus-2.48.1.linux-amd64.tar.gz
tar xzf prometheus-2.48.1.linux-amd64.tar.gz
mv prometheus-2.48.1.linux-amd64 /opt/prometheus
```

**File**: `/opt/prometheus/prometheus.yml`

```yaml
global:
  scrape_interval: 15s
  evaluation_interval: 15s

scrape_configs:
  - job_name: apim-jmx
    static_configs:
      - targets: ["localhost:9100"]
        labels:
          service: apim
          instance: apim-node-1

remote_write:
  - url: "http://<ANALYTICS_SERVER_IP>:19291/api/v1/receive"
    queue_config:
      max_samples_per_send: 500
      min_shards: 2
```

**File**: `/etc/systemd/system/prometheus.service`

```ini
[Unit]
Description=Prometheus metrics collector
After=network.target

[Service]
Type=simple
User=apimrun
ExecStart=/opt/prometheus/prometheus \
  --config.file=/opt/prometheus/prometheus.yml \
  --storage.tsdb.path=/opt/prometheus/data \
  --storage.tsdb.retention.time=7d \
  --web.listen-address=:9090
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
```

```bash
chown -R apimrun:apimrun /opt/prometheus
systemctl daemon-reload
systemctl enable prometheus
systemctl start prometheus
```

**Verify**:
```bash
curl -s http://localhost:9090/api/v1/label/__name__/values | head -20
curl -s http://localhost:9090/api/v1/targets | grep remote_write
```

**Rollback**: `systemctl stop prometheus && systemctl disable prometheus`

---

## VI. Promtail (APIM Server)

### VI.1 Install

```bash
curl -L -o /usr/local/bin/promtail "https://github.com/grafana/loki/releases/download/v2.9.2/promtail-linux-amd64"
chmod +x /usr/local/bin/promtail
promtail --version
```

### VI.2 Promtail Config (3 Scrape Jobs)

**File**: `/opt/stack/runtime/apim/promtail-config.yml`

```yaml
server:
  http_listen_port: 9080
  grpc_listen_port: 0

positions:
  filename: /opt/stack/runtime/apim/promtail-positions.yml

clients:
  - url: http://192.168.12.15:3100/loki/api/v1/push

scrape_configs:
  # access_api.log (rich APIM data from SESynapseLogHandler)
  - job_name: apim-access-api
    static_configs:
      - targets: [localhost]
        labels:
          job: apim
          app: apim-access-api
          __path__: /opt/stack/runtime/apim/repository/logs/access_api.log
    pipeline_stages:
      - regex:
          expression: '^(?P<log_date>\S+)\|\|(?P<log_time>\S+)\|\|(?P<tracking_id>\S+)\|\|(?P<status_code>\d+)\|\|(?P<host_name>\S+)\|\|(?P<host_ips>[^|]+)\|\|(?P<source_address>[^|]*)\|\|(?P<user_agent>[^|]*)\|\|(?P<consumer_key>[^|]*)\|\|(?P<key_type>[^|]*)\|\|(?P<username>[^|]*)\|\|(?P<application_name>[^|]*)\|\|(?P<application_id>[^|]*)\|\|(?P<application_owner>[^|]*)\|\|(?P<tier>[^|]*)\|\|(?P<protocol>[^|]*)\|\|(?P<http_method>[^|]*)\|\|(?P<context_path>[^|]*)\|\|(?P<api_uri>[^|]*)\|\|(?P<resource_uri>[^|]*)\|\|(?P<target_endpoint>[^|]*)\|\|(?P<response_size>[^|]*)\|\|(?P<error_code>[^|]*)\|\|(?P<error_message>[^|]*)\|\|(?P<request_timestamp>[^|]*)\|\|(?P<end_time>[^|]*)\|\|(?P<service_time>[^|]*)\|\|(?P<authentication_time>[^|]*)\|\|(?P<throttling_time>[^|]*)\|\|(?P<request_mediation_time>[^|]*)\|\|(?P<backend_time>[^|]*)\|\|(?P<response_mediation_time>[^|]*)\|\|(?P<other_time>[^|]*)\|\|(?P<response_time>.*)$'
      - labels:
          status_code:
          http_method:
          key_type:
          application_name:
          api_uri:

  # nginx access log (gateway traffic)
  - job_name: apim-nginx-gw
    static_configs:
      - targets: [localhost]
        labels:
          job: apim
          app: apim-gateway
          __path__: /var/log/nginx/apim_access.log
    pipeline_stages:
      - regex:
          expression: '^(?P<remote_addr>\S+) \S+ \S+ \[(?P<timestamp>[^\]]+)\] "(?P<method>\S+) (?P<path>\S+) \S+" (?P<status>\d+) (?P<bytes>\d+) (?P<request_time>\S+) (?P<upstream_time>\S+) "(?P<forwarded_for>[^"]*)" "(?P<request_id>[^"]*)"'
      - labels:
          status:
          method:

  # http_access_*.log (Tomcat/management traffic)
  - job_name: apim-http-access
    static_configs:
      - targets: [localhost]
        labels:
          job: apim
          app: apim-tomcat
          __path__: /opt/stack/runtime/apim/repository/logs/http_access_*.log
    pipeline_stages:
      - regex:
          expression: '^(?P<remote_addr>\S+) \S+ \S+ \[(?P<timestamp>[^\]]+)\] "(?P<method>\S+) (?P<path>\S+) \S+" (?P<status>\d+) (?P<bytes>\d+) (?P<response_time_ms>\d+) "(?P<forwarded_for>[^"]*)" "(?P<request_id>[^"]*)" ".*" ".*"'
      - labels:
          status:
          method:
```

### VI.3 Systemd Service

**File**: `/etc/systemd/system/promtail.service`

```ini
[Unit]
Description=Promtail log shipper for APIM
After=network.target

[Service]
Type=simple
User=apimrun
ExecStart=/usr/local/bin/promtail -config.file=/opt/stack/runtime/apim/promtail-config.yml
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
```

### VI.4 Start and Verify

```bash
systemctl daemon-reload
systemctl enable promtail
systemctl start promtail
journalctl -u promtail -f
```

**Verify**:
```bash
curl -s -o /dev/null -w "%{http_code}" http://localhost:9080/ready
```

**Rollback**:
```bash
systemctl stop promtail
systemctl disable promtail
```

---

## VII. End-to-End Verification

### On APIM Server

```bash
# Promtail is running
journalctl -u promtail --no-pager | tail -10

# Prometheus is receiving JMX metrics
curl -s http://localhost:9090/api/v1/query?query=java_lang_memory_HeapMemoryUsage_used | python3 -m json.tool
curl -s http://localhost:9090/api/v1/query?query=java_lang_os_ProcessCpuLoad | python3 -m json.tool
curl -s http://localhost:9090/api/v1/query?query=rate\(java_lang_gc_G1\ Young\ Generation_CollectionCount\[5m\]\) | python3 -m json.tool
```

### On Analytics Server

```bash
# Loki received labels
curl -s 'http://localhost:3100/loki/api/v1/labels'
curl -s 'http://localhost:3100/loki/api/v1/label/app/values'

# Thanos received metrics (query via Thanos Query)
curl -s 'http://localhost:9090/api/v1/query?query=java_lang_memory_HeapMemoryUsage_used' | python3 -m json.tool

# Query logs by source
curl -s -G 'http://localhost:3100/loki/api/v1/query_range' \
  --data-urlencode 'query={app="apim-gateway"}' --data-urlencode 'limit=5'

curl -s -G 'http://localhost:3100/loki/api/v1/query_range' \
  --data-urlencode 'query={app="apim-access-api"}' --data-urlencode 'limit=5'
```

### Expected Results

| Check | Expected Output |
|---|---|
| `GET /ready` on Promtail | HTTP 200 |
| Loki labels | Includes `api_uri`, `app`, `filename`, `http_method`, `job`, `status_code` |
| Loki app values | `apim-access-api`, `apim-gateway`, `apim-tomcat` |
| Thanos query `java_lang_memory_HeapMemoryUsage_used` | Non-zero numeric value |
| Grafana health | HTTP 200 at http://analytics-server:3000 |

---

## VIII. Grafana Dashboards

### VIII.1 Dashboard: API Operations (Real-Time Ops)

| Panel | Query | Source |
|---|---|---|
| Request Rate (calls/sec) | `sum(rate(count_over_time({app="apim-access-api"}[5m])))` | Loki |
| Top 10 APIs (last 1h) | `topk(10, sum(count_over_time({app="apim-access-api"}[1h]) by (api_uri)))` | Loki |
| Calls by Application | `sum(count_over_time({app="apim-access-api"}[1h]) by (application_name))` | Loki |
| HTTP Status (stacked) | `sum(count_over_time({app="apim-access-api"}[1h]) by (status_code))` | Loki |
| Error Rate (4xx+5xx) | `sum(count_over_time({app="apim-access-api"} \|=~ "4..|5.."[5m])) / sum(count_over_time({app="apim-access-api"}[5m]))` | Loki |
| P95 Latency by API | `quantile_over_time(0.95, {app="apim-access-api"} \| unwrap service_time [5m]) by (api_uri)` | Loki |
| JVM Heap | `java_lang_memory_HeapMemoryUsage_used{service="apim"}` | Thanos |
| JVM CPU | `java_lang_os_ProcessCpuLoad{service="apim"}` | Thanos |
| GC Pause Frequency | `rate(java_lang_gc_G1_Young_Generation_CollectionCount{service="apim"}[5m])` | Thanos |

### VIII.2 Dashboard: Business Analytics

| Panel | Query | Source |
|---|---|---|
| Top APIs by Calls (24h) | `topk(10, sum(count_over_time({app="apim-access-api"}[24h]) by (api_uri)))` | Loki |
| Top APIs by Response Volume | `topk(10, sum(sum_over_time({app="apim-gateway"} \| unwrap bytes[m])) by (path))` | Loki (nginx) |
| Per-Application Traffic | `sum(count_over_time({app="apim-access-api"}[24h]) by (application_name))` | Loki |
| Key Type Distribution | `sum(count_over_time({app="apim-access-api"}[24h]) by (key_type))` | Loki |

### VIII.3 Template Variables

| Variable | Definition | Example |
|---|---|---|
| `$api` | `label_values({app="apim-access-api"}, api_uri)` | `/v1/orders/`, `/v2/users` |
| `$app` | `label_values({app="apim-access-api"}, application_name)` | `mobile-app`, `web-portal` |
| `$status` | `label_values({app="apim-access-api"}, status_code)` | `200`, `404`, `500` |
| `$period` | Grafana time range picker | Last 1h, Last 24h |

### VIII.4 Correlation: API Traffic vs System Resources

To overlay API traffic with JVM metrics on the same dashboard:

```logql
# Top 5 APIs by response size (Loki / nginx log)
topk(5, avg_over_time({app="apim-gateway"} | unwrap bytes [$__interval]) by (path))
```

```promql
# JVM heap (Thanos)
java_lang_memory_HeapMemoryUsage_used{service="apim"}
```

```promql
# CPU usage (Thanos)
rate(java_lang_os_ProcessCpuLoad{service="apim"}[5m])
```

```logql
# API throughput (Loki)
sum(rate(count_over_time({app="apim-access-api"}[5m]))) by (api_uri)
```

### VIII.5 Recommended Grafana Alerts

| Alert Name | Query | Threshold | Severity |
|---|---|---|---|
| Heap Near Capacity | `java_lang_memory_HeapMemoryUsage_used{service="apim"} / java_lang_memory_HeapMemoryUsage_max{service="apim"} > 0.85` | > 85% | Warning |
| High Error Rate | `sum(rate({app="apim-access-api"} \|=~ "5.."[5m])) / sum(rate({app="apim-access-api"}[5m])) > 0.05` | > 5% | Critical |
| GC Pressure | `rate(java_lang_gc_G1_Young_Generation_CollectionTime{service="apim"}[5m]) > 1.0` | > 1s/sec | Warning |
| High Latency | `quantile_over_time(0.95, {app="apim-access-api"} \| unwrap service_time [5m]) > 5000` | P95 > 5s | Warning |

---

## IX. Troubleshooting

### APIM Fails to Start — Root-Owned Files

**Symptom**: `systemctl start apim` shows `active (exited)` but no Java process. Error: `Permission denied` on `wso2carbon.log`.

**Fix**:
```bash
sudo chown apimrun:apimrun /opt/stack/runtime/apim/repository/logs/wso2carbon.log
sudo chown -R apimrun:apimrun /opt/stack/runtime/apim/repository/components/default/configuration/org.eclipse.osgi
systemctl start apim
```

### Log File Shows wso2carbon.log Instead of ssq-system.log

**Cause**: Running `wso2server.sh` directly as root skips the `${instance.log}` variable.

**Fix**: Always start/stop through `systemctl` or `apim.sh` wrapper.

### Loki Container: Permission Denied

```bash
sudo chown -R 10001:10001 /opt/analytics/data/loki
```

### Grafana Container: Permission Denied

```bash
sudo chown -R 472:472 /opt/analytics/data/grafana
```

### Thanos Receiver Fails

**Permission denied**:
```bash
sudo chown -R 1001:1001 /opt/analytics/data/thanos-receive
```

**"no external labels configured"**:
Ensure `--label=receive_replica="analytics-eanuat"` is in the thanos-receiver command.

### APIM Systemd Shows "active (exited)"

This is normal for `Type=oneshot` services. Check actual Java process:
```bash
ps aux | grep carbon | grep -v grep
ss -tlnp | grep -E "9443|9763|8280|8243"
```

### ES Fails After Manual Index Deletion

**Symptom**: `failed to find metadata for existing index`

**Fix**: Clear stale state:
```bash
rm -rf /opt/stack/elk/data/es_data/nodes/0/_state/*
docker restart <es-container>
```

---

## X. Deployment Guide

### X.1 Backup Configuration Storage

Before making any changes, backup the original configs to the following locations:

**APIM configs** → `backup_apim_conf/`

| File in backup_apim_conf/ | Original Path | Description |
|---|---|---|
| `access-log.properties` | `/opt/stack/runtime/apim/repository/conf/access-log.properties` | Original access log config (before http_gw*.log was disabled) |
| `api-manager.xml.beforeNewAna` | `/opt/stack/runtime/apim/repository/conf/api-manager.xml` | Original API manager config (before analytics disable) |
| `mc04_log4j.properties` | `/opt/stack/runtime/apim/repository/conf/log4j.properties` | Original log4j config |

**Nginx configs** → `backup_nginx_conf/`

| File in backup_nginx_conf/ | Original Path | Description |
|---|---|---|
| `nginx.wildfly.conf` | `/opt/stack/nginx/conf/nginx.wildfly.conf` | Main nginx config |
| `template/nginx.wildfly.conf` | `/opt/stack/nginx/conf/template/nginx.wildfly.conf` | loadlicense template |
| `http.conf.enable` | `/opt/iConsole/conf/nginx/http.conf.enable` | HTTP site enable |
| `https.conf.enable` | `/opt/iConsole/conf/nginx/https.conf.enable` | HTTPS site enable |
| `http.conf.disable` | /opt/iConsole/conf/nginx/http.conf.disable | HTTP site disable |
| `https.conf.disable` | /opt/iConsole/conf/nginx/https.conf.disable | HTTPS site disable |
| `http.conf` | /opt/iConsole/conf/nginx/http.conf | HTTP config |
| `https.conf` | /opt/iConsole/conf/nginx/https.conf | HTTPS config |

**ELK stack** → `/root/_cleanAnalytic/elk-backup/`

| File | Description |
|---|---|
| `apim_analytic-mapping.json` | ES mapping for analytics index |
| `apim_usage-mapping.json` | ES mapping for usage index |
| `apim_fault-mapping.json` | ES mapping for fault index |
| `apim_throttle-mapping.json` | ES mapping for throttle index |
| `apim_alert-mapping.json` | ES mapping for alert index |
| `kibana-dashboards-20260715.ndjson` | Kibana saved objects export |

### X.2 Full Rollback Procedure

To completely revert to the original ELK-based stack:

**Step 1: Restore APIM configs**
```bash
cp backup_apim_conf/api-manager.xml.beforeNewAna /opt/stack/runtime/apim/repository/conf/api-manager.xml
cp backup_apim_conf/access-log.properties /opt/stack/runtime/apim/repository/conf/access-log.properties
cp backup_apim_conf/mc04_log4j.properties /opt/stack/runtime/apim/repository/conf/log4j.properties
```

**Step 2: Restore nginx configs**
```bash
cp backup_nginx_conf/nginx.wildfly.conf /opt/stack/nginx/conf/
cp backup_nginx_conf/template/nginx.wildfly.conf /opt/stack/nginx/conf/template/
cp backup_nginx_conf/http.conf.enable /opt/iConsole/conf/nginx/
cp backup_nginx_conf/https.conf.enable /opt/iConsole/conf/nginx/
```

**Step 3: Revert wso2server.sh** (remove JMX Exporter, restore original JVM flags)

**Step 4: Stop new services**
```bash
systemctl stop prometheus
systemctl stop promtail
cd /opt/analytics && docker-compose down
```

**Step 5: Restore ES indices** (see `elk-backup-restore.md`)

**Step 6: Restart APIM and nginx**
```bash
systemctl restart apim
sudo /opt/stack/nginx/sbin/nginx -s reload -c /opt/stack/nginx/conf/nginx.wildfly.conf
```

**Step 7: Restart old ELK stack**
```bash
cd /opt/stack/elk && docker-compose up -d
```

### X.3 Deploy to Another Server

**Create deployment archive**:
```bash
cd ~/_newAnalytic
zip -r ~/apim-migration-v1.zip opt/ \
    --exclude "opt/prometheus/prometheus-*" \
    --exclude "opt/promtail/promtail-*"
```

**Deploy to target**:
```bash
scp ~/apim-migration-v1.zip ubuntu@<target-server>:~/
sudo mkdir -p /opt/backup/apim-migration-$(date +%Y%m%d)
cd /
sudo unzip -o ~/apim-migration-v1.zip
sudo cp /opt/iConsole/conf/nginx/http.conf.enable /opt/stack/nginx/conf/all-site/http.conf
sudo cp /opt/iConsole/conf/nginx/https.conf.enable /opt/stack/nginx/conf/all-site/https.conf
sudo /opt/stack/nginx/sbin/nginx -t -c /opt/stack/nginx/conf/nginx.wildfly.conf
sudo /opt/stack/nginx/sbin/nginx -s reload -c /opt/stack/nginx/conf/nginx.wildfly.conf
```

---

## Appendices

### Appendix A: RelayUtils.buildMessage() Bytecode Analysis

**What is the problem?** The WSO2 Passthrough transport uses streaming — it forwards request/response data in chunks without buffering the full payload in memory. `RelayUtils.buildMessage()` forces the entire message into memory as an AXIOM DOM tree, defeating streaming. On large payloads (>10MB), this can cause high heap pressure, frequent GC pauses, and potential OOM.

**Three code paths calling `RelayUtils.buildMessage()`**:

**Path 1: APIMgtResponseHandler (standard WSO2, per-API outSequence)**
```
APIMgtResponseHandler.mediate()
  → APIMgtCommonExecutionPublisher.initializeDataPublisher()
    → APIUtil.isAnalyticsEnabled()  → reads <Analytics><Enabled> flag
    → sets this.enabled
  → if (!this.enabled) return true;  ← CONTROLLED by <Enabled> flag!
  → ...
  → APIManagerAnalyticsConfiguration.isBuildMsg()  → reads <PublishResponseMessageSize> flag
  → if (!isBuildMsg) skip
  → if (Content-Length header present) use it
  → else RelayUtils.buildMessage()
```

**Path 2: SESynapseLogHandler.getContentLength() (custom handler)**
```
SESynapseLogHandler.handleResponseOutFlow()
  → SELogTrackUtil.getContentLength(messageContext, analyticsConfig)
    → if (!analyticsConfig.isBuildMsg()) return 0  ← CONTROLLED by <PublishResponseMessageSize>
    → if (Content-Length header present) return its value
    → else RelayUtils.buildMessage()
```

**Path 3: Direct getHTTPBody() call** — Not triggered by the logging path. Only reached if code explicitly calls `getHTTPBody()`.

**The two control knobs**:

| Config | Controls | Effect |
|---|---|---|
| `<Enabled>false</Enabled>` | `APIUtil.isAnalyticsEnabled()` | Stops APIMgtResponseHandler entirely. Eliminates Path 1. |
| `<PublishResponseMessageSize>false</PublishResponseMessageSize>` | `APIManagerAnalyticsConfiguration.isBuildMsg()` | Skips buildMessage() in both Path 1 and Path 2. Response size in logs shows 0. |

### Appendix B: ES Index Schemas (Reference)

These are the 5 APIM indices with their complete mappings. These schemas were reverse-engineered from the bytecode of `techberry-api-logHandler-1.1.7.0.jar`.

**apim_analytic** (from SESynapseLogHandler → SELogTrackUtil.postElastic()):
```json
{
  "settings": { "number_of_shards": 1, "number_of_replicas": 0 },
  "mappings": {
    "dynamic": true,
    "properties": {
      "serviceTime":     { "type": "long" },
      "backendTime":     { "type": "long" },
      "authenticationTime": { "type": "long" },
      "throttlingTime":  { "type": "long" },
      "requestMediationTime": { "type": "long" },
      "responseMediationTime": { "type": "long" },
      "otherTime":       { "type": "long" },
      "responseTime":    { "type": "long" },
      "responseSize":    { "type": "long" },
      "statusCode":      { "type": "integer" },
      "errorCode":       { "type": "long" },
      "date":            { "type": "date", "format": "yyyy-MM-dd" },
      "trackingId":      { "type": "keyword" },
      "apiUri":          { "type": "keyword" },
      "httpMethod":      { "type": "keyword" },
      "applicationName": { "type": "keyword" },
      "keyType":         { "type": "keyword" },
      "username":        { "type": "keyword" },
      "sourceAddress":   { "type": "ip" },
      "hostName":        { "type": "keyword" },
      "userAgent":       { "type": "text" },
      "errorMessage":    { "type": "text" },
      "targetEndpoint":  { "type": "keyword" },
      "contextPath":     { "type": "keyword" },
      "protocol":        { "type": "keyword" },
      "resourceUri":     { "type": "keyword" },
      "consumerKey":     { "type": "keyword" },
      "applicationId":   { "type": "keyword" },
      "applicationOwner": { "type": "keyword" },
      "tier":            { "type": "keyword" }
    }
  }
}
```

**apim_usage**, **apim_fault**, **apim_throttle**, **apim_alert** — see the backup mapping files in `backup_apim_conf/` or the ES backup directory for complete schemas.

---

## Files Changed Summary

### APIM Server — Configuration

| File | Change Type | Change Description | Rollback Method |
|---|---|---|---|
| `conf/elastic.json` | Modify | Set `"enable": false` | Set back to `true` |
| `conf/api-manager.xml` | Modify | Set `<Enabled>false</Enabled>`, `<PublishResponseMessageSize>false</PublishResponseMessageSize>` | Restore from `backup_apim_conf/` |
| `conf/access-log.properties` | Modify | Comment `access_log_prefix` to disable `http_gw*.log` | Restore from `backup_apim_conf/` |
| `conf/tomcat/catalina-server.xml` | Modify | Add `%D`, proxy headers to pattern | Revert to original `combined` |
| `bin/wso2server.sh` | Modify | Fix G1GC flags, add JMX Exporter | Manual revert |

### APIM Server — Nginx

| File | Change Type | Change Description | Rollback Method |
|---|---|---|---|
| `nginx.wildfly.conf` | Modify | Add log_format, trace ID map, single-tier | Restore from `backup_nginx_conf/` |
| `template/nginx.wildfly.conf` | Modify | Same as above | Restore from `backup_nginx_conf/` |
| `http.conf.enable`, `https.conf.enable` | Modify | Single-tier, trace ID headers | Restore from `backup_nginx_conf/` |

### APIM Server — New Infrastructure

| File | Change Type | Rollback Method |
|---|---|---|
| `promtail-config.yml` | New | `systemctl stop promtail` |
| `/etc/systemd/system/promtail.service` | New | `systemctl disable promtail` |
| `conf/jmx-exporter-config.yml` | New | Remove `-javaagent` from wso2server.sh |
| `/opt/prometheus/prometheus.yml` | New | `systemctl stop prometheus` |
| `/etc/systemd/system/prometheus.service` | New | `systemctl disable prometheus` |

### Analytics Server — Docker

| File | Change Type | Rollback Method |
|---|---|---|
| `/opt/analytics/docker-compose.yml` | New | `docker-compose down` |
| `/opt/analytics/loki-config.yml` | New | Delete file |
| `/opt/analytics/grafana-datasource.yml` | New | Delete file |
