#!/usr/bin/env bash
# Deterministic contract checks for the Jenkins host-network helper (P3.8).
# No Docker daemon is needed: the Jenkinsfile is inspected as the source of the
# flags, environment and heredocs the release job actually runs.
set -euo pipefail

cd "$(dirname "$0")/../.."

fail() {
    printf 'host-network-helper: FAIL: %s\n' "$*" >&2
    exit 1
}

has() {
    local file=$1 needle=$2 label=$3
    grep -Fq -- "$needle" "$file" || fail "$label: $needle"
}

hasnt() {
    local file=$1 needle=$2 label=$3
    if grep -Fq -- "$needle" "$file"; then
        fail "$label: $needle"
    fi
}

has_text() {
    local text=$1 needle=$2 label=$3
    grep -Fq -- "$needle" <<<"$text" || fail "$label: $needle"
}

# One named helper, created with the host's socket, repository, Docker config
# and group, and reused by every host-dependent stage.
for needle in \
    'HOST_HELPER = "ctt-release-${env.BUILD_NUMBER}"' \
    'docker run -d --name "$HOST_HELPER" --network host' \
    '--user 1000:1000 --group-add "$socket_gid"' \
    '--volumes-from jenkins-blueocean' \
    '-v /var/run/docker.sock:/var/run/docker.sock' \
    '-e HOME=/var/jenkins_home' \
    '-e DOCKER_CONFIG=/var/jenkins_home/.docker' \
    '-e REPO_DIR=/repository/ctt-server' \
    '--entrypoint bash myjenkins-blueocean:latest' \
    'for tool in bash timeout curl docker; do' \
    'timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2"' \
    'docker info >/dev/null' \
    'docker exec -i "$HOST_HELPER" bash -s <<' \
    'build/jenkins/image-ref deploy/prod/prod.env' \
    'deploy/edge/Caddyfile' \
    'deploy/secrets/run/$name' \
    'deploy/prod/edge-upstream/active.caddy' \
    'docker ps -q -f "name=ctt-prod-app-$colour"' \
    'docker inspect --format' \
    '*@sha256:*) ;;' \
    'unknown) set -- --first-release "$@"' \
    './deploy/prod/release.sh "$@"'
do
    has Jenkinsfile "$needle" 'the helper contract is incomplete'
done

invocations=$(grep -Fc 'docker exec -i "$HOST_HELPER" bash -s <<' Jenkinsfile)
[ "$invocations" -eq 3 ] || fail "expected three helper invocations, got $invocations"
heredocs=$(grep -Fc "<<'HOST_HELPER_SCRIPT'" Jenkinsfile)
[ "$heredocs" -eq 3 ] || fail "expected three quoted heredocs, got $heredocs"

# withEnv stays on the agent; the helper carries the loopback endpoints itself.
for endpoint in \
    '-e DEPLOY_HOST=127.0.0.1' \
    '-e CTT_PROMETHEUS_URL=http://127.0.0.1:9090' \
    '-e CTT_EDGE_URL=http://127.0.0.1:18080' \
    '-e CTT_EDGE_ADMIN_URL=http://127.0.0.1:2019' \
    '-e CTT_APP_HOST=127.0.0.1' \
    '-e OBSERVE_SECONDS="${OBSERVE_SECONDS:-300}"' \
    '-e SECRET_GID=1000'
do
    has Jenkinsfile "$endpoint" 'loopback env is not forwarded into the helper'
done
hasnt Jenkinsfile 'withEnv(' 'withEnv must not be used for docker run env'
hasnt Jenkinsfile 'python3 -c "import socket' 'the helper must not rely on python3'
hasnt Jenkinsfile 'docker run --rm' '--rm cannot clean up an aborted helper'

post_block=$(awk '/^    post \{/ { flag = 1 } flag' Jenkinsfile)
has_text "$post_block" 'always {' 'post always is missing'
has_text "$post_block" 'docker rm -f "$HOST_HELPER"' 'post always does not remove the helper'

# Host processes and helper endpoints stay on loopback; docs must not ask a
# bridge-agent trigger for a LAN address.
has deploy/prod/stack.env 'DB_HOST=127.0.0.1' 'DB_HOST moved off loopback'
has deploy/prod/stack.env 'REDIS_HOST=127.0.0.1' 'REDIS_HOST moved off loopback'
has docs/ops-runbook.md 'DEPLOY_HOST=127.0.0.1' 'the runbook lost the loopback contract'
has docs/ops-runbook.md '--network' 'the runbook lost the helper explanation'
has docs/ops-runbook.md 'do not pass a LAN address' 'the runbook still suggests a LAN address'
hasnt docs/ops-runbook.md 'Pass `DEPLOY_HOST=<host-reachable address>` when starting the build' \
    'the old LAN instruction is still present'
hasnt docs/ops-runbook.md 'DEPLOY_HOST=192.168' 'a LAN address is still documented'

# Syntax-check the actual bash bodies fed through the quoted heredocs, and
# confirm the agent-only read-only Docker calls stayed out of them.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk -v dir="$tmp" '
    index($0, "docker exec -i") && index($0, "HOST_HELPER_SCRIPT") {
        n++
        file = sprintf("%s/helper-%d.sh", dir, n)
        in_helper = 1
        next
    }
    in_helper && $0 == "HOST_HELPER_SCRIPT" {
        in_helper = 0
        close(file)
        next
    }
    in_helper { print > file }
' Jenkinsfile

first_body=$(find "$tmp" -maxdepth 1 -type f -name 'helper-1.sh' | head -1)
if grep -Fq 'build/jenkins/image-ref' "$first_body"; then
    fail "the Data plane helper must not require image-ref before Verify image"
fi

report_body=$(find "$tmp" -maxdepth 1 -type f -name 'helper-3.sh' | head -1)
has "$report_body" 'running="$(./deploy/prod/switch-colour.sh)" || {' \
    'the Report helper must propagate switch-colour failure'

bodies=$(find "$tmp" -maxdepth 1 -type f -name 'helper-*.sh' | wc -l | tr -d ' ')
[ "$bodies" -eq 3 ] || fail "expected three helper bodies, extracted $bodies"
for body in "$tmp"/helper-*.sh; do
    bash -n "$body" || fail "helper body has a syntax error: $body"
    if grep -Fq 'python3' "$body"; then
        fail "python3 must not be needed inside the helper: $body"
    fi
    if grep -Fq 'docker ps -q' "$body" || grep -Fq 'docker inspect --format' "$body"; then
        fail "read-only Docker facts must stay on the agent: $body"
    fi
done
[ "$(grep -Fl 'release.sh "$@"' "$tmp"/helper-*.sh | wc -l | tr -d ' ')" -eq 1 ] \
    || fail 'release.sh must run in exactly one helper body'
[ "$(grep -Fl 'switch-colour.sh' "$tmp"/helper-*.sh | wc -l | tr -d ' ')" -eq 2 ] \
    || fail 'switch-colour.sh must run in both Deploy and Report helper bodies'

echo 'host-network-helper: PASS'
