#!/usr/bin/env bash
# Verify the vhost HSTS policy: every response nginx generates itself carries the
# header, and a proxied API response keeps exactly the application's one header.
#
# The vhost is rendered with a throwaway self-signed certificate and a stub
# upstream, then driven through a local nginx container. Nothing on the host is
# installed, reloaded or mutated.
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
sed \
    -e 's#/etc/letsencrypt/live/ctt\.example\.com/fullchain\.pem#/certs/cert.pem#' \
    -e 's#/etc/letsencrypt/live/ctt\.example\.com/privkey\.pem#/certs/key.pem#' \
    -e 's/ctt\.example\.com/ctt.test/g' \
    -e 's/127\.0\.0\.1:18080/upstream:18080/' \
    "$config" >"$work/ctt-server.conf"

cat >"$work/nginx.conf" <<'EOF'
events {}
http {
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
    "$nginx_image" nginx -t >/dev/null 2>"$work/nginx-test.err" ||
    fail "rendered config failed nginx -t: $(tr '\n' ' ' <"$work/nginx-test.err")"

docker run -d --name "$nginx_container" --network "$network" \
    -p 127.0.0.1::80 -p 127.0.0.1::443 \
    -v "$work/nginx.conf:/etc/nginx/nginx.conf:ro" \
    -v "$work/ctt-server.conf:/etc/nginx/conf.d/ctt-server.conf:ro" \
    -v "$work:/certs:ro" "$nginx_image" >/dev/null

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

assert_status_and_hsts() {
    local url=$1 expected=$2 response status
    response=$(curl -sk --max-time 10 -D - -o /dev/null "$url") ||
        fail "request failed: $url"
    status=$(printf '%s\n' "$response" | head -1 | awk '{print $2}')
    [ "$status" = "$expected" ] || fail "$url expected $expected, got $status"
    printf '%s\n' "$response" | grep -qi "^$hsts" ||
        fail "$url ($status) is missing the vhost HSTS header"
}

assert_status_and_hsts "$base_http/" 301
assert_status_and_hsts "$base_https/ctt-server" 301
assert_status_and_hsts "$base_https/" 404

proxied=$(curl -sk --max-time 10 -D - -o /dev/null \
    "$base_https/ctt-server/api/v1/config/public") || fail 'proxied request failed'
status=$(printf '%s\n' "$proxied" | head -1 | awk '{print $2}')
[ "$status" = 200 ] || fail "proxied request expected 200, got $status"
count=$(printf '%s\n' "$proxied" | grep -ci '^Strict-Transport-Security:')
[ "$count" = 1 ] || fail "proxied response carried $count HSTS headers, expected exactly 1"

docker stop "$upstream_container" >/dev/null
assert_status_and_hsts "$base_https/ctt-server/api/v1/config/public" 503

printf 'edge-nginx-hsts: PASS\n'
