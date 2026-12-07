#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/stack.env" <<'EOF'
CTT_COMPOSE_FILES="-f docker-compose.yaml"
CTT_EDGE_CONTAINER=ctt-test-edge
CTT_EDGE_PUBLIC_PORT=18080
CTT_EDGE_ADMIN=127.0.0.1:2019
CTT_UPSTREAM_DIR=/tmp/ctt-test-upstream
CTT_PROMETHEUS_URL=http://127.0.0.1:9090
CTT_PROBE_JOB=blackbox-public
CTT_BLUE_PORT=8090
CTT_GREEN_PORT=8093
CTT_BLUE_MANAGEMENT=8081
CTT_GREEN_MANAGEMENT=8082
EOF

actual=$(CTT_STACK_FILE="$tmp/stack.env" \
    CTT_PROMETHEUS_URL=http://192.168.5.178:9090 \
    bash -c 'source deploy/lib/load-stack.sh; printf "%s" "$CTT_PROMETHEUS_URL"')
if [ "$actual" != "http://192.168.5.178:9090" ]; then
  echo "load-stack dropped the caller's Prometheus override: $actual" >&2
  exit 1
fi

grep -q 'CTT_EDGE_URL' deploy/lib/release.sh
grep -q 'CTT_APP_HOST' deploy/lib/release.sh
grep -q 'CTT_EDGE_ADMIN_URL' deploy/lib/switch-colour.sh
grep -q 'if ! "$(dirname "$0")/switch-colour.sh" "$current"' deploy/lib/release.sh
grep -q 'DEPLOY_HOST' Jenkinsfile
grep -q 'ctt-server-prod' docs/ops-runbook.md

echo 'deploy-address-overrides: PASS'
