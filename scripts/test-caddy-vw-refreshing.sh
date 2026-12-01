#!/usr/bin/env bash
# Tests the Caddyfile's Vector Weather "being refreshed" fallback (vw_upstream_hold, vw_refreshing,
# vw_proxy) against the pinned Caddy image, in throwaway containers on a throwaway network:
# - caddy validate on the real Caddyfile;
# - frontend down: requests are held ~20 s, then /api/* → 503 {"status":"refreshing"} + Retry-After,
#   pages → the reload page, both with the site's security headers;
# - frontend back within the hold: the held request succeeds;
# - nginx's own text/html 502 → the fallback; the backend's own JSON 503 passes through untouched;
# - the old hosts: /api/* gets the fallback, everything else still redirects;
# - another site on this Caddy (API_DOMAIN) is unchanged.
# Needs docker. Exits non-zero on any failure.
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=$(sed -n 's/^ *image: \(caddy:[^ ]*\).*/\1/p' "$HERE/infrastructure/docker-compose.yml" | head -1)
[ -n "$IMAGE" ] || { echo "FAIL no caddy image in infrastructure/docker-compose.yml"; exit 1; }
PY=python:3.12-alpine
NET=vwref-$$
W=$(mktemp -d)
failures=0
cleanup() { docker rm -f "$NET-caddy" "$NET-up" >/dev/null 2>&1; docker network rm "$NET" >/dev/null 2>&1; rm -rf "$W"; }
trap cleanup EXIT
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }
ENVS=(-e API_DOMAIN=api.example.test -e ANCHOR_DOMAIN=old.example.test -e CADDY_EMAIL=ci@example.invalid)

echo "caddy image: $IMAGE"
check "caddy validate (the real Caddyfile)" \
  "docker run --rm -v '$HERE/infrastructure/caddy':/etc/caddy:ro ${ENVS[*]} '$IMAGE' caddy validate --config /etc/caddy/Caddyfile >'$W/validate.log' 2>&1 || { cat '$W/validate.log'; false; }"

# The same folder, with Caddy's own local CA instead of Let's Encrypt (no other change).
cp -R "$HERE/infrastructure/caddy" "$W/caddy"
awk 'NR==1 && $0=="{" {print; print "  local_certs"; next} {print}' "$HERE/infrastructure/caddy/Caddyfile" >"$W/caddy/Caddyfile"
chmod -R a+rX "$W/caddy"

# A stand-in for anchor-weather-frontend: nginx's HTML 502, the backend's JSON 503, otherwise 200.
cat >"$W/up.py" <<'PYEOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith('/api/html502'):
            code, ctype, body = 502, 'text/html', b'<html><body>502 Bad Gateway</body></html>'
        elif self.path.startswith('/api/json503'):
            code, ctype, body = 503, 'application/json', b'{"detail":"Wind field is temporarily unavailable."}'
        else:
            code, ctype, body = 200, 'text/plain', b'app ok'
        self.send_response(code); self.send_header('Content-Type', ctype); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
HTTPServer(('0.0.0.0', 80), H).serve_forever()
PYEOF
chmod a+r "$W/up.py"
up_start() { docker run -d --name "$NET-up" --network "$NET" --network-alias anchor-weather-frontend \
  -v "$W/up.py":/up.py:ro "$PY" python -I /up.py >/dev/null; }

docker network create "$NET" >/dev/null
docker run -d --name "$NET-caddy" --network "$NET" -p 127.0.0.1::443 -v "$W/caddy":/etc/caddy:ro "${ENVS[@]}" "$IMAGE" >/dev/null
PORT=
for _ in $(seq 1 20); do PORT=$(docker port "$NET-caddy" 443/tcp 2>/dev/null | head -1 | sed -n 's/^127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p'); [ -n "$PORT" ] && break; sleep 1; done
# Never let curl fall through to the real hosts: without a port, stop here.
[ -n "$PORT" ] || { echo "FAIL the test Caddy has no published port"; docker logs "$NET-caddy" 2>&1 | tail -20; exit 1; }
get() {  # get <host> <path> [curl args...]: prints "<code> <seconds>", headers in $W/h, body in $W/b
  local host=$1 path=$2; shift 2
  curl -sk --max-time 60 --noproxy '*' --connect-to "$host:443:127.0.0.1:$PORT" -D "$W/h" -o "$W/b" -w '%{http_code} %{time_total}' "$@" "https://$host$path"
}
for _ in $(seq 1 30); do [ "$(get vectorweather.ca /x | cut -d' ' -f1)" != 000 ] && break; sleep 1; done

# 1. the frontend down for good: held, then the fallback
r=$(get vectorweather.ca /api/forecast); code=${r% *}; secs=${r#* }
check "down: /api/* is 503 (got $code)" "[ '$code' = 503 ]"
check "down: /api/* held about 20 s first (${secs}s)" "awk -v s='$secs' 'BEGIN{exit !(s>=18 && s<40)}'"
check "down: /api/* body is {\"status\":\"refreshing\"}" "[ \"\$(cat '$W/b')\" = '{\"status\":\"refreshing\"}' ]"
check "down: /api/* is application/json" "grep -qi '^content-type: application/json' '$W/h'"
check "down: Retry-After: 10" "grep -qi '^retry-after: 10' '$W/h'"
check "down: the site's HSTS header is kept" "grep -qi '^strict-transport-security: max-age=63072000' '$W/h'"
check "down: not cached" "grep -qi '^cache-control: no-store' '$W/h'"
r=$(get vectorweather.ca /some/page); code=${r% *}
check "down: a page is 503 (got $code)" "[ '$code' = 503 ]"
check "down: the page has Morgane's wording" "grep -q 'Vector Weather Service is being refreshed — reconnecting…' '$W/b'"
check "down: the page reloads every 15 s" "grep -q '<meta http-equiv=\"refresh\" content=\"15\">' '$W/b'"
check "down: the page is text/html" "grep -qi '^content-type: text/html' '$W/h'"
check "down: X-Frame-Options kept on the page" "grep -qi '^x-frame-options: DENY' '$W/h'"
for f in /assets/index-abc123.js /assets/index-abc123.css /sw.js; do
  r=$(get vectorweather.ca "$f"); code=${r% *}
  check "down: app file $f is a bare 503 (got $code)" "[ '$code' = 503 ] && [ ! -s '$W/b' ]"
  check "down: app file $f not cached, Retry-After: 10" "grep -qi '^cache-control: no-store' '$W/h' && grep -qi '^retry-after: 10' '$W/h'"
done
r=$(get vectorweather.ca /api/tiles/style.json.map); code=${r% *}
check "down: /api/* wins over the file-extension match (got $code)" "[ '$code' = 503 ] && [ \"\$(cat '$W/b')\" = '{\"status\":\"refreshing\"}' ]"
r=$(get old.example.test /api/forecast); code=${r% *}
check "down: old host /api/* is the JSON fallback (got $code)" "[ '$code' = 503 ] && grep -q refreshing '$W/b'"
r=$(get old.example.test /page); code=${r% *}
check "down: old host pages still redirect (got $code)" "[ '$code' = 302 ] && grep -qi '^location: https://vectorweather.ca/page' '$W/h'"
r=$(get api.example.test /nothing-here); code=${r% *}
check "other site unchanged: API_DOMAIN's own 404 (got $code)" "[ '$code' = 404 ] && grep -q 'private API endpoint' '$W/b'"
r=$(get api.example.test /health); code=${r% *}
check "other site unchanged: its dead upstream is a plain 502, no fallback (got $code)" "[ '$code' = 502 ] && ! grep -q -i refresh '$W/b'"

# 2. the frontend comes back while a request is held: that request succeeds
( sleep 5; up_start ) &
r=$(get vectorweather.ca /api/forecast); code=${r% *}; wait
check "back within the hold: the held request is served (got $code)" "[ '$code' = 200 ] && [ \"\$(cat '$W/b')\" = 'app ok' ]"

# 3. up, but nginx answers for a dead backend; the backend's own errors pass through
r=$(get vectorweather.ca /api/html502); code=${r% *}
check "nginx's text/html 502 → JSON fallback (got $code)" "[ '$code' = 503 ] && [ \"\$(cat '$W/b')\" = '{\"status\":\"refreshing\"}' ]"
r=$(get vectorweather.ca /api/json503); code=${r% *}
check "the backend's own JSON 503 passes through (got $code)" "[ '$code' = 503 ] && grep -q 'Wind field is temporarily unavailable' '$W/b'"
r=$(get vectorweather.ca /ok); code=${r% *}
check "normal answers pass through (got $code)" "[ '$code' = 200 ] && [ \"\$(cat '$W/b')\" = 'app ok' ]"

[ "$failures" -eq 0 ] && echo "all passed" || { echo "$failures failed"; docker logs "$NET-caddy" 2>&1 | tail -20; }
exit "$failures"
