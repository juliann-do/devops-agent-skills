# nginx annotation → Envoy Gateway / envoyRoute

Source of truth for the mapping: this file; keep any repo-level migration notes in sync with it.
Per-route settings go under `envoyRoute.gateways.<entry>`; policies apply to the whole HTTPRoute, so a
setting for one path only needs its own entry (same Gateway + host, only that path).

| Annotation (count) | Envoy Gateway | `envoyRoute` value | Notes |
|---|---|---|---|
| `whitelist-source-range` (244) | `SecurityPolicy.authorization` (Deny + Allow `clientCIDRs`) | `allowCIDRs: [..]` | Needs the XFF client-IP setting above; denied requests get 403 like nginx |
| `ssl-redirect`, `force-ssl-redirect` (209) | ALB redirect | — | Always on for the public ALB |
| `hsts`, `hsts-max-age`, `hsts-include-subdomains` (186 each) | HTTPRoute `ResponseHeaderModifier` | `responseHeaders: {Strict-Transport-Security: "max-age=31536000; includeSubDomains"}` | Copy each app's exact max-age |
| `x-frame-options` (186), custom `content-security-policy` | HTTPRoute `ResponseHeaderModifier` | `responseHeaders` | |
| `proxy-body-size` (217) | Nothing | — | Envoy streams request bodies with no size limit. nginx's 1m default and these caps go away. A hard cap needs `BackendTrafficPolicy.requestBuffer` in `BufferAndLimit` mode, which disables WebSocket upgrades, so add it only where a cap is required |
| `proxy-read-timeout`, `proxy-send-timeout` (117/81) | HTTPRoute `timeouts.request` | `timeout: <n>s` | Envoy's default is **15s**; the template sets 60s (nginx default). Use the largest of the app's timeouts; `0s` disables it for WebSocket/SSE/streaming routes |
| `proxy-connect-timeout` (71) | `BackendTrafficPolicy.timeout.tcp.connectTimeout` | — | Default 10s is fine for in-cluster backends; skip unless an app needs more |
| `enable-cors`, `cors-*` (~240) | `SecurityPolicy.cors` | `cors: {allowOrigins, allowMethods, allowHeaders, exposeHeaders, allowCredentials, maxAge}` | Origins **must include the scheme** (`https://app.example.com`); several nginx values do not. nginx defaults when only `enable-cors` is set: methods `GET, PUT, POST, DELETE, PATCH, OPTIONS`, credentials `true`, maxAge `1728000` |
| `use-regex` (36) | HTTPRoute path `RegularExpression` | `paths: [{path: <re>, type: RegularExpression}]` | Envoy uses RE2: no lookarounds. Most uses are the `(/|$)(.*)` rewrite pattern below, which needs no regex |
| `rewrite-target` (22) | HTTPRoute `URLRewrite` (`ReplacePrefixMatch`) | `paths: [{path: /x, rewritePrefix: /}]` for nginx `/x(/|$)(.*)` → `/$2` | Other capture-group rewrites need `HTTPRouteFilter.urlRewrite.path.replaceRegexMatch` (not in the template yet) |
| `upstream-vhost` (22) | HTTPRoute `URLRewrite.hostname` | not in the template yet (added when those apps move) | |
| `backend-protocol: HTTPS` / `GRPC` (30) | `BackendTLSPolicy` / `GRPCRoute` or Service `appProtocol` | per app | |
| `permanent-redirect` (7) | HTTPRoute `RequestRedirect` (301) | not in the template yet (added when those apps move) | |
| `auth-type`, `auth-secret`, `auth-realm` (15) | `SecurityPolicy.basicAuth` + 401 `responseOverride` | `basicAuthSecret: <secret>` (+ `basicAuthRealm`, default `Restricted`) | Secret key must be `.htpasswd` and hashes **only `{SHA}`**: regenerate with `htpasswd -nbs user pass`; bcrypt/apr1 entries do not work. `auth-realm` has no Envoy field: Envoy sends `realm="<request URL>"`, so browsers ask again on every path and query. The chart template must have the `responseOverride` block (see the basic-auth pilot in `references/environments.md`), which sets one realm on every 401 of the route; an app's own 401s on that route get the same header |
| `limit-rps`, `limit-burst-multiplier` (9/4) | `BackendTrafficPolicy.rateLimit.local` per client IP | `rateLimit:` | No burst knob: set `limit` to rps × burst over a short unit or accept the tighter limit |
| `proxy-buffering`, `proxy-buffer*`, `proxy-http-version` (~110) | Nothing | — | Envoy does not need them |
| `configuration-snippet` (8) | Case by case: `HTTPRouteFilter` (direct response, headers), `EnvoyExtensionPolicy` (Lua) | — | Review each one manually |

## Manual / blocking (stop and ask)

| Annotation | Why | What to do |
|---|---|---|
| `configuration-snippet`, `server-snippet` | Arbitrary nginx config | Read it; map to HTTPRouteFilter (headers, direct response) or EnvoyExtensionPolicy (Lua) by hand |
| `auth-url`, `auth-signin`, `auth-response-headers` | External auth | `SecurityPolicy.extAuth` - not in the template; design per app |
| `canary`, `canary-weight`, `canary-by-header` | Traffic split | HTTPRoute `backendRefs` weights / header matches - not in the template |
| `affinity`, `session-cookie-*` | Sticky sessions | `BackendTrafficPolicy.loadBalancer` with `consistentHash` (cookie) - not in the template |
| `ssl-passthrough` | TLS to the pod | Needs a TLS listener + TLSRoute; TLS currently ends at the ALB |
| `rewrite-target` with capture groups other than `/x(/|$)(.*)` → `/$2` | RE2 / filter shape | `URLRewrite` `ReplaceRegexMatch` - not in the template |
| `backend-protocol: HTTPS`/`GRPC`/`GRPCS` | Upstream protocol | BackendTLSPolicy / GRPCRoute / Service `appProtocol` per app |
| `proxy-body-size` that the app relies on to reject big uploads | Envoy has no default cap | `BackendTrafficPolicy.requestBuffer` (breaks WebSocket) - decide per app |
| `custom-http-errors` (controller-level, e.g. 403) | nginx error pages | Envoy returns its own body for 403/404/5xx; check the app/clients do not depend on nginx's pages |

## Backend Service kinds

Both nginx and Envoy send traffic to the endpoint IPs from the Service's EndpointSlices (not the ClusterIP).

| Service kind | nginx | Envoy Gateway | Check |
|---|---|---|---|
| With selector (EndpointSlices managed by Kubernetes) | Pod IPs | Same, ready endpoints only | Nothing extra |
| No selector + manual EndpointSlice (e.g. an EC2/RDS IP) | Works | Works | Label `kubernetes.io/service-name: <svc>`, `addressType: IPv4`, EndpointSlice port **name** = Service port name (or both unnamed); Envoy pods (the cluster's pod subnet) allowed by the target's security group |
| No selector + legacy `Endpoints` | Works | Works (Kubernetes mirrors `Endpoints` into EndpointSlices) | Same port-name rule |
| `ExternalName` | Works | **Not supported** as an HTTPRoute backend (`ResolvedRefs=False`) | **Blocker**: needs Envoy `Backend` (FQDN) with `extensionApis.enableBackend: true` in the controller config, not enabled in our charts |
| Missing Service | 503 | Route unresolved, 500 | **Blocker** |

## Behaviour differences to test explicitly

- Request timeout: Envoy default 15s; template default 60s; WebSocket/SSE need `timeout: 0s`.
- Body size: no limit on Envoy (nginx default 1m, often raised per app).
- Client IP: from X-Forwarded-For with trusted Cloudflare + VPC ranges on `public`; `allowCIDRs` and
  rate limits see the real client. On an nginx that trusts every forwarded header it could be faked; do not copy nginx-era IP
  workarounds blindly.
- Rate limit `type: Local` counts per Envoy pod (2 per Gateway) - effective limit ≈ 2× the value.
- CORS origins must include the scheme; Envoy answers preflights itself (backend never sees OPTIONS).
- Basic auth: only `{SHA}` htpasswd hashes.
