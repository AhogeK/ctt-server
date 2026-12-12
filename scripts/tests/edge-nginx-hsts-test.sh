#!/usr/bin/env bash
# Verify the vhost routing, cache and HSTS policy: the SPA is served from / with
# a no-cache entry point and immutable hashed assets, unknown paths fall back to
# index.html instead of the API, every response nginx generates itself carries
# the header, and a proxied API response keeps exactly the application's one.
#
# The vhost is rendered with a throwaway self-signed certificate, a fixture
# frontend and a stub upstream, then driven through a local nginx container.
# Nothing on the host is installed, reloaded or mutated.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

config=deploy/edge/nginx/ctt-server.conf
nginx_image=${NGINX_IMAGE:-nginx:1.27-alpine}
hsts='Strict-Transport-Security: max-age=31536000; includeSubDomains'

fail() {
    printf 'edge-nginx-hsts: FAIL %s\n' "$1" >&2
    exit 1
}

grep -q 'add_header Strict-Transport-Security' "$config" ||
    fail "the vhost never states the HSTS policy"

proxied_block=$(sed -n '/location \/ctt-server\/ {/,/^    }/p' "$config")
if printf '%s\n' "$proxied_block" | grep -q 'add_header Strict-Transport-Security'; then
    fail 'the proxied API location would duplicate the application HSTS header'
fi

if ! command -v docker >/dev/null 2>&1; then
    printf 'edge-nginx-hsts: SKIP docker unavailable (static assertions passed)\n'
    exit 0
fi
if ! docker image inspect "$nginx_image" >/dev/null 2>&1; then
    printf 'edge-nginx-hsts: SKIP image %s not present (static assertions passed)\n' "$nginx_image"
    exit 0
fi

work=$(mktemp -d)
network="ctt-edge-hsts-$$"
nginx_container="ctt-edge-hsts-nginx-$$"
upstream_container="ctt-edge-hsts-upstream-$$"
cleanup() {
    docker rm -f "$nginx_container" "$upstream_container" >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=ctt.test' \
    -keyout "$work/key.pem" -out "$work/cert.pem" >/dev/null 2>&1
mkdir -p "$work/www/assets"
printf '<!doctype html><title>spa-fixture</title>\n' >"$work/www/index.html"
printf 'console.log("hashed asset")\n' >"$work/www/assets/app-abc123.js"
printf 'console.log("unhashed root file")\n' >"$work/www/theme.js"

sed \
    -e 's#/etc/letsencrypt/live/ctt\.example\.com/fullchain\.pem#/certs/cert.pem#' \
    -e 's#/etc/letsencrypt/live/ctt\.example\.com/privkey\.pem#/certs/key.pem#' \
    -e 's#/var/www/ctt\.ahogek\.com#/srv/www#' \
    -e 's/ctt\.example\.com/ctt.test/g' \
    -e 's/rate=50r\/s/rate=5r\/s/' \
    -e 's/burst=100/burst=5/' \
    -e 's/proxy_connect_timeout 5s/proxy_connect_timeout 1s/' \
    -e 's/proxy_read_timeout    30s/proxy_read_timeout    2s/' \
    -e 's/proxy_send_timeout    30s/proxy_send_timeout    2s/' \
    -e 's/127\.0\.0\.1:18080/upstream:18080/' \
    "$config" >"$work/ctt-server.conf"

cat >"$work/nginx.conf" <<'EOF'
events {}
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    include /etc/nginx/conf.d/*.conf;
}
EOF

cat >"$work/upstream.conf" <<'EOF'
events {}
http {
    server {
        listen 18080;
        location / {
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            default_type application/json;
            return 200 '{"ok":true}';
        }
        location = /ctt-server/upstream-503 {
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            default_type text/plain;
            return 503 "upstream unavailable\n";
        }
    }
}
EOF

docker network create "$network" >/dev/null
docker run -d --name "$upstream_container" --network "$network" \
    --network-alias upstream \
    -v "$work/upstream.conf:/etc/nginx/nginx.conf:ro" "$nginx_image" >/dev/null

docker run --rm --network "$network" \
    -v "$work/nginx.conf:/etc/nginx/nginx.conf:ro" \
    -v "$work/ctt-server.conf:/etc/nginx/conf.d/ctt-server.conf:ro" \
    -v "$work:/certs:ro" \
    -v "$work/www:/srv/www:ro" \
    "$nginx_image" nginx -t >/dev/null 2>"$work/nginx-test.err" ||
    fail "rendered config failed nginx -t: $(tr '\n' ' ' <"$work/nginx-test.err")"

docker run -d --name "$nginx_container" --network "$network" \
    -p 127.0.0.1::80 -p 127.0.0.1::443 \
    -v "$work/nginx.conf:/etc/nginx/nginx.conf:ro" \
    -v "$work/ctt-server.conf:/etc/nginx/conf.d/ctt-server.conf:ro" \
    -v "$work:/certs:ro" \
    -v "$work/www:/srv/www:ro" "$nginx_image" >/dev/null

http_port=$(docker port "$nginx_container" 80/tcp | head -1 | sed 's/.*://')
https_port=$(docker port "$nginx_container" 443/tcp | head -1 | sed 's/.*://')
[ -n "$http_port" ] && [ -n "$https_port" ] || fail 'could not discover the published ports'

base_http="http://127.0.0.1:$http_port"
base_https="https://127.0.0.1:$https_port"

for _ in $(seq 1 30); do
    if curl -sk --max-time 2 -o /dev/null "$base_https/"; then
        break
    fi
    sleep 0.5
done

assert_response_status_and_hsts() {
    local label=$1 expected=$2 response=$3 status count
    status=$(printf '%s\n' "$response" | head -1 | awk '{print $2}')
    [ "$status" = "$expected" ] || fail "$label expected $expected, got $status"
    count=$(printf '%s\n' "$response" | tr -d '\r' | grep -Fxi "$hsts" | wc -l | tr -d ' ')
    [ "$count" = 1 ] || fail "$label ($status) carried $count exact '$hsts' headers, expected exactly 1"
}

assert_status_and_hsts() {
    local url=$1 expected=$2 response
    response=$(curl -sk --max-time 10 -D - -o /dev/null "$url") ||
        fail "request failed: $url"
    assert_response_status_and_hsts "$url" "$expected" "$response"
}

assert_status_hsts_and_cache() {
    local url=$1 expected=$2 cache=$3 response status count cache_count
    response=$(curl -sk --max-time 10 -D - -o /dev/null "$url") ||
        fail "request failed: $url"
    status=$(printf '%s\n' "$response" | head -1 | awk '{print $2}')
    [ "$status" = "$expected" ] || fail "$url expected $expected, got $status"
    count=$(printf '%s\n' "$response" | tr -d '\r' | grep -Fxi "$hsts" | wc -l | tr -d ' ')
    [ "$count" = 1 ] || fail "$url ($status) carried $count exact '$hsts' headers, expected exactly 1"
    cache_count=$(printf '%s\n' "$response" | tr -d '\r' |
        grep -Fxi "Cache-Control: $cache" | wc -l | tr -d ' ')
    [ "$cache_count" = 1 ] ||
        fail "$url ($status) carried $cache_count exact 'Cache-Control: $cache' headers, expected exactly 1"
}

assert_body_contains() {
    local label=$1 needle=$2 url=$3 body
    body=$(curl -sk --max-time 10 "$url") || fail "request failed: $url"
    printf '%s' "$body" | grep -Fq "$needle" ||
        fail "$label body did not contain '$needle'"
}

assert_status_and_hsts "$base_http/" 301
assert_status_and_hsts "$base_https/ctt-server" 301
assert_status_hsts_and_cache "$base_https/" 200 no-cache
assert_status_hsts_and_cache "$base_https/oauth/callback" 200 no-cache
assert_status_hsts_and_cache "$base_https/assets/app-abc123.js" 200 \
    'public, max-age=31536000, immutable'
assert_status_hsts_and_cache "$base_https/theme.js" 200 no-cache
asset_type=$(curl -skI --max-time 10 "$base_https/assets/app-abc123.js" | tr -d '\r' |
    grep -i '^Content-Type:' | head -1 | cut -d' ' -f2)
[ "$asset_type" = 'application/javascript' ] ||
    fail "hashed asset was served as '$asset_type', expected 'application/javascript'"
assert_status_hsts_and_cache "$base_https/assets/missing-abc123.js" 404 no-store
assert_body_contains 'missing asset' 'asset not found' "$base_https/assets/missing-abc123.js"
assert_status_hsts_and_cache "$base_https/no/such/route" 200 no-cache
assert_body_contains 'SPA fallback' 'spa-fixture' "$base_https/no/such/route"
mv "$work/www/index.html" "$work/www/index.html.off"
# Docker Desktop propagates bind-mount changes asynchronously; wait until the
# container's view, which is what nginx reads, matches the host's.
for _ in $(seq 1 30); do
    docker exec "$nginx_container" test ! -e /srv/www/index.html && break
    sleep 0.1
done
docker exec "$nginx_container" test ! -e /srv/www/index.html ||
    fail 'fixture index.html did not disappear from the container'
assert_status_hsts_and_cache "$base_https/" 404 no-cache
assert_status_hsts_and_cache "$base_https/no/such/route" 404 no-cache
mv "$work/www/index.html.off" "$work/www/index.html"

dd if=/dev/zero of="$work/large.bin" bs=1048576 count=5 2>/dev/null
payload=$(curl -sk --max-time 20 -D - -o /dev/null -X POST \
    --data-binary @"$work/large.bin" "$base_https/ctt-server/api/v1/config/public" || true)
assert_response_status_and_hsts "oversized body" 413 "$payload"

proxied=$(curl -sk --max-time 10 -D - -o /dev/null \
    "$base_https/ctt-server/api/v1/config/public") || fail 'proxied request failed'
status=$(printf '%s\n' "$proxied" | head -1 | awk '{print $2}')
[ "$status" = 200 ] || fail "proxied request expected 200, got $status"
count=$(printf '%s\n' "$proxied" | tr -d '\r' | grep -Fxi "$hsts" | wc -l | tr -d ' ')
[ "$count" = 1 ] || fail "proxied response carried $count exact '$hsts' headers, expected exactly 1"


upstream_503=$(curl -sk --max-time 10 -D - -o /dev/null \
    "$base_https/ctt-server/upstream-503") || fail 'upstream 503 request failed'
assert_response_status_and_hsts "upstream 503" 503 "$upstream_503"

rate_response=
for _ in $(seq 1 60); do
    candidate=$(curl -sk --max-time 5 -D - -o /dev/null \
        "$base_https/ctt-server/api/v1/config/public" || true)
    candidate_status=$(printf '%s\n' "$candidate" | head -1 | awk '{print $2}')
    if [ "$candidate_status" = 429 ]; then
        rate_response=$candidate
        break
    fi
done
[ -n "$rate_response" ] || fail 'the rate limiter never answered 429'
assert_response_status_and_hsts "rate limit" 429 "$rate_response"

# The rate-limit zone is shared memory; restart the vhost so the maintenance
# assertion below is not answered by the bucket the flood just exhausted.
docker restart "$nginx_container" >/dev/null
# A restart reassigns the ephemeral host ports behind `-p 127.0.0.1::...`, so
# rediscover them before reusing the URLs.
http_port=$(docker port "$nginx_container" 80/tcp | head -1 | sed 's/.*://')
https_port=$(docker port "$nginx_container" 443/tcp | head -1 | sed 's/.*://')
[ -n "$http_port" ] && [ -n "$https_port" ] || fail 'could not rediscover the published ports'
base_http="http://127.0.0.1:$http_port"
base_https="https://127.0.0.1:$https_port"

answered=0
for _ in $(seq 1 30); do
    if curl -sk --max-time 2 -o /dev/null "$base_https/"; then
        answered=1
        break
    fi
    sleep 0.5
done
[ "$answered" = 1 ] || fail 'nginx did not answer after restart'

docker stop "$upstream_container" >/dev/null
assert_status_and_hsts "$base_https/ctt-server/api/v1/config/public" 503

printf 'edge-nginx-hsts: PASS\n'
