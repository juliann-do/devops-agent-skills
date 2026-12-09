---
name: nginx-to-envoy
description: Migrate one service (one or more hosts) from ingress-nginx to Envoy Gateway on EKS clusters (environments listed in references/environments.md) - assess the live Ingress and its annotations, write the envoyRoute values in the service's chart (one PR), validate nginx and Envoy side by side before DNS moves, give the exact DNS cutover change (Cloudflare or Route53) with rollback, validate after the cutover, and finally retire the Ingress. Not read-only - it opens PRs and can change DNS - so every write is gated on an explicit confirmation, and prod DNS is only handed over as commands. Uses the envoy-migration-validator agent (pre / parallel / post) , scripts/compare.sh and scripts/cf-cutover.sh (Cloudflare switch with backup/rollback). Use when asked to "migrate X to envoy", "move this host off nginx", "cutover to gateway api", "switch DNS to the envoy ALB", or similar.
license: MIT
metadata:
  author: devops-skills contributors
  version: "1.0.0"
---

# nginx → Envoy Gateway migration (per service)

You move one service at a time from ingress-nginx to Envoy Gateway without downtime:
the Envoy route runs **next to** the nginx Ingress, is proven equal, then DNS moves,
then the Ingress is retired. These instructions are for an agent with no context:
follow the phases in order and stop at every gate.

> Fill in `references/environments.md` (clusters, chart repos, Gateways, ALBs, DNS providers) before first use.

## Rules (always)

- Every write needs an explicit "yes" in chat for that write: PRs, DNS records, Ingress removal.
  Prod: hand over DNS commands, never run them (the user runs them).
- Never delete anything (Ingress, records, ALBs) without in-the-moment confirmation; retiring an
  Ingress is a values change (`ingress.enabled: false`), not a `kubectl delete`.
- Never merge PRs, never ArgoCD-sync. Check a PR is mergeable before saying it is ready.
- Never print Secrets, htpasswd contents, kubeconfig or tfstate.
- No AI attribution in commits, PR text or Jira.
- Read `references/annotation-map.md` before writing values; read `references/environments.md`
  for clusters, repos, ALBs and DNS providers.

## Phase 0 - Inputs

Ask for (or infer and confirm): the host(s), the environment (one of those in `references/environments.md`), and
which Gateway each host belongs on (`public` for internet traffic, `internal` for VPC-only).
One run = one service (one chart). Several hosts of the same chart are fine.

## Phase 1 - Assess (read-only) → validator `pre`

Run the `envoy-migration-validator` agent in `pre` mode with the hosts and env (or do its steps
yourself). It returns, per host:

- Ingress(es): namespace, name, class, paths, backend Service:port, **every** `nginx.ingress.kubernetes.io/*` annotation.
- Backend Service exists and has ready endpoints; its kind (selector / selectorless + manual EndpointSlice or `Endpoints` / `ExternalName`).
- Chart location (ArgoCD app → repo/path/values file) and whether it already has `templates/envoy-route.yaml`.
- DNS: provider (Cloudflare / Route53), record type and target, proxied or not, wildcard records that cover the host.
- Envoy side: Gateway `Programmed=True`, its ALB address, ALB certificate covers the host.
- Baseline: `scripts/compare.sh` from the current DNS path for the main paths (status, size, headers).
- Verdict per host: **GO**, or **BLOCKED** with the reason.

Blockers (stop and report, do not improvise): annotations marked "manual" in the annotation map
(`configuration-snippet`, `server-snippet`, `auth-url`, `canary*`, `affinity`/session cookies,
`ssl-passthrough`, capture-group rewrites other than the `(/|$)(.*)` pattern), a host not covered
by the ALB certificate, a Gateway not Programmed, a backend with no endpoints, an `ExternalName`
backend Service, a selectorless Service whose EndpointSlice port name does not match the Service port
(see "Backend Service kinds" in the annotation map).

Show the report and the planned `envoyRoute` values. Gate: "Open the PR?"

## Phase 2 - Route next to the Ingress (one PR)

1. Branch from the chart repo's default branch (name: `<ticket>-<service>-envoy-route`).
2. If the chart has no `templates/envoy-route.yaml`, copy it (and the `envoyRoute` block of
   `values.yaml`, which is the commented reference) from the pilot listed in `references/environments.md`.
3. In `values-<env>.yaml` add, per Gateway entry, everything under the entry:
   ```yaml
   envoyRoute:
     enabled: true
     gateways:
       public:
         hostnames: [<host>]
         service: <Service name>     # required unless the chart's template defaults it to the chart's Service
         port: <Service port>
         timeout: 60s                # largest of proxy-read/send-timeout; 0s for WebSocket/SSE
         # allowCIDRs / cors / basicAuthSecret / rateLimit / responseHeaders from the annotation map
   ```
   Several hosts → one entry per host (`public-<x>: {gateway: public, ...}`). A policy on one path
   only → a second entry on the same Gateway + host with just that path.
   Leave the `ingress` block untouched.
4. Render and validate: `helm lint`, `helm template ... --show-only templates/envoy-route.yaml`, then
   `kubectl apply --dry-run=server -f <rendered>` against the target cluster (namespace of the app).
   The Ingress render must be byte-identical to `main`. Also check that every label/annotation value in the
   rendered routes is a non-empty string (`yq ea '[.metadata.labels // {} | to_entries[] | select((.value|type) != "!!str")] | length'`
   must be 0): ArgoCD rejects `null` label values (`ComparisonError ... non-string value in the map`) even though
   `helm lint` and the server dry-run accept them, e.g. a label from a value the chart does not define.
5. Commit, push, open the PR. Body: hosts, annotation → envoyRoute mapping, "no traffic moves", the
   dry-run result, and the post-merge check. Report the PR URL and wait for the merge.

## Phase 3 - Prove equality before DNS → validator `parallel`

After the user says it is merged (and synced - stag/uat/prod apps are manual sync in ArgoCD):
run the validator in `parallel` mode. It checks:

- HTTPRoute `Accepted` + `ResolvedRefs` on every parent; SecurityPolicy / BackendTrafficPolicy `Accepted`.
- For hosts with an allowlist behind Cloudflare use `-a dns` (nginx through Cloudflare): nginx takes the client IP
  from `CF-Connecting-IP`, so a request sent straight to the nginx LB is seen as the LB's own address and gets 403.
- `scripts/compare.sh -H <host> -a <nginx LB> -b <Envoy ALB> <paths...>` for the paths listed in the
  Ingress plus the app's real endpoints (ask the user for 3-5: login, an API call, a static asset,
  a 404). Use `-o https://<allowed origin>` when CORS is configured (adds the OPTIONS preflight).
- allowCIDRs: from an allowed IP → 200, from a non-allowed IP (the stag jump host) → 403.
- basic auth: no credentials → 401 on both, and Envoy's `WWW-Authenticate` realm must be the same on `/` and on a
  deep path with a query string (`/x/y?z=1`). A realm that contains the URL means the template lacks the 401
  `responseOverride`: browsers then ask for the password again on every page.
- WebSocket / long requests / uploads if the app uses them (ask): Envoy's default request timeout is
  15s (the template sets 60s) and nginx's body-size cap does not exist on Envoy.
- WebSocket: find them in the nginx logs (status `101`, last 24h) - do not rely on asking. A route with
  `requestBodyLimit` buffers the request and Envoy answers the upgrade with **403**: give each WebSocket path
  its own entry without `requestBodyLimit` and with `timeout: 0s`, and test the upgrade through the ALB (101).

Every DIFF must be explained or fixed (another PR) before the cutover. Gate: "Cut over DNS?"

## Phase 4 - DNS cutover (suggest; prod = commands only)

Build the plan from the validator's DNS facts. Show it as: current record → new record, how to roll
back, and what to watch. See `references/environments.md` for the provider per domain.

**Before (any provider)**
- The Envoy ALB certificate covers the host (validator checked). Cloudflare SSL mode stays Full/Full (strict).
- Check for a **wildcard** record (`*.domain`) or other names CNAME'd to the same target: change only
  the host being migrated, never the wildcard (it would move every subdomain).
- Note the current value exactly (for rollback) in the PR or Jira.
- Pick a low-traffic window for prod; announce it.

**Cloudflare (domains marked Cloudflare in `references/environments.md`)**
- Record proxied (orange cloud): edit the record's target from the nginx LB hostname to the Envoy ALB
  hostname (CNAME, keep Proxied on). Takes effect at Cloudflare's edge within seconds; TTL is "Auto".
  Rollback = put the old target back (seconds).
- Record DNS-only (grey cloud): same edit, but clients cache for the record TTL: set TTL to 60s a day
  before, then switch. Consider turning the proxy on in a separate step, not during the cutover.
- No gradual split without Cloudflare Load Balancing (paid). Cut over the whole host; the rollback is instant.
- Via API: `scripts/cf-cutover.sh -o <nginx LB> -n <Envoy ALB> [-f hosts.txt] [host ...]` (dry run; add `-y`
  to apply). It changes only a single CNAME pointing at the old target, keeps proxied/TTL, writes each record to a
  JSONL backup before patching, and prints the rollback (`cf-cutover.sh -r <backup.jsonl> -y`). Needs `CF_API_TOKEN`
  with Zone:DNS:Edit; the user exports it, it is never pasted in chat. Cut over in waves (a low-risk host first).

**Route53 (domains marked Route53 in `references/environments.md`)**
- Prefer an **alias A record** to the ALB (no TTL to wait for, health-evaluated):
  hosted zone id of the ALB from `aws elbv2 describe-load-balancers --names <alb> --query 'LoadBalancers[0].CanonicalHostedZoneId'`.
- If the current record is a CNAME with a long TTL: lower it to 60s at least one old-TTL in advance.
- Gradual option (prod, risky hosts): **weighted** records with the same name - `nginx` (SetIdentifier)
  weight 90 and `envoy` weight 10, then 50/50, then 0/100 - watching errors between steps. Alias
  weighted records shift within ~60s. Rollback = weights back.
- Change batch (UPSERT, user runs it for prod):
  ```json
  {"Comment":"<ticket> <host> -> envoy","Changes":[{"Action":"UPSERT","ResourceRecordSet":{
    "Name":"<host>","Type":"A","AliasTarget":{"HostedZoneId":"<alb-zone-id>",
    "DNSName":"dualstack.<envoy-alb-dns>","EvaluateTargetHealth":true}}}]}
  ```
  `aws route53 change-resource-record-sets --profile <aws-profile> --hosted-zone-id <zone> --change-batch file://change.json`
  A CNAME → alias A change for the same name is a DELETE of the CNAME + CREATE of the A in one batch:
  show both, and say it is a delete.
- Internal Gateway hosts: the same in the **private** hosted zone (or an internal name).

Gate (non-prod): "Apply this DNS change?" - only then run it, and only with the user's credentials
already in the session. Prod: stop after handing over the commands.

## Phase 5 - After the cutover → validator `post`

Right after the change and again after ~1h and ~24h:
- DNS / edge path now ends at Envoy: the host appears in the Envoy proxy access logs; nginx logs for
  the host drop to zero (ALB keep-alive can keep a trickle on nginx for minutes - that is fine).
- `compare.sh -a dns -b <Envoy ALB>` = OK.
- Error rates from the Envoy access logs (5xx count / total, `response_flags` like `UF`, `UT`, `NR`).
- Client IP in the access log is the real client (not a Cloudflare or ALB address).
Report, and give the rollback (the exact previous record) once more.

## Phase 6 - Retire the Ingress (after 1-7 days stable)

Gate: "Remove the nginx Ingress for <host>?" Then one PR in the chart: `ingress.enabled: false`
(or remove that host's entry), nothing else. The `envoyRoute` block does not read the `ingress`
values, so the route is unaffected - prove it: the `templates/envoy-route.yaml` render is identical
before and after. After merge: Ingress gone, compare.sh via DNS still OK.

## Output

At each gate: a short table (host | step | result | evidence) and the single question for the gate.
At the end: PR URLs, the DNS change made or handed over (old → new), and what is left (Ingress retirement date).
