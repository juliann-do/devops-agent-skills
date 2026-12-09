#!/usr/bin/env bash
# Move Cloudflare CNAMEs from one target to another (nginx LB -> Envoy ALB), with a JSONL backup for rollback.
# Usage: cf-cutover.sh -o <old target> -n <new target> [-f hosts-file] [-b backup.jsonl] [-y] [host ...]
#        cf-cutover.sh -r <backup.jsonl> [-y]          (rollback: restore content/proxied/ttl from the backup)
#   Dry run unless -y. Only a single CNAME whose content is <old target> is changed; anything else is skipped.
#   Needs CF_API_TOKEN (Zone:DNS:Edit on the zones). Proxied and TTL are kept (only content is patched).
set -uo pipefail

api=${CF_API:-https://api.cloudflare.com/client/v4}
old="" new="" file="" backup="" restore="" apply=0
while getopts "o:n:f:b:r:y" opt; do
  case $opt in
    o) old=$OPTARG ;; n) new=$OPTARG ;; f) file=$OPTARG ;; b) backup=$OPTARG ;; r) restore=$OPTARG ;; y) apply=1 ;;
    *) sed -n 2,6p "$0"; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
args=()  # getopts stops at the first host; still accept -y after hosts, reject other flags there
for a in "$@"; do
  case $a in -y) apply=1 ;; -*) echo "flag $a must come before the hosts" >&2; exit 2 ;; *) args+=("$a") ;; esac
done
set -- ${args[@]+"${args[@]}"}
[ -n "${CF_API_TOKEN:-}" ] || { echo "CF_API_TOKEN is not set" >&2; exit 2; }

cf() { # <method> <path> [json body]
  curl -sS -m 30 -X "$1" -H "Authorization: Bearer $CF_API_TOKEN" -H "Content-Type: application/json" \
    ${3:+--data "$3"} "$api$2"
}
norm() { echo "$1" | tr 'A-Z' 'a-z' | sed 's/\.$//'; }
mode() { [ $apply = 1 ] && echo APPLY || echo DRY-RUN; }

patch() { # <zone id> <record id> <json body> -> 0 if Cloudflare says success
  local out; out=$(cf PATCH "/zones/$1/dns_records/$2" "$3")
  [ "$(echo "$out" | jq -r '.success' 2>/dev/null)" = true ] || { echo "    error: $(echo "$out" | jq -c '.errors' 2>/dev/null || echo "$out")"; return 1; }
}

rc=0
if [ -n "$restore" ]; then
  [ -f "$restore" ] || { echo "no backup file $restore" >&2; exit 2; }
  echo "Rollback from $restore ($(mode))"
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    zid=$(echo "$rec" | jq -r .zone_id); rid=$(echo "$rec" | jq -r .id); name=$(echo "$rec" | jq -r .name)
    body=$(echo "$rec" | jq -c '{content, proxied, ttl}')
    cur=$(cf GET "/zones/$zid/dns_records/$rid" | jq -r '.result.content // "?"')
    echo "  $name: $cur -> $(echo "$rec" | jq -r .content)"
    if [ $apply = 1 ]; then patch "$zid" "$rid" "$body" && echo "    restored" || rc=1; fi
  done < "$restore"
  exit $rc
fi

[ -n "$old" ] && [ -n "$new" ] || { sed -n 2,6p "$0"; exit 2; }
hosts=("$@")
if [ -n "$file" ]; then while IFS= read -r h; do h=${h%%#*}; h=$(echo $h); [ -n "$h" ] && hosts+=("$h"); done < "$file"; fi
[ ${#hosts[@]} -gt 0 ] || { echo "no hosts given" >&2; exit 2; }
backup=${backup:-./cf-backup-$(date +%Y%m%d-%H%M%S).jsonl}
old=$(norm "$old"); new=$(norm "$new")
zcache=$(mktemp -d); trap 'rm -rf "$zcache"' EXIT

zone_id() { # <host> -> zone id of the closest zone the token can see (the host itself first, for apex records)
  local d=$1
  while [ "${d#*.}" != "$d" ]; do
    [ -f "$zcache/$d" ] || cf GET "/zones?name=$d" | jq -r '.result[0].id // empty' > "$zcache/$d"
    [ -s "$zcache/$d" ] && { cat "$zcache/$d"; return; }
    d=${d#*.}
  done
}

echo "$(mode): $old -> $new  (backup: $backup)"
changed=0 skipped=0
for h in "${hosts[@]}"; do
  h=$(norm "$h"); zid=$(zone_id "$h")
  [ -n "$zid" ] || { echo "  SKIP $h: no Cloudflare zone visible to the token"; skipped=$((skipped+1)); rc=1; continue; }
  # CNAMEs only: an apex also holds MX/TXT records, which are never touched
  recs=$(cf GET "/zones/$zid/dns_records?name=$h&type=CNAME&per_page=100")
  [ "$(echo "$recs" | jq -r .success)" = true ] || { echo "  SKIP $h: API error $(echo "$recs" | jq -c .errors)"; skipped=$((skipped+1)); rc=1; continue; }
  n=$(echo "$recs" | jq '.result | length')
  rec=$(echo "$recs" | jq -c --arg z "$zid" '.result[0] + {zone_id: $z}')
  typ=$(echo "$rec" | jq -r .type); cur=$(norm "$(echo "$rec" | jq -r .content)"); px=$(echo "$rec" | jq -r .proxied)
  if [ "$n" != 1 ] || [ "$typ" != CNAME ]; then
    echo "  SKIP $h: expected 1 CNAME, found $n record(s) ($(echo "$recs" | jq -r '[.result[].type] | join(",")'))"; skipped=$((skipped+1)); rc=1; continue
  fi
  if [ "$cur" = "$new" ]; then echo "  OK   $h: already on $new"; continue; fi
  if [ "$cur" != "$old" ]; then echo "  SKIP $h: points to $cur, not $old"; skipped=$((skipped+1)); rc=1; continue; fi
  echo "  MOVE $h (proxied=$px): $cur -> $new"
  if [ $apply = 1 ]; then
    echo "$rec" >> "$backup"
    patch "$zid" "$(echo "$rec" | jq -r .id)" "$(jq -nc --arg c "$new" '{content: $c}')" && changed=$((changed+1)) || rc=1
  fi
done
echo "changed=$changed skipped=$skipped$([ $apply = 1 ] || echo ' (dry run, nothing changed)')"
[ -s "$backup" ] && echo "rollback: $0 -r $backup -y"  # backup is written only when applying
exit $rc
