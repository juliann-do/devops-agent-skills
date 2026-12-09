#!/usr/bin/env bash
# Compare one host served by two origins (nginx vs Envoy) path by path; read-only (GET/HEAD/OPTIONS only).
# Usage: compare.sh -H <host> -a <origin> -b <origin> [-o <Origin header>] [-x <header>]... [path ...]
#   origin = "dns" (normal resolution, e.g. through Cloudflare) or a load balancer DNS name / IP
#   (the request is pinned to it with --connect-to, so TLS/SNI and the Host header stay <host>).
# Exit 1 if status, redirect target or any compared header differs.
set -uo pipefail

host="" a="dns" b="" origin="" extra=()
while getopts "H:a:b:o:x:" opt; do
  case $opt in
    H) host=$OPTARG ;; a) a=$OPTARG ;; b) b=$OPTARG ;; o) origin=$OPTARG ;; x) extra+=("$OPTARG") ;;
    *) sed -n 2,6p "$0"; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ -n "$host" ] && [ -n "$b" ] || { sed -n 2,6p "$0"; exit 2; }
paths=("$@"); [ ${#paths[@]} -gt 0 ] || paths=(/)

# Headers whose value must match on both sides (lower-case)
cmp_headers=(location content-type strict-transport-security x-frame-options content-security-policy
  access-control-allow-origin access-control-allow-methods access-control-allow-credentials www-authenticate)

fetch() { # <origin> <method> <path> -> prints "status|size|sha|time" then headers
  local o=$1 m=$2 p=$3 pin=() hdr=()
  [ "$o" != dns ] && pin=(--connect-to "$host:443:$o:443" --connect-to "$host:80:$o:80")
  [ -n "$origin" ] && hdr+=(-H "Origin: $origin")
  [ "$m" = OPTIONS ] && hdr+=(-H "Access-Control-Request-Method: GET")
  for h in ${extra[@]+"${extra[@]}"}; do hdr+=(-H "$h"); done
  local tmp; tmp=$(mktemp -d)
  curl -sS -k -X "$m" -m 20 ${pin[@]+"${pin[@]}"} ${hdr[@]+"${hdr[@]}"} -D "$tmp/h" -o "$tmp/b" \
    -w '%{http_code}|%{size_download}|%{time_total}' "https://$host$p" > "$tmp/w" 2>"$tmp/e" || echo "000|0|0" > "$tmp/w"
  IFS='|' read -r code size t < "$tmp/w"
  echo "$code|$size|$(shasum -a 256 "$tmp/b" 2>/dev/null | cut -c1-12)|$t"
  tr -d '\r' < "$tmp/h" | awk -F': ' 'NR>1 && NF>1 {print tolower($1)": "$2}'
  rm -rf "$tmp"
}

rc=0
echo "A = $a"; echo "B = $b"
printf '%-32s %-7s %-22s %-22s %s\n' PATH METHOD A B RESULT
for p in "${paths[@]}"; do
  [[ $p == /* ]] || p="/$p"
  for m in GET ${origin:+OPTIONS}; do
    ra=$(fetch "$a" "$m" "$p"); rb=$(fetch "$b" "$m" "$p")
    IFS='|' read -r ca sa ha ta <<< "$(head -1 <<< "$ra")"
    IFS='|' read -r cb sb hb tb <<< "$(head -1 <<< "$rb")"
    diffs=()
    [ "$ca" = "$cb" ] || diffs+=("status")
    [ "$ca" != 000 ] && [ "$cb" != 000 ] || diffs+=("request failed (000)")
    for h in "${cmp_headers[@]}"; do
      va=$(grep -m1 "^$h: " <<< "$ra" | cut -d' ' -f2-); vb=$(grep -m1 "^$h: " <<< "$rb" | cut -d' ' -f2-)
      [ "$va" = "$vb" ] || diffs+=("$h[${va:-none} vs ${vb:-none}]")
    done
    note=""; [ "$ha" = "$hb" ] || note=" (body differs: ${sa}B vs ${sb}B)"
    if [ ${#diffs[@]} -eq 0 ]; then res="OK$note"; else res="DIFF: ${diffs[*]}$note"; rc=1; fi
    printf '%-32s %-7s %-22s %-22s %s\n' "$p" "$m" "$ca ${sa}B ${ta}s" "$cb ${sb}B ${tb}s" "$res"
  done
done
exit $rc
