# ELK Backup & Restore Guide

Backup location (eanuat host): `/root/_cleanAnalytic/elk-backup/`

```
/root/_cleanAnalytic/elk-backup/
├── apim_alert-mapping.json        (621 bytes)
├── apim_analytic-mapping.json     (11.8 KB)
├── apim_fault-mapping.json        (6.0 KB)
├── apim_throttle-mapping.json     (5.4 KB)
├── apim_usage-mapping.json        (4.4 KB)
└── kibana-dashboards-20260715.ndjson  (358 KB)
```

---

## Backup Contents

### Index Mappings (5 APIM indices)

| Index | Purpose | Fields |
|---|---|---|
| `apim_analytic` | Main API request/response analytics | serviceTime, backendTime, statusCode, responseSize, apiName, consumerKey, etc. |
| `apim_usage` | API usage statistics | appName, apiName, requestCount, etc. |
| `apim_fault` | API fault/error records | errorCode, errorMessage, apiName, faultType, etc. |
| `apim_throttle` | Throttled requests | throttleAction, apiName, appName, timestamp, etc. |
| `apim_alert` | Alert events | alertType, severity, message, timestamp, etc. |

### Kibana Dashboards

All saved objects (dashboards, visualizations, searches, index-patterns) exported as NDJSON.

---

## How to Restore

### Prerequisites

- Elasticsearch 7.4.2 running and accessible
- Kibana 7.4.2 running and accessible
- Host IP: `192.168.12.15`, ES port: `9200`, Kibana port: `5601`

### 1. Restore Index Mappings

Create each index with its original mapping:

```bash
ES_HOST="http://192.168.12.15:9200"
BACKUP="/root/_cleanAnalytic/elk-backup"

for idx in apim_analytic apim_usage apim_fault apim_throttle apim_alert; do
  mapping=$(cat "$BACKUP/$idx-mapping.json" | python3 -c "
import json,sys
data = json.load(sys.stdin)
print(json.dumps(data.get('$idx', data)))
")
  echo "$mapping" | curl -s -X PUT "$ES_HOST/$idx" \
    -H "Content-Type: application/json" -d @-
done
```

### 2. Verify Indices Created

```bash
curl -s "$ES_HOST/_cat/indices?v"
```

Expected output showing all 5 indices with `status: open`, `health: yellow/green`.

### 3. Restore Kibana Dashboards

```bash
curl -s -X POST "http://localhost:5601/api/saved_objects/_import" \
  -H "kbn-xsrf: true" \
  --form file=@/root/_cleanAnalytic/elk-backup/kibana-dashboards-20260715.ndjson
```

### 4. Verify Kibana Restore

```bash
# List all saved objects
curl -s "http://localhost:5601/api/saved_objects/_find?type=dashboard&per_page=50" \
  -H "kbn-xsrf: true" | python3 -m json.tool
```

---

## How to Re-Backup (if needed)

### Index Mappings

```bash
BACKUP="/root/_cleanAnalytic/elk-backup"
ES_HOST="http://192.168.12.15:9200"

for idx in apim_analytic apim_usage apim_fault apim_throttle apim_alert; do
  curl -s "$ES_HOST/$idx" | python3 -m json.tool > "$BACKUP/$idx-mapping.json"
done
```

### Kibana Dashboards

```bash
curl -s -X POST "http://localhost:5601/api/saved_objects/_export" \
  -H "kbn-xsrf: true" \
  -H "Content-Type: application/json" \
  -d '{"type": ["dashboard","visualization","search","index-pattern"]}' \
  -o /root/_cleanAnalytic/elk-backup/kibana-dashboards-$(date +%Y%m%d).ndjson
```

**Note**: Kibana on this server is bound to `127.0.0.1:5601` — use `localhost` not the external IP.

---

## How to Shut Down ELK (if migrating away)

```bash
cd /opt/stack/elk && docker-compose down
```

To restart if needed later:

```bash
cd /opt/stack/elk && docker-compose up -d
```

---

## Backup Configuration Storage

In addition to the ELK-specific backups above, the project also maintains backups of the APIM and nginx configuration files that were modified during migration. These are stored in the `~/_newAnalytic/` project directory:

### APIM Config Backups (`backup_apim_conf/`)

| File | Original Path | Size | Description |
|---|---|---|---|
| `access-log.properties` | `/opt/stack/runtime/apim/repository/conf/access-log.properties` | 661 B | Original access log config before http_gw*.log was disabled |
| `api-manager.xml.beforeNewAna` | `/opt/stack/runtime/apim/repository/conf/api-manager.xml` | 35.6 KB | Original API manager config before analytics was disabled |
| `mc04_log4j.properties` | `/opt/stack/runtime/apim/repository/conf/log4j.properties` | 13.5 KB | Original log4j config |

### Nginx Config Backups (`backup_nginx_conf/`)

| File | Original Path | Size | Description |
|---|---|---|---|
| `nginx.wildfly.conf` | `/opt/stack/nginx/conf/nginx.wildfly.conf` | 1.9 KB | Main nginx config (before log_format + trace ID changes) |
| `template/nginx.wildfly.conf` | `/opt/stack/nginx/conf/template/nginx.wildfly.conf` | 2.6 KB | loadlicense template |
| `http.conf.enable` | `/opt/iConsole/conf/nginx/http.conf.enable` | 2.6 KB | HTTP site enable config |
| `https.conf.enable` | `/opt/iConsole/conf/nginx/https.conf.enable` | 3.7 KB | HTTPS site enable config |
| `http.conf.disable` | `/opt/iConsole/conf/nginx/http.conf.disable` | 2.6 KB | HTTP site disable config |
| `https.conf.disable` | `/opt/iConsole/conf/nginx/https.conf.disable` | 3.7 KB | HTTPS site disable config |
| `http.conf` | `/opt/iConsole/conf/nginx/http.conf` | 2.5 KB | HTTP config |
| `https.conf` | `/opt/iConsole/conf/nginx/https.conf` | 3.3 KB | HTTPS config |

### Promtail Config (`backup_nginx_conf/promtail-config.yml`)

The original Promtail config (version that was active before any migration-related changes) is also preserved in the nginx backup directory.

---

## Full Rollback Procedure

To completely revert the migration and restore the original ELK-based stack, follow these steps in order:

### Phase 1: Restore APIM Server Configs

```bash
# Restore API manager config
cp ~/_newAnalytic/backup_apim_conf/api-manager.xml.beforeNewAna \
  /opt/stack/runtime/apim/repository/conf/api-manager.xml

# Restore access-log.properties (re-enables http_gw*.log)
cp ~/_newAnalytic/backup_apim_conf/access-log.properties \
  /opt/stack/runtime/apim/repository/conf/access-log.properties

# Restore log4j
cp ~/_newAnalytic/backup_apim_conf/mc04_log4j.properties \
  /opt/stack/runtime/apim/repository/conf/log4j.properties
```

### Phase 2: Restore Nginx Configs

```bash
# Main config + template
sudo cp ~/_newAnalytic/backup_nginx_conf/nginx.wildfly.conf \
  /opt/stack/nginx/conf/
sudo cp ~/_newAnalytic/backup_nginx_conf/template/nginx.wildfly.conf \
  /opt/stack/nginx/conf/template/

# iConsole source templates
sudo cp ~/_newAnalytic/backup_nginx_conf/http.conf.enable \
  /opt/iConsole/conf/nginx/
sudo cp ~/_newAnalytic/backup_nginx_conf/https.conf.enable \
  /opt/iConsole/conf/nginx/

# Reload nginx
sudo /opt/stack/nginx/sbin/nginx -t -c /opt/stack/nginx/conf/nginx.wildfly.conf
sudo /opt/stack/nginx/sbin/nginx -s reload -c /opt/stack/nginx/conf/nginx.wildfly.conf
```

### Phase 3: Remove New Infrastructure

```bash
# Stop and disable Promtail
systemctl stop promtail
systemctl disable promtail

# Stop and disable Prometheus
systemctl stop prometheus
systemctl disable prometheus

# Shut down new Docker stack (Loki+Grafana+Thanos)
cd /opt/analytics && docker-compose down
```

### Phase 4: Revert wso2server.sh (JVM changes)

Edit `/opt/stack/runtime/apim/bin/wso2server.sh`:
- Remove the `JMX_EXPORTER` line
- Remove `-javaagent` argument from `$JAVACMD` line
- Restore original `JVM_MEM_OPTS` if changed

### Phase 5: Restart APIM

```bash
systemctl restart apim
sleep 20
ps aux | grep carbon | grep -v grep
ss -tlnp | grep -E "9443|9763|8280|8243"
```

### Phase 6: Restore ELK Stack

Follow the ELK restore procedures in this document (see "How to Restore" section above) to:
1. Restart the old ELK Docker stack: `cd /opt/stack/elk && docker-compose up -d`
2. Restore ES index mappings from the backup files in `/root/_cleanAnalytic/elk-backup/`
3. Restore Kibana dashboards from the NDJSON export

---

## Recovery Notes

- **Disk corruption**: If ES fails to start with `failed to find metadata for existing index`, clear stale state:
  ```bash
  rm -rf /opt/stack/elk/data/es_data/nodes/0/_state/*
  docker restart elasticsearch
  ```
- **Read-only filesystem**: See `ELK-disk-recovery.md` for fsck procedures.
- **ES API unreachable**: ES is bound to `0.0.0.0:9200` (external access). Kibana is `127.0.0.1:5601` only.
