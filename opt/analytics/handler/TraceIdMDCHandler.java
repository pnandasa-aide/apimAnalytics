package com.techberry.esb.log.handler;

import org.apache.log4j.MDC;
import org.apache.synapse.MessageContext;
import org.apache.synapse.core.axis2.Axis2MessageContext;
import org.apache.synapse.rest.Handler;

import java.util.HashMap;
import java.util.Map;

public class TraceIdMDCHandler implements Handler {

    private static final String TRACE_ID_HEADER = "X-TB-TraceId";
    private static final String MDC_KEY = "tb_trace_id";

    private Map<String, Object> properties = new HashMap<String, Object>();

    public boolean handleRequest(MessageContext synCtx) {
        try {
            if (synCtx instanceof Axis2MessageContext) {
                Axis2MessageContext axis2MsgCtx = (Axis2MessageContext) synCtx;
                org.apache.axis2.context.MessageContext axis2Ctx =
                        axis2MsgCtx.getAxis2MessageContext();

                Map<String, Object> headers =
                        (Map<String, Object>) axis2Ctx.getProperty(
                                "TRANSPORT_HEADERS");

                if (headers != null) {
                    Object traceId = headers.get(TRACE_ID_HEADER);
                    if (traceId != null) {
                        MDC.put(MDC_KEY, traceId.toString());
                    }
                }
            }
        } catch (Exception e) {
            // Silently ignore — never break request processing
        }
        return true;
    }

    public boolean handleResponse(MessageContext synCtx) {
        return true;
    }

    public void addProperty(String name, Object value) {
        properties.put(name, value);
    }

    public Map getProperties() {
        return properties;
    }
}
