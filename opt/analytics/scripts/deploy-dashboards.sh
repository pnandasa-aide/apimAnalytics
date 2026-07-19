#!/usr/bin/env bash
# ============================================================
# deploy-dashboards.sh
# Deploy Grafana dashboards + alert rules to analytics host
# Usage:
#   ./deploy-dashboards.sh                          # Deploy via API
#   ./deploy-dashboards.sh --provisioning            # Deploy via file provisioning (requires Grafana restart)
# ============================================================
set -euo pipefail

ANALYTICS_HOST="${1:-192.168.12.15}"
GRAFANA_URL="http://${ANALYTICS_HOST}:3000"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

echo "=========================================="
echo " Grafana Dashboard & Alert Deployer"
echo " Target: ${GRAFANA_URL}"
echo "=========================================="

# ------------------------------------------------------------------
# Verify connectivity
# ------------------------------------------------------------------
echo ""
echo ">>> Checking Grafana connectivity..."
GRAFANA_VERSION=$(curl -s --max-time 5 "${GRAFANA_URL}/api/health" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('version','UNKNOWN'))" 2>/dev/null || echo "UNREACHABLE")
if [ "${GRAFANA_VERSION}" = "UNREACHABLE" ]; then
    echo "ERROR: Cannot reach Grafana at ${GRAFANA_URL}"
    exit 1
fi
echo "    Grafana ${GRAFANA_VERSION} — OK"

# ------------------------------------------------------------------
# Deploy API Operations Dashboard
# ------------------------------------------------------------------
echo ""
echo ">>> Deploying: APIM — API Operations (Real-Time)..."
DASHBOARD_JSON=$(cat "${PROJECT_DIR}/dashboards/api-operations.json")
DASHBOARD_PAYLOAD="{\"dashboard\":$(echo "${DASHBOARD_JSON}" | python3 -c "import json,sys; d=json.load(sys.stdin); print(json.dumps(d['dashboard']))"),\"overwrite\":true}"

HTTP_CODE=$(curl -s -o /tmp/grafana-resp.json -w "%{http_code}" \
    -X POST "${GRAFANA_URL}/api/dashboards/db" \
    -H "Content-Type: application/json" \
    -d "${DASHBOARD_PAYLOAD}")

if [ "${HTTP_CODE}" = "200" ]; then
    DASHBOARD_URL=$(python3 -c "import json; d=json.load(open('/tmp/grafana-resp.json')); print(d.get('url',''))" 2>/dev/null)
    echo "    ✅ API Operations Dashboard deployed → ${DASHBOARD_URL}"
else
    echo "    ❌ Failed (HTTP ${HTTP_CODE}): $(cat /tmp/grafana-resp.json 2>/dev/null)"
    exit 1
fi

# ------------------------------------------------------------------
# Deploy Business Analytics Dashboard
# ------------------------------------------------------------------
echo ""
echo ">>> Deploying: APIM — Business Analytics..."
DASHBOARD_JSON=$(cat "${PROJECT_DIR}/dashboards/business-analytics.json")
DASHBOARD_PAYLOAD="{\"dashboard\":$(echo "${DASHBOARD_JSON}" | python3 -c "import json,sys; d=json.load(sys.stdin); print(json.dumps(d['dashboard']))"),\"overwrite\":true}"

HTTP_CODE=$(curl -s -o /tmp/grafana-resp.json -w "%{http_code}" \
    -X POST "${GRAFANA_URL}/api/dashboards/db" \
    -H "Content-Type: application/json" \
    -d "${DASHBOARD_PAYLOAD}")

if [ "${HTTP_CODE}" = "200" ]; then
    DASHBOARD_URL=$(python3 -c "import json; d=json.load(open('/tmp/grafana-resp.json')); print(d.get('url',''))" 2>/dev/null)
    echo "    ✅ Business Analytics Dashboard deployed → ${DASHBOARD_URL}"
else
    echo "    ❌ Failed (HTTP ${HTTP_CODE}): $(cat /tmp/grafana-resp.json 2>/dev/null)"
    exit 1
fi

# ------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------
echo ""
echo "=========================================="
echo " Deployment Complete!"
echo "=========================================="
echo ""
echo "Access your dashboards at:"
echo "  ${GRAFANA_URL}/d/apim-api-operations"
echo "  ${GRAFANA_URL}/d/apim-business-analytics"
echo ""
echo "Logs data:    Loki datasource → ${GRAFANA_URL}/explore"
echo "Metrics data: Thanos datasource → ${GRAFANA_URL}/explore"
echo "=========================================="
