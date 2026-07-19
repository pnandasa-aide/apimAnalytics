# CORS & SSL Certificate Troubleshooting Notes

## 1. Architecture Overview

- **Portal (Store/Publiser)**: `https://mc03.beebuddy.net` — uses Let's Encrypt cert (trusted CA)
- **API Gateway**: `https://mc03gw.beebuddy.net` — uses self-signed cert (imported into browser)
- **Reverse Proxy (external)**: OpenResty at `122.155.222.162` — in front of the server, NATs traffic
- **Backend**: APIM Gateway on `127.0.0.1:8243` (HTTPS) / `127.0.0.1:8280` (HTTP)

Nginx SNI (Server Name Indication) routes traffic:
- `mc03.beebuddy.net` → `portal.conf` → `server.crt` (Let's Encrypt)
- `mc03gw.beebuddy.net` → `https.conf` → `gw.crt` (self-signed)

---

## 2. SSL Certificate: Check If Let's Encrypt Is Possible

Let's Encrypt validates domain ownership before issuing certificates. The HTTP-01 challenge requires the server to serve a token file at `http://<domain>/.well-known/acme-challenge/<token>`.

### Step-by-step checks:

```bash
# 1. Check if domain resolves to a public IP
host mc03gw.beebuddy.net 8.8.8.8
# → mc03gw.beebuddy.net has address 122.155.222.162

# 2. Check if port 80 is reachable from the internet
curl -sI "http://mc03gw.beebuddy.net" --max-time 10
# → HTTP/1.1 301 Moved Permanently  (or similar — means port 80 is open)

# 3. Check if port 443 is reachable
curl -skI "https://mc03gw.beebuddy.net" --max-time 10
# → HTTP/2 404  (means port 443 is open and TLS works)

# 4. Check the server's own public IP
curl -s ifconfig.me --max-time 5
# vs. DNS resolution — if they differ, a reverse proxy is in front
```

### Conditions for Let's Encrypt HTTP-01:
- Domain must be publicly resolvable ✓ (both domains resolve to `122.155.222.162`)
- Port 80 must be open and serve the challenge token
- The reverse proxy (if any) must forward `/.well-known/acme-challenge/` to the correct backend
- No intermediary returns 404 before the request reaches your nginx

### Our finding:
The OpenResty proxy at `122.155.222.162` intercepts port 80 and returns its own response (not proxying to our nginx). Therefore HTTP-01 validation fails for Let's Encrypt. HTTPS (port 443) does reach our nginx, but certbot's webroot plugin uses HTTP-01 only.

---

## 3. ACME, Public IP, and Certbot Verification

### What is ACME?

**ACME** (Automatic Certificate Management Environment) is the protocol Let's Encrypt uses to automate certificate issuance and validation. 

### How HTTP-01 Challenge Works:

```
1. certbot creates a token file:
   /opt/stack/nginx/data/acme/.well-known/acme-challenge/<TOKEN>

2. certbot tells Let's Encrypt CA: 
   "Check http://<domain>/.well-known/acme-challenge/<TOKEN>"

3. Let's Encrypt CA fetches the URL from the internet:
   → DNS resolves domain → public IP
   → Connects to port 80 on that IP
   → Downloads the token file
   → Verifies content matches expected value

4. If matched → domain ownership confirmed → certificate issued
```

### Public IP Role:

The public IP is what Let's Encrypt uses to reach your server. Your DNS must point to a public IP that routes to your server. In our case:
- DNS: `mc03.beebuddy.net` → `122.155.222.162`
- Server's actual outbound IP: `122.155.222.160`
- The `.162` IP is an external OpenResty reverse proxy

### Certbot Workflow:

```bash
# Install certbot (snap)
sudo snap install certbot --classic

# Run with webroot plugin
sudo certbot certonly --webroot \
  -w /opt/stack/nginx/data/acme \
  -d mc03gw.beebuddy.net \
  -d mc03.beebuddy.net

# Verify certificates
sudo certbot certificates

# Renew (automatic via systemd timer)
sudo certbot renew
```

### ACME Challenge Types — Background

ACME defines three challenge methods to prove domain ownership:

#### 1. HTTP-01 Challenge (default)

The simplest and most common method.

```
1. certbot creates file:  /var/www/.well-known/acme-challenge/<TOKEN>
2. certbot tells LE CA:   "Check http://<domain>/.well-known/acme-challenge/<TOKEN>"
3. LE CA connects to      <domain>:80  and fetches the URL
4. Verifies the content matches expected value
```

**Requirements:**
- Port 80 must be open and reachable from the internet
- The web server (or reverse proxy) must serve the `.well-known/acme-challenge/` path
- The token file must be readable at the expected path

**Pros:** Simple, no DNS admin access needed  
**Cons:** Requires port 80; blocked by firewalls or misconfigured proxies

**Certbot plugin:** `--webroot`, `--standalone`, `--nginx`

#### 2. DNS-01 Challenge (for wildcards & blocked ports)

Uses DNS TXT records instead of HTTP.

```
1. certbot tells LE CA:   "Check _acme-challenge.<domain> TXT record"
2. You (or a DNS plugin) add a TXT record to the DNS zone:
   _acme-challenge.example.com.  TXT  "<TOKEN>"
3. LE CA queries DNS and verifies the TXT record value
```

**Requirements:**
- Access to DNS provider (to add TXT records)
- For wildcards (`*.beebuddy.net`), this is the ONLY option

**Pros:** Works even if port 80/443 are blocked; can issue wildcard certs  
**Cons:** Requires DNS admin access; TXT record propagation takes time

**Certbot plugin:** `--manual` (with prompt), or DNS provider plugins (route53, cloudflare, etc.)

#### 3. TLS-ALPN-01 Challenge

Validates via TLS handshake on port 443.

```
1. certbot configures a special TLS cert on port 443
2. LE CA connects via TLS using ALPN protocol "acme-tls/1"
3. The server presents the challenge cert during TLS handshake
4. CA verifies the cert contains the expected token
```

**Requirements:**
- Port 443 must be open
- The server must support ALPN (modern nginx/TLS does)
- The challenge cert must be served on the same port as the real cert

**Pros:** No port 80 needed; works behind proxies that forward TLS  
**Cons:** Complex to set up; not supported by all ACME clients

**Certbot plugin:** Not directly supported by webroot; requires `standalone` or custom setup

#### Comparison Table:

| Challenge | Port | Wildcard? | Needs DNS admin? | Works behind proxy? | Certbot support |
|-----------|------|-----------|-----------------|---------------------|-----------------|
| **HTTP-01** | 80 | No | No | Only if proxy forwards `/.well-known/` | ✅ Full support |
| **DNS-01** | N/A | **Yes** | **Yes** | ✅ Yes (no ports needed) | ✅ Full support |
| **TLS-ALPN-01** | 443 | No | No | ✅ If TLS termination is at nginx | ⚠️ Limited |

#### Which challenge does Certbot use by default?

```bash
# Certbot tries HTTP-01 first (port 80).
# It can be forced to use a specific challenge:

sudo certbot certonly --webroot --preferred-challenges http  ...  # HTTP-01 (default)
sudo certbot certonly --manual   --preferred-challenges dns   ...  # DNS-01
sudo certbot certonly --standalone --preferred-challenges tls-alpn-01 ...  # TLS-ALPN-01
```

If HTTP-01 fails (e.g., port 80 returns 404), certbot reports failure immediately — it does NOT automatically fall back to other challenge types. You must explicitly choose the challenge method.

---

## 4. How the Reverse Proxy Impacts Verification

```
Internet → 122.155.222.162 (OpenResty) → 192.168.12.242 (this server)
```

### Problem:
1. Let's Encrypt CA resolves domain → `122.155.222.162`
2. CA sends HTTP request to port 80 on `.162`
3. OpenResty at `.162` receives the request
4. **OpenResty does NOT forward `/.well-known/acme-challenge/`** to our nginx
5. It returns 404 (or redirects to HTTPS) — validation fails

### Impact on each challenge type:

| Challenge | Port | Reaches our nginx? | Works? |
|-----------|------|-------------------|--------|
| HTTP-01 | 80 | No (OpenResty intercepts) | ✗ |
| TLS-ALPN-01 | 443 | Yes (OpenResty forwards) | Maybe |
| DNS-01 | DNS | N/A (requires DNS provider API) | ✓ |

### Workarounds:
1. **Self-signed cert** (what we did) — import CA cert into browser
2. **DNS-01 challenge** — requires DNS provider access (hostneverdie.com)
3. **Fix the OpenResty proxy** — add ACME location to the proxy config

---

## 5. Troubleshooting Procedure (How We Tracked Down the Problem)

### Step 1: Identify the browser error
```
TypeError: Failed to fetch
```
This generic error can be CORS or TLS related.

### Step 2: Test from command line (bypasses browser restrictions)
```bash
curl -sk "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything"
# -sk = skip cert verification (simulates browser that trusts the cert)
```
If curl works but browser doesn't → likely TLS cert trust issue.

### Step 3: Check browser network tab / console
```javascript
// Console shows:
// net::ERR_CERT_AUTHORITY_INVALID  → TLS certificate not trusted
// OR
// CORS policy: Multiple values     → Duplicate CORS headers
```

### Step 4: Test directly to the APIM backend
```bash
# Bypass nginx, test APIM directly
curl -sk -D- "https://127.0.0.1:8243/pk/httpbin/1.0/anything" \
  -H "Host: mc03gw.beebuddy.net"
```

### Step 5: Test CORS preflight
```bash
curl -sk -D- -X OPTIONS "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" \
  -H "Origin: https://mc03.beebuddy.net" \
  -H "Access-Control-Request-Method: POST"
```

### Step 6: Check response headers for duplicates
```bash
curl -sk -D- "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" \
  -H "Origin: https://mc03.beebuddy.net" | grep -i "access-control"
# Duplicate lines = two sources adding CORS headers
```

### Step 7: Use browser automation (headless Chrome)
```bash
# Check browser-use MCP tools for in-browser diagnosis
# Screenshot the page, check console errors, check network requests
```

### Step 8: Check OpenResty proxy
```bash
# Access the public IP directly to see what the CA sees
curl -sI "http://122.155.222.162/.well-known/acme-challenge/test"
# → Server: openresty  (confirms proxy is in front)
```

---

## 6. Generate Certificate with Let's Encrypt

We could NOT use Let's Encrypt for `mc03gw.beebuddy.net` because the OpenResty proxy blocks HTTP-01 validation. But the procedure would be:

### Prepare nginx for ACME challenge:
```nginx
# In http.conf (port 80):
location ^~ /.well-known/acme-challenge/ {
    root /opt/stack/nginx/data/acme;
    default_type text/plain;
}
```

### Run certbot:
```bash
# Create directory
sudo mkdir -p /opt/stack/nginx/data/acme
sudo chown nginx:nginx /opt/stack/nginx/data/acme

# Issue certificate
sudo certbot certonly --webroot \
  -w /opt/stack/nginx/data/acme \
  -d mc03gw.beebuddy.net \
  -d mc03.beebuddy.net \
  --non-interactive --agree-tos \
  --email admin@beebuddy.net

# Certificates are stored at:
# /etc/letsencrypt/live/mc03gw.beebuddy.net/fullchain.pem
# /etc/letsencrypt/live/mc03gw.beebuddy.net/privkey.pem
```

### For DNS-01 challenge (alternative):
```bash
# Requires DNS API credentials
sudo certbot certonly --manual \
  -d "*.beebuddy.net" -d beebuddy.net \
  --preferred-challenges dns-01 \
  --server https://acme-v02.api.letsencrypt.org/directory
# Then add the TXT record: _acme-challenge.beebuddy.net → <token>
```

### Self-signed certificate (what we used instead):
```bash
openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout gw.key -out gw.crt \
  -subj '/CN=mc03gw.beebuddy.net' \
  -addext 'subjectAltName=DNS:mc03gw.beebuddy.net' \
  -addext 'basicConstraints=critical,CA:TRUE'
```

---

## 7. Apply the Certificates (Nginx Configuration)

### Portal (mc03.beebuddy.net) — `/opt/stack/nginx/conf/all-site/portal.conf`:
```nginx
server {
    listen 443 ssl http2;
    include apidomain;                     # server_name mc03.beebuddy.net
    ssl_certificate /opt/stack/nginx/conf/ssl/server.crt;
    ssl_certificate_key /opt/stack/nginx/conf/ssl/server.key;
    # ... rest of config
}
```

### Gateway (mc03gw.beebuddy.net) — `/opt/stack/nginx/conf/all-site/https.conf`:
```nginx
server {
    listen 443 ssl http2;
    include apigwdomain;                   # server_name mc03gw.beebuddy.net
    ssl_certificate /opt/stack/nginx/conf/ssl/gw.crt;
    ssl_certificate_key /opt/stack/nginx/conf/ssl/gw.key;
    # ... rest of config
}
```

### Apply and reload:
```bash
# Test config
sudo /opt/stack/nginx/sbin/nginx -t -c /opt/stack/nginx/conf/nginx.wildfly.conf

# Reload nginx
sudo kill -HUP $(cat /opt/stack/nginx/logs/nginx.wildfly.pid)
```

### To replace self-signed with Let's Encrypt cert:
```bash
# Just copy the LE cert files
sudo cp /etc/letsencrypt/live/mc03gw.beebuddy.net/fullchain.pem \
  /opt/stack/nginx/conf/ssl/gw.crt
sudo cp /etc/letsencrypt/live/mc03gw.beebuddy.net/privkey.pem \
  /opt/stack/nginx/conf/ssl/gw.key
sudo kill -HUP $(cat /opt/stack/nginx/logs/nginx.wildfly.pid)
```

### Import self-signed CA into browser:
1. Download cert: `https://mc03.beebuddy.net/.well-known/acme-challenge/gw.crt`
2. Browser Settings → Privacy & Security → Manage Certificates → Authorities → Import
3. Select `gw.crt`, check "Trust this certificate for identifying websites"
4. Restart browser

---

## 8. Test Certificates

### Check certificate details (local file):
```bash
# Basic info
openssl x509 -in /opt/stack/nginx/conf/ssl/gw.crt -subject -issuer -dates -noout

# SAN (Subject Alternative Names)
openssl x509 -in /opt/stack/nginx/conf/ssl/gw.crt -text -noout | grep -A1 "Subject Alternative Name"

# Check if it can be used as a CA
openssl x509 -in /opt/stack/nginx/conf/ssl/gw.crt -purpose -noout | head -5
```

### Check certificate from live server:
```bash
# Via openssl s_client
openssl s_client -connect mc03gw.beebuddy.net:443 -servername mc03gw.beebuddy.net 2>/dev/null \
  | openssl x509 -subject -issuer -noout

# Via curl
curl -vI https://mc03gw.beebuddy.net 2>&1 | grep -A5 "Server certificate"
```

### Test SSL connectivity:
```bash
# Without cert verification (-k)
curl -sk "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" -w "\nHTTP %{http_code}\n"

# With full verification (should succeed if cert is trusted)
curl -s "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" -w "\nHTTP %{http_code}\n"

# Test SNI — both domains should return their own cert
echo | openssl s_client -connect mc03.beebuddy.net:443 -servername mc03.beebuddy.net 2>/dev/null \
  | openssl x509 -subject -noout
echo | openssl s_client -connect mc03gw.beebuddy.net:443 -servername mc03gw.beebuddy.net 2>/dev/null \
  | openssl x509 -subject -noout
```

### Test with specific TLS version:
```bash
openssl s_client -connect mc03gw.beebuddy.net:443 -servername mc03gw.beebuddy.net -tls1_2 2>/dev/null \
  | openssl x509 -subject -noout
```

---

## 9. CORS Configuration (Nginx)

### Problem:
- APIM backend sends its own CORS headers (`Access-Control-Allow-Origin: *` or reflected origin)
- Nginx adds another set of CORS headers with `add_header`
- Browser sees duplicate headers → **"multiple values" error**

### Solution:
Strip the APIM backend's CORS headers before adding nginx's own.

### Final nginx CORS config (`/opt/stack/nginx/conf/all-site/https.conf`):

```nginx
# CORS origin validation — allow any beebuddy.net subdomain
set $cors_origin "";
if ($http_origin ~* (https?://[^/]*\.beebuddy\.net(:[0-9]+)?$)) {
    set $cors_origin $http_origin;
}

location / {
    # Handle CORS preflight (OPTIONS requests directly)
    if ($request_method = OPTIONS) {
        add_header Access-Control-Allow-Origin $cors_origin always;
        add_header Access-Control-Allow-Methods "GET,PUT,POST,DELETE,PATCH,OPTIONS" always;
        add_header Access-Control-Allow-Headers "authorization,Access-Control-Allow-Origin,Content-Type,SOAPAction" always;
        add_header Access-Control-Allow-Credentials "false" always;
        add_header Content-Length 0;
        add_header Content-Type text/plain;
        return 204;
    }

    # Strip APIM backend CORS headers to avoid duplicates with our own
    proxy_hide_header Access-Control-Allow-Origin;
    proxy_hide_header Access-Control-Allow-Methods;
    proxy_hide_header Access-Control-Allow-Headers;
    proxy_hide_header Access-Control-Allow-Credentials;

    proxy_set_header Host $http_host;
    proxy_pass https://apigw_https;

    # CORS headers on all responses (only our headers, no duplicates)
    add_header Access-Control-Allow-Origin $cors_origin always;
    add_header Access-Control-Allow-Methods "GET,PUT,POST,DELETE,PATCH,OPTIONS" always;
    add_header Access-Control-Allow-Headers "authorization,Access-Control-Allow-Origin,Content-Type,SOAPAction" always;
    add_header Access-Control-Allow-Credentials "false" always;
}
```

### Why not just forward APIM's CORS headers?
1. Some APIs have `corsConfigurationEnabled: false` — they send NO CORS headers
2. The APIM sends `Access-Control-Allow-Credentials: true` which conflicts with `*` origin
3. Preflight (OPTIONS) must be handled at nginx level — APIM doesn't handle it reliably
4. Consistent policy: ALL APIs get the same CORS headers via nginx

### APIM-level CORS config (`api-manager.xml`):
```xml
<CORSConfiguration>
    <Enabled>true</Enabled>
    <Access-Control-Allow-Origin>*</Access-Control-Allow-Origin>
    <Access-Control-Allow-Methods>GET,PUT,POST,DELETE,PATCH,OPTIONS</Access-Control-Allow-Methods>
    <Access-Control-Allow-Headers>authorization,Access-Control-Allow-Origin,Content-Type,SOAPAction</Access-Control-Allow-Headers>
    <Access-Control-Allow-Credentials>false</Access-Control-Allow-Credentials>
</CORSConfiguration>
```

### Access-Control-Allow-Credentials: false — Detailed Explanation

This header controls whether the browser is **allowed to send credentials automatically** (cookies, HTTP authentication) with cross-origin requests.

#### What `credentials` actually controls:

| Auth method | Sent how? | Affected by `credentials: false`? |
|---|---|---|
| **Session cookie** (JSESSIONID) | Browser auto-sends | **Yes** — browser will NOT send cookies |
| **Basic auth** via browser (e.g. `Authorization: Basic xxx` triggered by a 401) | Browser auto-attaches | **Yes** — browser will NOT auto-attach |
| **Bearer token** (`Authorization: Bearer xxx` set in JS code) | Explicitly set via `fetch()` headers option | **No** — JS controls this, not the credentials flag |
| **Basic auth** set in JS code (`Authorization: Basic xxx` via `btoa()`) | Explicitly set via `fetch()` headers option | **No** — JS controls this, not the credentials flag |

#### The key distinction:

There are **two ways** an `Authorization` header can be sent:

**1. Set explicitly in JavaScript (our case):**
```javascript
// Swagger UI or custom JS explicitly builds this header
const token = '...';
fetch('https://mc03gw.beebuddy.net/token', {
  method: 'POST',
  headers: {
    'Authorization': 'Basic ' + btoa(clientId + ':' + clientSecret),  // ← JS controls this
    'Content-Type': 'application/x-www-form-urlencoded'
  },
  body: 'grant_type=client_credentials'
});
```
Since JavaScript **explicitly writes** the `Authorization` header, the browser sends it regardless of the `credentials` flag. The `credentials` flag only controls what the browser **auto-sends** — it has no control over headers your code explicitly sets.

**2. Auto-sent by the browser (not our case):**
```
If Access-Control-Allow-Credentials: true
  → Browser auto-attaches:
    Cookie: JSESSIONID=abc123           (for same-site session)
    Authorization: Basic Zm9vOmJhcg==   (if 401 challenge happened)
```

#### How it affects the `/token` endpoint:

```
Browser (mc03.beebuddy.net)
  │
  ├── OPTIONS https://mc03gw.beebuddy.net/token  (preflight)
  │   Headers:
  │     Origin: https://mc03.beebuddy.net
  │     Access-Control-Request-Method: POST
  │     Access-Control-Request-Headers: authorization  ← must be allowed
  │
  ├── ← 204 No Content
  │     access-control-allow-origin: https://mc03.beebuddy.net     ✅
  │     access-control-allow-methods: POST                          ✅
  │     access-control-allow-headers: authorization                 ✅ explicitly listed
  │     access-control-allow-credentials: false                     ✅ has no effect here
  │
  ├── POST https://mc03gw.beebuddy.net/token
  │     Authorization: Basic <base64>     ← explicitly set by JS, bypasses credentials flag
  │     grant_type=client_credentials
  │
  └── ← 200 OK
        access-control-allow-origin: https://mc03.beebuddy.net     ✅ CORS passes
```

The critical check is `Access-Control-Allow-Headers: authorization` — this tells the browser: **"It is safe to send the `authorization` header"**. The `credentials` flag is irrelevant here because the header is JS-controlled.

#### Summary:

| Scenario | Works with `credentials: false`? | Reason |
|---|---|---|
| `Authorization: Bearer <token>` set in JS | ✅ Yes | JS explicitly sets the header |
| `Authorization: Basic <base64>` set in JS | ✅ Yes | JS explicitly sets the header |
| `fetch(url, {credentials: 'include'})` | ❌ Blocked | Browser auto-sends cookies |
| `XMLHttpRequest` with `withCredentials=true` | ❌ Blocked | Browser auto-sends cookies |

**Bottom line**: For Bearer token and Basic auth (client credentials) flows where JavaScript builds the header explicitly, `Access-Control-Allow-Credentials: false` has **no impact**. The `/token` endpoint will work correctly.

---

## 10. Test CORS

### Test preflight (OPTIONS) request:
```bash
curl -sk -D- -X OPTIONS "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" \
  -H "Origin: https://mc03.beebuddy.net" \
  -H "Access-Control-Request-Method: POST" \
  -H "Access-Control-Request-Headers: authorization,content-type" \
  --max-time 10 2>/dev/null | head -15
```
Expected response:
```
HTTP/2 204
access-control-allow-origin: https://mc03.beebuddy.net
access-control-allow-methods: GET,PUT,POST,DELETE,PATCH,OPTIONS
access-control-allow-headers: authorization,Access-Control-Allow-Origin,Content-Type,SOAPAction
access-control-allow-credentials: false
```

### Test actual CORS request:
```bash
curl -sk -D- "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" \
  -H "Origin: https://mc03.beebuddy.net" \
  -H "Authorization: Bearer <valid_token>" \
  --max-time 10 2>/dev/null | grep -i "access-control\|HTTP/"
```

### Test that only ONE set of headers is returned:
```bash
curl -sk -D- "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" \
  -H "Origin: https://mc03.beebuddy.net" \
  --max-time 10 2>/dev/null | grep -c "access-control-allow-origin"
# Must return 1, not 2
```

### Test with disallowed origin (should get empty origin):
```bash
curl -sk -D- "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" \
  -H "Origin: https://evil.com" \
  --max-time 10 2>/dev/null | grep -i "access-control-allow-origin"
# access-control-allow-origin:   (empty — request blocked)
```

### Test preflight with disallowed origin:
```bash
curl -sk -D- -X OPTIONS "https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything" \
  -H "Origin: https://evil.com" \
  -H "Access-Control-Request-Method: POST" \
  --max-time 10 2>/dev/null | grep -i "access-control-allow-origin\|HTTP/"
# Should return 204 but with empty origin header
```

### Test in browser (using fetch from console):
```javascript
// Open browser DevTools Console on mc03.beebuddy.net
fetch('https://mc03gw.beebuddy.net/pk/httpbin/1.0/anything', {
  method: 'GET',
  headers: { 'Authorization': 'Bearer <token>' }
}).then(r => r.text()).then(console.log).catch(console.error)
```

### Check nginx access log for request flow:
```bash
sudo grep "acme-challenge\|access-control" /opt/stack/nginx/logs/apim_access.log | tail -10
```
