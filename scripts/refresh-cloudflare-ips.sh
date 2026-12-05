#!/usr/bin/env bash
# Regenerates the nginx real-IP trust list from Cloudflare's published ranges.
# Installed as /usr/local/sbin/prebid-refresh-cf-ips and run weekly by a systemd timer.
#
# Usage: refresh-cloudflare-ips.sh [--snapshot FILE] [--out FILE] [--no-reload] [--print]
#   --snapshot FILE  offline fallback list, used when the download fails
#   --out FILE       default /etc/nginx/conf.d/00-cloudflare-realip.conf
#   --print          print the ranges that would be used and exit (no write)
set -Eeuo pipefail

OUT=/etc/nginx/conf.d/00-cloudflare-realip.conf
SNAPSHOT=/usr/local/share/prebid/cloudflare-ips.txt
RELOAD=1
PRINT=0
URLS=(https://www.cloudflare.com/ips-v4 https://www.cloudflare.com/ips-v6)

while [ $# -gt 0 ]; do
  case "$1" in
    --snapshot) SNAPSHOT="${2:?}"; shift 2 ;;
    --out) OUT="${2:?}"; shift 2 ;;
    --no-reload) RELOAD=0; shift ;;
    --print) PRINT=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

valid_cidr() {
  local c="$1"
  [[ "$c" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || [[ "$c" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ ]]
}

collect() { # prints validated ranges from stdin
  local line
  while IFS= read -r line; do
    line="${line%%#*}"; line="${line//[[:space:]]/}"
    [ -z "$line" ] && continue
    valid_cidr "$line" || { echo "ignoring invalid range: $line" >&2; continue; }
    echo "$line"
  done
}

ranges=""
fetched=1
for u in "${URLS[@]}"; do
  if body="$(curl -fsS --max-time 15 --retry 2 "$u" 2>/dev/null)"; then
    ranges+="$(printf '%s\n' "$body" | collect)"$'\n'
  else
    fetched=0
  fi
done
if [ "$fetched" -eq 0 ]; then
  echo "download failed, falling back to $SNAPSHOT" >&2
  [ -r "$SNAPSHOT" ] || { echo "no snapshot at $SNAPSHOT" >&2; exit 1; }
  ranges="$(collect < "$SNAPSHOT")"
fi
ranges="$(printf '%s\n' "$ranges" | sed '/^$/d' | sort -u)"

n4=$(printf '%s\n' "$ranges" | grep -c '\.' || true)
n6=$(printf '%s\n' "$ranges" | grep -c ':' || true)
# Refuse to trust a suspiciously small list (a bad response must never loosen or empty the trust list).
if [ "$n4" -lt 5 ] || [ "$n6" -lt 3 ]; then
  echo "refusing to write: got $n4 IPv4 and $n6 IPv6 ranges" >&2
  exit 1
fi

if [ "$PRINT" -eq 1 ]; then printf '%s\n' "$ranges"; exit 0; fi

tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
{
  echo "# Managed by prebid setup (refresh-cloudflare-ips.sh) on $(date -u +%FT%TZ). Do not edit."
  echo "# Only connections from these ranges may set the client IP via CF-Connecting-IP."
  printf 'set_real_ip_from %s;\n' $ranges
  echo "real_ip_header CF-Connecting-IP;"
  echo "real_ip_recursive off;"
} > "$tmp"

# Compare ignoring the timestamp line.
if [ -f "$OUT" ] && diff -q <(tail -n +2 "$tmp") <(tail -n +2 "$OUT") >/dev/null; then
  echo "cloudflare ranges unchanged ($n4 v4, $n6 v6)"
  exit 0
fi

backup=""
if [ -f "$OUT" ]; then backup="$(mktemp)"; cp -a "$OUT" "$backup"; fi
install -D -m 0644 "$tmp" "$OUT"

if [ "$RELOAD" -eq 1 ] && command -v nginx >/dev/null 2>&1; then
  if nginx -t >/dev/null 2>&1; then
    systemctl reload nginx 2>/dev/null || true
  else
    echo "nginx -t failed, restoring previous list" >&2
    if [ -n "$backup" ]; then cp -a "$backup" "$OUT"; else rm -f "$OUT"; fi
    rm -f "$backup"
    exit 1
  fi
fi
rm -f "$backup"
echo "cloudflare ranges updated ($n4 v4, $n6 v6)"
