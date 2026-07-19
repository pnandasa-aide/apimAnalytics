package com.techberry.esb.log.handler;

import org.apache.axis2.context.MessageContext;
import org.apache.commons.logging.Log;
import org.apache.commons.logging.LogFactory;
import org.apache.synapse.AbstractSynapseHandler;
import org.apache.synapse.SynapseConstants;
import org.apache.synapse.core.axis2.Axis2MessageContext;
import org.apache.synapse.rest.RESTConstants;
import org.apache.synapse.transport.nhttp.NhttpConstants;
import org.json.JSONObject;

import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.util.Map;
import java.util.UUID;

/**
 * Custom APIM access log handler producing structured JSON log lines.
 *
 * Logs TWO lines per API request:
 *   INBOUND  — written in handleRequestInFlow (always logged, even if request hangs)
 *   OUTBOUND — written in handleResponseOutFlow (includes full response data + latencies)
 *
 * Both lines share a correlation_id for linking. The tb_trace_id field
 * carries the X-TB-TraceId header from nginx for cross-system tracing.
 *
 * Replaces both SESynapseLogHandler and TraceIdMDCHandler.
 */
public class AccessLogHandler extends AbstractSynapseHandler {

    private static final Log LOG = LogFactory.getLog(AccessLogHandler.class);
    private static final DateTimeFormatter ISO_FMT = DateTimeFormatter.ISO_OFFSET_DATE_TIME;

    // ---- MessageContext property keys (cross-lifecycle data sharing) ----
    private static final String P = "ACC_LOG_";
    private static final String P_CORRELATION_ID = P + "CORRELATION_ID";
    private static final String P_TB_TRACE_ID = P + "TB_TRACE_ID";
    private static final String P_HTTP_METHOD = P + "HTTP_METHOD";
    private static final String P_REQUEST_URI = P + "REQUEST_URI";
    private static final String P_CONTEXT = P + "CONTEXT";
    private static final String P_CLIENT_IP = P + "CLIENT_IP";
    private static final String P_USER_AGENT = P + "USER_AGENT";
    private static final String P_T1 = P + "T1";
    private static final String P_T2 = P + "T2";
    private static final String P_T3 = P + "T3";

    // ---- WSO2 APIM MessageContext property names ----
    // (set by APIAuthenticationHandler, ThrottleHandler, etc.)
    private static final String AP_APP_NAME = "APPLICATION_NAME";
    private static final String AP_APP_ID = "APPLICATION_ID";
    private static final String AP_END_USER = "END_USER_NAME";
    private static final String AP_APP_OWNER = "APPLICATION_OWNER";
    private static final String AP_CONSUMER_KEY = "CONSUMER_KEY";
    private static final String AP_KEY_TYPE = "KEY_TYPE";
    // WSO2 typo: THROTTLLING has double T
    private static final String AP_THROTTLING = "THROTTLLING_LATENCY";

    // SELogTrackUtil property names (from decompiled bytecode)
    private static final String UT_API = "api.ut.api";
    private static final String UT_VERSION = "api.ut.version";
    private static final String UT_PUBLISHER = "api.ut.apiPublisher";

    // =====================================================================
    //  REQUEST IN  —  first lifecycle point (request arrives)
    // =====================================================================
    @Override
    public boolean handleRequestInFlow(org.apache.synapse.MessageContext ctx) {
        try {
            long t1 = System.currentTimeMillis();
            ctx.setProperty(P_T1, t1);

            String correlationId = UUID.randomUUID().toString();
            ctx.setProperty(P_CORRELATION_ID, correlationId);

            // Navigate to Axis2 context for transport-level data
            org.apache.axis2.context.MessageContext axisCtx =
                    ((Axis2MessageContext) ctx).getAxis2MessageContext();
            Map<String, Object> headers =
                    (Map<String, Object>) axisCtx.getProperty(
                            org.apache.axis2.context.MessageContext.TRANSPORT_HEADERS);

            String tbTraceId = null;
            String httpMethod = null;
            String clientIp = null;
            String userAgent = null;

            if (headers != null) {
                // X-TB-TraceId from nginx (cross-system trace)
                Object h = headers.get("X-TB-TraceId");
                if (h != null) {
                    tbTraceId = h.toString();
                    ctx.setProperty(P_TB_TRACE_ID, tbTraceId);
                }

                h = headers.get("User-Agent");
                if (h != null) {
                    userAgent = h.toString();
                    ctx.setProperty(P_USER_AGENT, userAgent);
                }

                // X-Forwarded-For → first address is real client IP
                h = headers.get("X-Forwarded-For");
                if (h != null) {
                    String xff = h.toString();
                    clientIp = xff.indexOf(',') > 0
                            ? xff.substring(0, xff.indexOf(','))
                            : xff;
                }
            }

            // Fallback: Axis2 remote address
            if (clientIp == null) {
                Object addr = axisCtx.getProperty(MessageContext.REMOTE_ADDR);
                if (addr != null) clientIp = addr.toString();
            }
            if (clientIp != null) ctx.setProperty(P_CLIENT_IP, clientIp);

            // HTTP method
            Object m = axisCtx.getProperty("HTTP_METHOD");
            if (m != null) {
                httpMethod = m.toString();
                ctx.setProperty(P_HTTP_METHOD, httpMethod);
            }

            // REST path & context
            Object uri = ctx.getProperty(RESTConstants.REST_FULL_REQUEST_PATH);
            if (uri != null) ctx.setProperty(P_REQUEST_URI, uri.toString());

            Object apiCtx = ctx.getProperty(RESTConstants.REST_API_CONTEXT);
            if (apiCtx != null) ctx.setProperty(P_CONTEXT, apiCtx.toString());

            // ---- Build inbound JSON ----
            JSONObject j = new JSONObject();
            j.put("stage", "inbound");
            j.put("@timestamp", ZonedDateTime.now().format(ISO_FMT));
            j.put("epoch_ms", t1);
            j.put("correlation_id", correlationId);
            putNN(j, "tb_trace_id", tbTraceId);
            putNN(j, "http_method", httpMethod);
            putNN(j, "request_uri", uri);
            putNN(j, "context", apiCtx);
            putNN(j, "client_ip", clientIp);
            putNN(j, "user_agent", userAgent);

            LOG.info(j.toString());

        } catch (Exception e) {
            LOG.error("AccessLogHandler.handleRequestInFlow error", e);
        }
        return true;
    }

    // =====================================================================
    //  REQUEST OUT  —  request being dispatched to backend
    // =====================================================================
    @Override
    public boolean handleRequestOutFlow(org.apache.synapse.MessageContext ctx) {
        ctx.setProperty(P_T2, System.currentTimeMillis());
        return true;
    }

    // =====================================================================
    //  RESPONSE IN  —  response returned from backend
    // =====================================================================
    @Override
    public boolean handleResponseInFlow(org.apache.synapse.MessageContext ctx) {
        ctx.setProperty(P_T3, System.currentTimeMillis());
        return true;
    }

    // =====================================================================
    //  RESPONSE OUT  —  final lifecycle point (response sent to client)
    // =====================================================================
    @Override
    public boolean handleResponseOutFlow(org.apache.synapse.MessageContext ctx) {
        try {
            long t4 = System.currentTimeMillis();

            Long t1 = (Long) ctx.getProperty(P_T1);
            Long t2 = (Long) ctx.getProperty(P_T2);
            Long t3 = (Long) ctx.getProperty(P_T3);

            if (t1 == null) return true;           // no inbound data
            if (t2 == null) t2 = t4;
            if (t3 == null) t3 = t4;

            String correlationId = (String) ctx.getProperty(P_CORRELATION_ID);
            if (correlationId == null) correlationId = UUID.randomUUID().toString();

            String tbTraceId   = (String) ctx.getProperty(P_TB_TRACE_ID);
            String httpMethod  = (String) ctx.getProperty(P_HTTP_METHOD);
            String requestUri  = (String) ctx.getProperty(P_REQUEST_URI);
            String context     = (String) ctx.getProperty(P_CONTEXT);
            String clientIp    = (String) ctx.getProperty(P_CLIENT_IP);
            String userAgent   = (String) ctx.getProperty(P_USER_AGENT);

            // API / auth properties (set by downstream handlers)
            String apiName       = (String) ctx.getProperty(UT_API);
            String apiVersion    = (String) ctx.getProperty(UT_VERSION);
            String apiPublisher  = (String) ctx.getProperty(UT_PUBLISHER);
            String appName       = (String) ctx.getProperty(AP_APP_NAME);
            String appId         = (String) ctx.getProperty(AP_APP_ID);
            String appOwner      = (String) ctx.getProperty(AP_APP_OWNER);
            String consumerKey   = (String) ctx.getProperty(AP_CONSUMER_KEY);
            String keyType       = (String) ctx.getProperty(AP_KEY_TYPE);
            String endUserName   = (String) ctx.getProperty(AP_END_USER);
            String backendUrl    = (String) ctx.getProperty(SynapseConstants.ENDPOINT_PREFIX);

            // HTTP status code
            org.apache.axis2.context.MessageContext axisCtx =
                    ((Axis2MessageContext) ctx).getAxis2MessageContext();
            Integer statusCode = null;
            Object sc = axisCtx.getProperty(NhttpConstants.HTTP_SC);
            if (sc != null) {
                try { statusCode = Integer.valueOf(sc.toString()); }
                catch (NumberFormatException ignored) {}
            }

            // Throttling latency (WSO2 typo: THROTTLLING)
            long throttlingLat = 0;
            Object tl = ctx.getProperty(AP_THROTTLING);
            if (tl != null) {
                try { throttlingLat = Long.parseLong(tl.toString()); }
                catch (NumberFormatException ignored) {}
            }

            // ---- Latency calculations ----
            long roundTrip = t4 - t1;
            long gatewayLat = (t4 - t3) + (t2 - t1);
            long kmLat = (t2 - t1) - throttlingLat;
            long backendLat = t3 - t2;

            // ---- Build outbound JSON ----
            JSONObject j = new JSONObject();
            j.put("stage", "outbound");
            j.put("@timestamp", ZonedDateTime.now().format(ISO_FMT));
            j.put("epoch_ms", t4);
            j.put("correlation_id", correlationId);
            putNN(j, "tb_trace_id", tbTraceId);
            putNN(j, "http_method", httpMethod);
            putNN(j, "request_uri", requestUri);
            putNN(j, "context", context);
            putNN(j, "client_ip", clientIp);
            putNN(j, "user_agent", userAgent);

            if (statusCode != null) j.put("status_code", statusCode);
            putNN(j, "api_name", apiName);
            putNN(j, "api_version", apiVersion);
            putNN(j, "api_publisher", apiPublisher);
            putNN(j, "application_name", appName);
            putNN(j, "application_id", appId);
            putNN(j, "application_owner", appOwner);
            putNN(j, "consumer_key", consumerKey);
            putNN(j, "key_type", keyType);
            putNN(j, "user_name", endUserName);
            putNN(j, "backend_url", backendUrl);

            JSONObject lat = new JSONObject();
            lat.put("throttling", throttlingLat);
            lat.put("key_manager", Math.max(0, kmLat));
            lat.put("gateway", Math.max(0, gatewayLat));
            lat.put("backend", Math.max(0, backendLat));
            lat.put("round_trip", roundTrip);
            j.put("latencies_ms", lat);

            j.put("request_time_ms", t1);
            j.put("response_time_ms", t4);

            LOG.info(j.toString());

        } catch (Exception e) {
            LOG.error("AccessLogHandler.handleResponseOutFlow error", e);
        }
        return true;
    }

    // ---- helper: put non-null value into JSONObject ----
    private static void putNN(JSONObject j, String key, Object value) {
        if (value != null) {
            j.put(key, value);
        }
    }
}
