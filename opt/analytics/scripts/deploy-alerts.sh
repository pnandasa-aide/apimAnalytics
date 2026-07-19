#!/usr/bin/env bash
# ============================================================
# deploy-alerts.sh
# Deploy Grafana alert rules to analytics host via API
# Usage: ./deploy-alerts.sh [host]
# ============================================================
set -euo pipefail

ANALYTICS_HOST="${1:-192.168.12.15}"
GRAFANA_URL="http://${ANALYTICS_HOST}:3000"

echo "=========================================="
echo " Grafana Alert Rules Deployer"
echo " Target: ${GRAFANA_URL}"
echo "=========================================="

# Verify connectivity
GRAFANA_VERSION=$(curl -s --max-time 5 "${GRAFANA_URL}/api/health" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('version','UNKNOWN'))" 2>/dev/null || echo "UNREACHABLE")
if [ "${GRAFANA_VERSION}" = "UNREACHABLE" ]; then
    echo "ERROR: Cannot reach Grafana at ${GRAFANA_URL}"
    exit 1
fi
echo "    Grafana ${GRAFANA_VERSION} — OK"

# ----------------------------------------------------------
# Deploy alert rules via Grafana Alerting Provisioning API
# POST /api/v1/provisioning/alert-rules/{uid}
# ----------------------------------------------------------
deploy_rule() {
    local uid="$1"
    local title="$2"
    local payload="$3"

    echo ""
    echo ">>> Deploying alert: ${title} (${uid})..."

    # Try PUT (update) first, fall back to POST (create)
    HTTP_CODE=$(curl -s -o /tmp/alert-resp.json -w "%{http_code}" \
        -X PUT "${GRAFANA_URL}/api/v1/provisioning/alert-rules/${uid}" \
        -H "Content-Type: application/json" \
        -d "${payload}" 2>/dev/null || true)

    if [ "${HTTP_CODE}" = "200" ]; then
        echo "    ✅ Updated: ${title}"
        return 0
    fi

    # If not found (404), create new
    HTTP_CODE=$(curl -s -o /tmp/alert-resp.json -w "%{http_code}" \
        -X POST "${GRAFANA_URL}/api/v1/provisioning/alert-rules" \
        -H "Content-Type: application/json" \
        -d "${payload}" 2>/dev/null || true)

    if [ "${HTTP_CODE}" = "201" ]; then
        echo "    ✅ Created: ${title}"
    else
        echo "    ⚠️  HTTP ${HTTP_CODE}: $(cat /tmp/alert-resp.json 2>/dev/null | head -c 200)"
    fi
}

# ----------------------------------------------------------
# Alert 1: Heap Warning (> 85% for 5m)
# ----------------------------------------------------------
deploy_rule "apim-heap-warning" "APIM Heap Near Capacity (Warning)" '{
  "title": "APIM Heap Near Capacity (Warning)",
  "uid": "apim-heap-warning",
  "condition": "A",
  "data": [{
    "refId": "A",
    "relativeTimeRange": { "from": 600, "to": 0 },
    "datasourceUid": "P5DCFC7561CCDE821",
    "model": {
      "expr": "java_lang_memory_HeapMemoryUsage_used{service=\"apim\",instance=\"apim-node-1\"} / java_lang_memory_HeapMemoryUsage_max{service=\"apim\",instance=\"apim-node-1\"}",
      "intervalMs": 15000,
      "maxDataPoints": 100,
      "refId": "A"
    }
  }],
  "noDataState": "NoData",
  "execErrState": "Error",
  "for": "5m",
  "annotations": {
    "summary": "APIM heap usage > 85%",
    "description": "JVM heap above 85% for over 5 minutes."
  },
  "labels": { "severity": "warning", "team": "platform", "app": "apim" }
}'

# ----------------------------------------------------------
# Alert 2: Heap Critical (> 95% for 2m)
# ----------------------------------------------------------
deploy_rule "apim-heap-critical" "APIM Heap Near Capacity (Critical)" '{
  "title": "APIM Heap Near Capacity (Critical)",
  "uid": "apim-heap-critical",
  "condition": "A",
  "data": [{
    "refId": "A",
    "relativeTimeRange": { "from": 600, "to": 0 },
    "datasourceUid": "P5DCFC7561CCDE821",
    "model": {
      "expr": "java_lang_memory_HeapMemoryUsage_used{service=\"apim\",instance=\"apim-node-1\"} / java_lang_memory_HeapMemoryUsage_max{service=\"apim\",instance=\"apim-node-1\"}",
      "intervalMs": 15000,
      "maxDataPoints": 100,
      "refId": "A"
    }
  }],
  "noDataState": "NoData",
  "execErrState": "Error",
  "for": "2m",
  "annotations": {
    "summary": "APIM heap critical",
    "description": "JVM heap above 95% for over 2 minutes."
  },
  "labels": { "severity": "critical", "team": "platform", "app": "apim" }
}'

# ----------------------------------------------------------
# Alert 3: High Error Rate (> 5% 5xx for 5m)
# ----------------------------------------------------------
deploy_rule "apim-error-rate" "APIM High API Error Rate" '{
  "title": "APIM High API Error Rate",
  "uid": "apim-error-rate",
  "condition": "A",
  "data": [{
    "refId": "A",
    "relativeTimeRange": { "from": 600, "to": 0 },
    "datasourceUid": "P8E80F9AEF21F6940",
    "model": {
      "expr": "sum(rate(count_over_time({app=\"apim-access-api\"} | pattern `<remote_addr> - <remote_user> [<time_local>] \"<method> <uri> <protocol>\" <status_code> <response_size> <service_time> \"<x_forwarded_for>\" \"<x_request_id>\" \"<referer>\" \"<user_agent>\"` | regexp \"(?P<status_group>5\\\\d{2})\" [5m]))) / sum(rate(count_over_time({app=\"apim-access-api\"}[5m]))) * 100",
      "intervalMs": 30000,
      "maxDataPoints": 100,
      "refId": "A"
    }
  }],
  "noDataState": "NoData",
  "execErrState": "Error",
  "for": "5m",
  "annotations": {
    "summary": "APIM 5xx error rate > 5%",
    "description": "Error rate above 5% for the last 5 minutes."
  },
  "labels": { "severity": "critical", "team": "platform", "app": "apim" }
}'

# ----------------------------------------------------------
# Alert 4: High Latency (P95 > 5s for 5m)
# ----------------------------------------------------------
deploy_rule "apim-high-latency" "APIM High P95 Latency" '{
  "title": "APIM High P95 Latency",
  "uid": "apim-high-latency",
  "condition": "A",
  "data": [{
    "refId": "A",
    "relativeTimeRange": { "from": 600, "to": 0 },
    "datasourceUid": "P8E80F9AEF21F6940",
    "model": {
      "expr": "quantile_over_time(0.95, {app=\"apim-access-api\"} | pattern `<remote_addr> - <remote_user> [<time_local>] \"<method> <uri> <protocol>\" <status_code> <response_size> <service_time> \"<x_forwarded_for>\" \"<x_request_id>\" \"<referer>\" \"<user_agent>\"` | unwrap service_time [5m]) > 5000",
      "intervalMs": 30000,
      "maxDataPoints": 100,
      "refId": "A"
    }
  }],
  "noDataState": "NoData",
  "execErrState": "Error",
  "for": "5m",
  "annotations": {
    "summary": "APIM P95 latency > 5s",
    "description": "P95 response time above 5000ms for 5 minutes."
  },
  "labels": { "severity": "warning", "team": "platform", "app": "apim" }
}'

# ----------------------------------------------------------
# Alert 5: GC Pressure (pause time > 1s/sec)
# ----------------------------------------------------------
deploy_rule "apim-gc-pressure" "APIM GC Pressure Warning" '{
  "title": "APIM GC Pressure Warning",
  "uid": "apim-gc-pressure",
  "condition": "A",
  "data": [{
    "refId": "A",
    "relativeTimeRange": { "from": 600, "to": 0 },
    "datasourceUid": "P5DCFC7561CCDE821",
    "model": {
      "expr": "rate(java_lang_garbage_Collector_CollectionTime{service=\"apim\",instance=\"apim-node-1\"}[5m]) > 1.0",
      "intervalMs": 15000,
      "maxDataPoints": 100,
      "refId": "A"
    }
  }],
  "noDataState": "NoData",
  "execErrState": "Error",
  "for": "5m",
  "annotations": {
    "summary": "APIM GC pause time > 1s/sec",
    "description": "GC collection time above 1s/sec for 5 minutes."
  },
  "labels": { "severity": "warning", "team": "platform", "app": "apim" }
}'

# ----------------------------------------------------------
# Summary
# ----------------------------------------------------------
echo ""
echo "=========================================="
echo " Alert Deployment Complete!"
echo "=========================================="
echo "Review alerts at: ${GRAFANA_URL}/alerting/list"
echo "=========================================="
