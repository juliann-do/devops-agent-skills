# Environments - fill in for your clusters, and verify live before acting

The skill reads this file for clusters, chart repos, Gateways, ALBs and DNS providers. Replace every `<...>`.

## Clusters, charts, Gateways

| Env | kube context / AWS profile | App charts (envoyRoute here) | ArgoCD sync | Gateway chart | Envoy ALBs | nginx entry today |
|---|---|---|---|---|---|---|
| `<env>` | `<kube-context>` / `<aws-profile>` (`<account-id>`) | `<repo>` `<path>/<svc>` (`values-<env>.yaml`) | `<auto / manual>` | `<repo>` `<path>` (`values-<env>.yaml`) | `<env>-envoy-public`, `<env>-envoy-internal` | `<nginx LB, namespace>` |

- Gateways live in namespace `envoy-gateway-system`; route `parentRefs` use `name: public|internal`.
- Get an ALB DNS name: `kubectl -n envoy-gateway-system get ingress alb-<gateway> -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'`.
- nginx LB for a host: the `status.loadBalancer` of the host's Ingress.
- Find a chart from a host: Ingress → ArgoCD app (`argocd.argoproj.io/instance` label or `kubectl -n argocd get application -o json`
  matching namespace/path) → `spec.source.path` + `valueFiles`.

## envoyRoute template pilots (copy from here)

- `<repo>`: `<path>/templates/envoy-route.yaml` + the `envoyRoute` block of its `values.yaml` (commented reference).
- Basic auth: a chart whose template has the 401 realm `responseOverride` (see the annotation map): `<repo>` `<path>`.
- One HTTPRoute per `gateways` entry named `<release>-<key>`, `gateway:` overrides the Gateway, policies: `allowCIDRs`,
  `cors`, `basicAuthSecret` (SecurityPolicy), `rateLimit`, `requestBodyLimit` (BackendTrafficPolicy).

## Client IP / security on the public Gateways

- `clientIPDetection.xForwardedFor.trustedCIDRs` = Cloudflare IPv4 ranges (if used) + the VPC CIDR (`<vpc-cidr>`), so the real
  client wins and a faked X-Forwarded-For / CF-Connecting-IP does not.
- Keep the ALBs open to 0.0.0.0/0 (`inboundCIDRs` would block every host on the ALB); restrict per route with `allowCIDRs`.

## DNS providers

| Domain | Provider | Notes |
|---|---|---|
| `<domain>` | Cloudflare | proxied (orange) or DNS-only; edit the record target with `scripts/cf-cutover.sh` |
| `<domain>` | Route53 (`<aws-profile>`, zone `<zone-id>`) | CNAME UPSERT or alias A to the ALB; weighted records for gradual |
| others | check `dig +short NS <domain>` | |

Check proxied vs DNS-only: `dig +short <host>` returning Cloudflare IPs (104.16.0.0/13, 172.64.0.0/13, ...) = proxied.

## Access for tests

- A host outside every allowlist (e.g. `<jump-host>`) as the "not allowed" source for `allowCIDRs` tests.
- Envoy access logs: `kubectl -n envoy-gateway-system logs -l gateway.envoyproxy.io/owning-gateway-name=<gw> -c envoy`
  (JSON: `:authority`, `response_code`, `response_flags`, `downstream_remote_address`, `route_name`, `upstream_host`).
- nginx logs: `kubectl -n <nginx-namespace> logs -l app.kubernetes.io/component=controller` (status `101` = WebSocket).
