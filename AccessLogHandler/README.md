# AccessLogHandler

Custom WSO2 API Manager 2.6 handler that produces structured JSON access logs with cross-system trace IDs, replacing both `SESynapseLogHandler` and `TraceIdMDCHandler`.

## Design

### Why a Single Handler?

WSO2 APIM previously used two separate handlers:

- **TraceIdMDCHandler** — injected `tb_trace_id` into MDC (used by log format pattern)
- **SESynapseLogHandler** — collected all data at response time, wrote pipe-delimited lines

Both ran at the same handler chain position, so there was no benefit from having two classes. A single `AbstractSynapseHandler` does everything: captures request data immediately (guaranteed write for hang detection), collects timestamps at all four lifecycle points, and writes a final outbound line with full response context and computed latencies.

### Two Log Lines per Request

| Stage | Written At | Guaranteed? | Content |
|-------|-----------|-------------|---------|
| **inbound** | `handleRequestInFlow` | ✅ Always | Request metadata, `correlation_id`, `tb_trace_id` |
| **outbound** | `handleResponseOutFlow` | On completion | Full response + auth + API context + latencies |

Both lines share the same `correlation_id` (UUID) and `tb_trace_id` (from `X-TB-TraceId`). In Loki, correlate them with `{stage="inbound"} | json | correlation_id="<id>"` vs `{stage="outbound"} | json | correlation_id="<id>"`.

### Hang Detection

If the request enters the gateway but never completes (backend timeout, crash, CPU stall), the **inbound** line was already written in `handleRequestInFlow`. A query for inbound lines without a matching outbound line identifies hung requests:

```logql
count by (correlation_id)
  ({app="apim-access-api", stage="inbound"} | json)
  -
count by (correlation_id)
  ({app="apim-access-api", stage="outbound"} | json)
```

## Architecture Flow

### Handler Chain Position

The handler is placed in `synapse-handlers.xml` as the **only** global handler. Its position in the chain determines when data becomes available:

```
[T1] handleRequestInFlow   ← request arrives, no auth data yet
       ↓
     [Authentication handler]
       ↓
     [Throttling handler]
       ↓
[T2] handleRequestOutFlow  ← request dispatched to backend
       ↓
     [Backend service]
       ↓
[T3] handleResponseInFlow  ← response from backend
       ↓
     [Response mediation]
       ↓
[T4] handleResponseOutFlow ← response sent to client
```

### Timing Model and Latency Calculations

```text
T1 = handleRequestInFlow timestamp     (inbound line epoch_ms)
T2 = handleRequestOutFlow timestamp
T3 = handleResponseInFlow timestamp
T4 = handleResponseOutFlow timestamp   (outbound line epoch_ms)

round_trip  = T4 - T1                  → total time in gateway
gateway     = (T4 - T3) + (T2 - T1)    → time spent in mediation/processing
backend     = T3 - T2                  → time at backend server
key_manager = (T2 - T1) - throttling   → time in authentication handler
throttling  = THROTTLLING_LATENCY      → set by ThrottleHandler (WSO2 typo preserved)
```

All latencies are output in `latencies_ms` as a nested JSON object.

### Data Flow

```
Client
  │
  ▼
nginx (mc03gw.beebuddy.net)
  │  adds X-TB-TraceId header
  │  access log → {app="apim-gateway"}
  ▼
WSO2 APIM Gateway
  │  AccessLogHandler reads X-TB-TraceId
  │  writes JSON → access_api.log
  ▼
Promtail
  │  JSON parse → label extraction
  ▼
Loki
  │  queryable by labels: stage, status_code, api_name, tb_trace_id, ...
  ▼
Grafana dashboards
```

## JSON Log Format

### Inbound Line

```json
{
  "stage":          "inbound",
  "@timestamp":     "2026-07-19T22:52:01.962+07:00",
  "epoch_ms":       1784476321962,
  "correlation_id": "4b5149d8-139d-486b-b305-97a5b53c987a",
  "tb_trace_id":    "test-trace-abc-123",
  "http_method":    "GET",
  "request_uri":    "/pk-httpbin/1.0/anything",
  "context":        "/pk-httpbin/1.0",
  "client_ip":      "127.0.0.1",
  "user_agent":     "curl/7.58.0"
}
```

### Outbound Line

```json
{
  "stage":            "outbound",
  "@timestamp":       "2026-07-19T22:52:02.357+07:00",
  "epoch_ms":         1784476322357,
  "correlation_id":   "4b5149d8-139d-486b-b305-97a5b53c987a",
  "tb_trace_id":      "test-trace-abc-123",
  "http_method":      "GET",
  "request_uri":      "/pk-httpbin/1.0/anything",
  "context":          "/pk-httpbin/1.0",
  "client_ip":        "127.0.0.1",
  "user_agent":       "curl/7.58.0",
  "status_code":      200,
  "api_name":          "pk-httpbin",
  "api_version":       "1.0",
  "api_publisher":     "tmlpublisher",
  "application_name":  "MyApp",
  "application_id":    "123",
  "application_owner": "user@example.com",
  "consumer_key":      "abc123...",
  "key_type":          "PRODUCTION",
  "user_name":         "user@example.com",
  "backend_url":       "http://192.168.12.242:8080",
  "latencies_ms": {
    "throttling":  0,
    "key_manager": 340,
    "gateway":     346,
    "backend":     49,
    "round_trip":  395
  },
  "request_time_ms":  1784476321962,
  "response_time_ms": 1784476322357
}
```

## Build Instructions

### Prerequisites

- Java 8 (JDK)
- Bash

### Dependencies

The `lib/` directory contains the required JARs from WSO2 APIM 2.6:

| JAR | Source |
|-----|--------|
| `synapse-core_2.1.7.wso2v80.jar` | `repository/components/plugins/` |
| `axis2_1.6.1.wso2v28.jar` | `repository/components/plugins/` |
| `synapse-nhttp-transport_2.1.7.wso2v80.jar` | `repository/components/plugins/` |
| `json_3.0.0.wso2v1.jar` | `repository/components/plugins/` |
| `commons-logging-1.1.1.jar` | `lib/runtimes/cxf/` |

### Build

```bash
cd AccessLogHandler
./build.sh
```

Output: `build/AccessLogHandler.jar`

To clean: `./build.sh clean`

## Deploy Instructions

### 1. Deploy JAR

```bash
sudo cp build/AccessLogHandler.jar /opt/stack/runtime/apim/repository/components/lib/
sudo chown apimrun:apimrun /opt/stack/runtime/apim/repository/components/lib/AccessLogHandler.jar
```

### 2. Update `synapse-handlers.xml`

Edit `/opt/stack/runtime/apim/repository/conf/synapse-handlers.xml`:

```xml
<handlers>
    <handler name="AccessLogHandler" class="com.techberry.esb.log.handler.AccessLogHandler"/>
</handlers>
```

This replaces both `SESynapseLogHandler` and `TraceIdMDCHandler`.

### 3. Update `log4j.properties`

In `/opt/stack/runtime/apim/repository/conf/log4j.properties`, ensure the `API_ACCESSFILE` appender uses `%m%n` format (pure JSON, no prefixes):

```properties
log4j.appender.API_ACCESSFILE.layout.ConversionPattern=%m%n
```

### 4. Restart APIM

```bash
sudo systemctl restart apim
```

### 5. Update Promtail Config

The Promtail pipeline for `apim-access-api` should use a JSON stage:

```yaml
- job_name: apim-access-api
  static_configs:
    - targets: [localhost]
      labels:
        job: apim
        app: apim-access-api
        __path__: /opt/stack/runtime/apim/repository/logs/access_api.log
  pipeline_stages:
    - json:
        expressions:
          stage: stage
          status_code: status_code
          http_method: http_method
          api_name: api_name
          key_type: key_type
          application_name: application_name
          tb_trace_id: tb_trace_id
    - labels:
        stage:
        status_code:
        http_method:
        api_name:
        key_type:
        application_name:
        tb_trace_id:
```

Restart Promtail after updating:

```bash
sudo systemctl restart promtail
```

## Loki Query Examples

**All outbound requests for a specific API:**
```logql
{app="apim-access-api", stage="outbound", api_name="pk-httpbin"} | json
```

**Error rate per API:**
```logql
sum by (api_name) (
  rate({app="apim-access-api", stage="outbound"} | json | status_code >= 500 [$__rate_interval])
)
```

**Request count per application:**
```logql
sum by (application_name) (
  count_over_time({app="apim-access-api", stage="outbound"} | json [$__interval])
)
```

**Trace a specific request across inbound/outbound:**
```logql
{app="apim-access-api"} | json | correlation_id = "4b5149d8-139d-486b-b305-97a5b53c987a"
```

**Stuck (inbound-only) requests:**
```logql
{app="apim-access-api", stage="inbound"} | json
```

Since `latencies_ms` is a nested JSON object, Loki automatically flattens it at query time. For example, `latencies_ms.round_trip` becomes accessible as `latencies_ms_round_trip` in LogQL.
