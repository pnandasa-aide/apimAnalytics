# APIM Logging Migration Plan: ELK to Loki/Grafana/Thanos

## 1. Migration Objectives

- **Replace** Elasticsearch with **Loki** for log storage (reduced disk footprint, no schema management)
- **Replace** Kibana with **Grafana** for visualization (unified log + metrics dashboards)
- **Add** **Thanos** for long-term Prometheus metrics storage (retain JVM/CPU/GC data beyond Prometheus local retention)
- **Add** **JMX Exporter + Prometheus** on the APIM server for JVM heap, CPU, and GC monitoring
- **Eliminate** `RelayUtils.buildMessage()` memory overhead by disabling unused analytics infrastructure
- **Eliminate** `http_gw*.log` (replaced by richer nginx access log)
- **Free** disk space by cleaning up stale Elasticsearch indices

## 2. Architecture Overview

### Current (ELK)
```
APIM Server                          Analytics Server
┌──────────────────────┐              ┌──────────────────────┐
│  Java Process         │── ES HTTP──▶│  Elasticsearch:9200  │
│  ├─ SESynapseLogHandler│   POST     │  Kibana:5601          │
│  ├─ http_gw*.log      │              └──────────────────────┘
│  └─ Tomcat access log │
└──────────────────────┘
```

### Target (Loki + Grafana + Thanos)
```
APIM Server                           Analytics Server
┌─────────────────────────┐           ┌──────────────────────────────────┐
│  Java Process            │           │  Loki:3100 (logs)               │
│  ├─ JMX Exporter:9100   │──JMX─────▶│  Thanos Receiver:19291 (metrics)│
│  ├─ SESynapseLogHandler │           │  Thanos Query:9090              │
│  └─ access_api.log      │           │  Grafana:3000                   │
│                          │           │  ├─ datasource: Loki            │
│  Prometheus:9090         │──remote──▶│  └─ datasource: Thanos          │
│  └─ scrapes local:9100  │  write    └──────────────────────────────────┘
│                          │
│  Promtail:9080           │──logs────▶
│  ├─ access_api.log       │  HTTP
│  ├─ apim_access.log(nginx)│
│  └─ http_access_*.log    │
└─────────────────────────┘
```

### Component Roles

| Component | Role | Placement |
|---|---|---|
| **SESynapseLogHandler** | Custom WSO2 handler writing `access_api.log` with APIM-specific fields (API name, subscriber, key type, etc.) | APIM server (kept as-is) |
| **Nginx** | Reverse proxy in front of APIM; writes structured `apim_access.log` with `$body_bytes_sent`, `$upstream_response_time`, `$request_time` | APIM server |
| **Promtail** | Log shipper; tails 3 log files, parses with regex, pushes to Loki | APIM server |
| **Prometheus** | Scrapes JMX Exporter every 15s; forwards metrics via remote write to Thanos | APIM server |
| **JMX Exporter** | Java agent exposing JVM MBeans (heap, GC, CPU, threads) as Prometheus metrics on port 9100 | APIM server (attached to APIM Java process) |
| **Loki** | Log storage (no indexing, just metadata labels) | Analytics server (Docker) |
| **Thanos** | Long-term metrics storage (Receiver + Query) | Analytics server (Docker) |
| **Grafana** | Unified dashboards for logs (Loki) and metrics (Thanos) | Analytics server (Docker) |

### What Stays, What Goes, What Is New

| Component | Status | Reason |
|---|---|---|
| Elasticsearch | **Removed** | Replaced by Loki |
| Kibana | **Removed** | Replaced by Grafana |
| `http_gw*.log` | **Disabled** | Replaced by nginx access log (richer fields) |
| `access_api.log` | **Kept** | Only source of APIM-specific fields (API name, subscriber, etc.) |
| `http_access_*.log` | **Kept** | Tomcat management-plane logging |
| Nginx | **Modified** | New log format, trace ID mapping, single-tier consolidation |
| APIM configs | **Modified** | Disable ES posting, disable analytics, fix JVM GC flags |
| Prometheus + JMX Exporter | **New** | JVM metrics collection |
| Promtail | **New** | Ship logs to Loki |
| Loki + Grafana + Thanos | **New** | Docker stack on analytics server |

## 3. Migration Phases

### Phase 0: Backup (COMPLETED)
- [x] Backup APIM config files to `backup_apim_conf/`
- [x] Backup nginx config files to `backup_nginx_conf/`
- [x] Backup ES index mappings (5 indices) to `/root/_cleanAnalytic/elk-backup/`
- [x] Backup Kibana dashboards (NDJSON export)
- [x] Assess ES disk usage and clear stale indices to free space

### Phase 1: APIM & Nginx Configuration Changes (PENDING DEPLOYMENT)
- [ ] Disable ES posting in handler (`elastic.json` enable=false)
- [ ] Disable analytics infrastructure (`api-manager.xml` Analytics.Enabled=false)
- [ ] Disable response size calculation to prevent `RelayUtils.buildMessage()` calls
- [ ] Disable `http_gw*.log` (comment out `access_log_prefix` in `access-log.properties`)
- [ ] Enhance Tomcat access log with `%D` response time and proxy headers (`catalina-server.xml`)
- [ ] Fix JVM G1GC parameter name (`G1RegionSize` to `G1HeapRegionSize`) and tune heap (5G to 4G) (`wso2server.sh`)
- [ ] Configure nginx log format (`apim_extended`) and trace ID mapping
- [ ] Consolidate nginx config to single-tier (http + https with unified backend)
- [ ] Update nginx template files (for `loadlicense` script compatibility)

### Phase 2: Deploy New Observability Stack (PENDING)
- [ ] Deploy Loki + Grafana + Thanos Docker stack on analytics server (`/opt/analytics/`)
- [ ] Install Promtail on APIM server (3 scrape jobs)
- [ ] Install JMX Exporter Java agent on APIM Java process
- [ ] Install and configure Prometheus on APIM server (scrape + remote write)
- [ ] Restart APIM (apply JVM changes)
- [ ] Reload nginx (apply log format changes)

### Phase 3: Verification & Dashboards
- [ ] Verify logs flowing to Loki (3 label groups: apim-access-api, apim-gateway, apim-tomcat)
- [ ] Verify metrics flowing to Thanos (heap, CPU, GC metrics available)
- [ ] Build Grafana dashboards (API Operations + Business Analytics)
- [ ] Configure Grafana alerts (heap usage, error rate, GC pressure, latency)
- [ ] Set up Loki retention policy (30 days)

## 4. Risk Register & Rollback Plan

| Risk | Impact | Mitigation | Rollback Trigger | Rollback Action |
|---|---|---|---|---|
| APIM fails to start after config changes | Service outage | Configs backed up in `backup_apim_conf/`; changes are reversible | APIM process exits or fails health check | Restore configs from `backup_apim_conf/`, revert wso2server.sh, restart APIM |
| Nginx config error | API gateway down | `nginx -t` tests config before reload; backup configs in `backup_nginx_conf/` | `nginx -t` fails or reload fails | Restore configs from `backup_nginx_conf/`, reload nginx |
| JMX Exporter causes JVM instability | APIM performance degradation | Tested overhead is negligible; can remove javaagent line | Elevated CPU/GC metrics after deployment | Remove `-javaagent` line from wso2server.sh, restart APIM |
| Log data gap during cutover | Lost request data | `access_api.log` persists on disk; no data loss, only delayed shipping | Promtail cannot connect to Loki | Logs remain in files on disk; can be replayed with `curl` to Loki |
| Docker stack failure on analytics server | No log/metrics visibility | Old ELK docker-compose.yml preserved; can restart | Loki/Grafana/Thanos containers unhealthy | `docker-compose down` the new stack, restart old ELK stack |
| Full rollback required | Complete reversion | All original configs backed up; ES can be recreated from mapping backups | Multiple critical failures | See `elk-backup-restore.md` + section 10 of `IMPLEMENTATION.md` |

## 5. Migration Checklist

### Completed
- [x] `elastic.json` set `"enable": false`
- [x] `api-manager.xml` set `<Enabled>false</Enabled>`
- [x] `api-manager.xml` set `<PublishResponseMessageSize>false</PublishResponseMessageSize>`
- [x] `http_gw*.log` disabled (access_log_prefix commented out)
- [x] Nginx config consolidated to single-tier (http + https)
- [x] Nginx `map $http_x_tb_traceid $final_trace_id` + `log_format apim_extended` added
- [x] Nginx `proxy_set_header X-TB-TraceId $final_trace_id` added
- [x] Nginx template files updated (loadlicense-proof)
- [x] iConsole source templates (http.conf.enable, https.conf.enable) updated
- [x] ES disk assessed, stale indices deleted, space freed
- [x] ES index mappings backed up (5 JSON files)
- [x] Kibana dashboards exported (NDJSON)
- [x] Loki + Grafana + Thanos Docker stack deployed and running on eanuat
- [x] Promtail installed, configured with 3 scrape jobs, systemd service active

### Pending on APIM Server
- [ ] Enhance Tomcat `catalina-server.xml` pattern (add `%D`, proxy headers)
- [ ] Fix JVM G1GC options / heap tuning in `wso2server.sh`
- [ ] Add JMX Exporter javaagent to wso2server.sh
- [ ] Install Prometheus + configure remote write
- [ ] APIM restart to apply all changes
- [ ] Nginx reload to apply log format changes

### Pending on Analytics Server
- [ ] Build Grafana dashboards (API Operations + Business Analytics)
- [ ] Configure Loki retention / disk management
- [ ] Configure Grafana alerts

### Pending Verification
- [ ] Verify Prometheus metrics in Thanos
- [ ] Verify Logs in Loki from all 3 sources
- [ ] Verify correlation between logs and metrics in Grafana

## 6. Assumptions

1. The analytics server has Docker and docker-compose installed (Ubuntu 18.04 x86_64).
2. The analytics server is reachable from the APIM server on port 3100 (Loki) and port 19291 (Thanos remote write).
3. The APIM server has outbound internet access to download Promtail, JMX Exporter, and Prometheus binaries.
4. Nginx is configured with the `apim_extended` log format and sends `X-Request-Id` and `X-Forwarded-For` headers to the APIM backend.
5. The `elastic.json` `"enable": false` flag is respected by both handler and publisher via `SELogTrackUtil.isElasticEnable()`.
6. All gateway traffic passes through nginx (no direct access to Passthrough port 8280).
7. Custom utility classes (`_check_mount`, `_syncAPI`, etc.) are unaffected by these configuration changes.
