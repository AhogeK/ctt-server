#!/usr/bin/env bash
# Static contract test for the three stacks: the staging stack must be able to
# run beside the local stack on one host, and none of its values may quietly
# become production's.
#
# Deterministic by design: no Docker, no k6, no rendered secrets, no host
# mutation. It loads the same stack files through deploy/lib/load-stack.sh and
# reads the Compose overlays the release scripts merge, so a drifted port,
# project name, database or secret directory fails here instead of during a
# rehearsal.
set -euo pipefail
export LC_ALL=C
cd "$(git rev-parse --show-toplevel)"

fail() { printf 'staging-stack: FAIL %s\n' "$1" >&2; exit 1; }

# Load one stack exactly as the release scripts do, in a clean environment so a
# value exported by the caller cannot change what the files say. The dump is
# queried by exact name; every stack value is single-line.
load_stack() {
  local file=$1
  env -i PATH="$PATH" HOME="$HOME" LC_ALL=C CTT_STACK_FILE="$file" \
    bash -c 'cd "$1" || exit 1; . ./deploy/lib/load-stack.sh >/dev/null || exit 1; env' \
    bash "$PWD"
}

env_value() {
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n 1
}

dump_local=$(load_stack deploy/local/stack.env) || fail 'load-stack.sh rejected deploy/local/stack.env'
dump_staging=$(load_stack deploy/staging/stack.env) || fail 'load-stack.sh rejected deploy/staging/stack.env'
dump_prod=$(load_stack deploy/prod/stack.env) || fail 'load-stack.sh rejected deploy/prod/stack.env'

stack_value() {
  case "$1" in
    local) env_value "$dump_local" "$2" ;;
    staging) env_value "$dump_staging" "$2" ;;
    prod) env_value "$dump_prod" "$2" ;;
    *) fail "unknown stack: $1" ;;
  esac
}

port_of_host() { printf '%s' "${1##*:}"; }

compose_default() {
  sed -n "s/.*$1:-\([0-9][0-9]*\).*/\1/p" docker-compose.yaml | head -n 1
}

# The two Compose overlays that declare their own host-network listeners.
compose_listen_ports() {
  grep -o -- '--web.listen-address=[0-9.:]*' "$1" | sed 's/.*://'
}

# The loader is the contract every release script trusts. If it stops requiring
# the management ports, a stack that forgot one would silently inherit another
# stack's port and look healthy from inside the script.
grep -q 'CTT_BLUE_MANAGEMENT CTT_GREEN_MANAGEMENT' deploy/lib/load-stack.sh ||
  fail 'load-stack.sh no longer requires the management ports'
grep -q 'set -a' deploy/lib/load-stack.sh ||
  fail 'load-stack.sh no longer exports the stack values to Compose'

# --- Compose projects ------------------------------------------------------
# Staging and production name their projects so their volumes are namespaced.
# The local stack keeps Compose's directory-derived name: two checkouts or a
# worktree must not share volumes by inheriting a fixed name.
local_project=$(stack_value local COMPOSE_PROJECT_NAME)
staging_project=$(stack_value staging COMPOSE_PROJECT_NAME)
prod_project=$(stack_value prod COMPOSE_PROJECT_NAME)
[ -n "$staging_project" ] || fail 'the staging stack does not set COMPOSE_PROJECT_NAME'
[ -n "$prod_project" ] || fail 'the production stack does not set COMPOSE_PROJECT_NAME'
[ "$staging_project" != "$prod_project" ] ||
  fail "staging and production share Compose project $staging_project"
if [ -n "$local_project" ]; then
  [ "$local_project" != "$staging_project" ] ||
    fail "the local stack reuses the staging Compose project $local_project"
  [ "$local_project" != "$prod_project" ] ||
    fail "the local stack reuses the production Compose project $local_project"
fi
if grep -q '^name:' docker-compose.yaml docker-compose.local.yaml; then
  fail 'the local stack must keep the directory-derived Compose project name'
fi
staging_name=$(sed -n 's/^name: [$][{]COMPOSE_PROJECT_NAME:-\([^}]*\)[}]$/\1/p' deploy/staging/docker-compose.staging.yaml)
prod_name=$(sed -n 's/^name: [$][{]COMPOSE_PROJECT_NAME:-\([^}]*\)[}]$/\1/p' deploy/prod/docker-compose.prod.yaml)
[ -n "$staging_name" ] || fail 'the staging Compose overlay has no project name'
[ -n "$prod_name" ] || fail 'the production Compose overlay has no project name'
[ "$staging_name" != "$prod_name" ] ||
  fail "both Compose overlays default to project $staging_name"

# --- staging management ports ---------------------------------------------
# 8181 belongs to another service on the deployment host; staging's management
# ports stay in its own 28xxx range so a rehearsal cannot answer on that port.
[ "$(stack_value staging CTT_BLUE_MANAGEMENT)" = 28181 ] ||
  fail "staging blue management is not 28181: $(stack_value staging CTT_BLUE_MANAGEMENT)"
[ "$(stack_value staging CTT_GREEN_MANAGEMENT)" = 28182 ] ||
  fail "staging green management is not 28182: $(stack_value staging CTT_GREEN_MANAGEMENT)"
for port in 28181 28182; do
  grep -q "127.0.0.1:$port/actuator/health/readiness" deploy/staging/docker-compose.staging.yaml ||
    fail "the staging healthcheck does not use management port $port"
  grep -q "MANAGEMENT_PORT: \"$port\"" deploy/staging/docker-compose.staging.yaml ||
    fail "the staging Compose overlay does not set MANAGEMENT_PORT $port"
done
if grep -Eq 'MANAGEMENT_PORT: "(8181|8182)"|127\.0\.0\.1:818[12]' deploy/staging/docker-compose.staging.yaml; then
  fail 'the staging Compose overlay still uses the occupied 8181/8182 management ports'
fi
if grep -Eq '^(CTT_(BLUE|GREEN)_MANAGEMENT)=818[12]$' deploy/staging/stack.env; then
  fail 'the staging stack file still uses the occupied 8181/8182 management ports'
fi

# Prometheus scrapes each colour's management port and probes its readiness
# endpoint. A stale target here leaves the release window blind while every
# other check still passes.
for port in 28181 28182; do
  scrape="- targets: [\"127.0.0.1:$port\"]"
  probe="- targets: [\"http://127.0.0.1:$port/actuator/health/readiness\"]"
  grep -qF -- "$scrape" deploy/staging/prometheus.yml ||
    fail "the staging Prometheus does not scrape management port $port"
  grep -qF -- "$probe" deploy/staging/prometheus.yml ||
    fail "the staging Prometheus does not probe readiness on port $port"
done
if grep -Eq '127\.0\.0\.1:818[12]([^0-9]|$)' deploy/staging/prometheus.yml; then
  fail 'the staging Prometheus still targets the occupied 8181/8182 management ports'
fi

# The edge reads CADDY_* from its own environment; if those drift from the
# CTT_* values the stack scripts use, the edge listens somewhere else.
for stack in local staging prod; do
  [ "$(stack_value "$stack" CADDY_SITE)" = ":$(stack_value "$stack" CTT_EDGE_PUBLIC_PORT)" ] ||
    fail "$stack CADDY_SITE does not match CTT_EDGE_PUBLIC_PORT"
  [ "$(stack_value "$stack" CADDY_ADMIN)" = "$(stack_value "$stack" CTT_EDGE_ADMIN)" ] ||
    fail "$stack CADDY_ADMIN does not match CTT_EDGE_ADMIN"
done

# --- host ports ------------------------------------------------------------
# The documented profiles are bluegreen and obs. The standalone app is in its
# own profile and Grafana is deliberately outside staging's stack, so neither is
# part of this inventory.
ports_for() {
  local stack=$1 value listen prom
  prom=$(port_of_host "$(stack_value "$stack" CTT_PROMETHEUS_URL)")
  printf '%s\n' \
    "$(stack_value "$stack" CTT_EDGE_PUBLIC_PORT)" \
    "$(port_of_host "$(stack_value "$stack" CTT_EDGE_ADMIN)")" \
    "$(stack_value "$stack" CTT_BLUE_PORT)" \
    "$(stack_value "$stack" CTT_GREEN_PORT)" \
    "$(stack_value "$stack" CTT_BLUE_MANAGEMENT)" \
    "$(stack_value "$stack" CTT_GREEN_MANAGEMENT)" \
    "$prom"
  case "$stack" in
    local)
      value=$(stack_value local POSTGRES_EXTERNAL_PORT)
      printf '%s\n' "${value:-$(compose_default POSTGRES_EXTERNAL_PORT)}"
      value=$(stack_value local REDIS_EXTERNAL_PORT)
      printf '%s\n' "${value:-$(compose_default REDIS_EXTERNAL_PORT)}"
      value=$(stack_value local MAIL_SMTP_EXTERNAL_PORT)
      printf '%s\n' "${value:-$(compose_default MAIL_SMTP_EXTERNAL_PORT)}"
      value=$(stack_value local MAIL_UI_EXTERNAL_PORT)
      printf '%s\n' "${value:-$(compose_default MAIL_UI_EXTERNAL_PORT)}"
      compose_listen_ports docker-compose.local.yaml
      grep -o 'GF_SERVER_HTTP_PORT: "[0-9]*"' docker-compose.local.yaml | tr -dc '0-9'
      printf '\n'
      ;;
    staging)
      printf '%s\n' \
        "$(stack_value staging POSTGRES_EXTERNAL_PORT)" \
        "$(stack_value staging REDIS_EXTERNAL_PORT)" \
        "$(stack_value staging MAIL_SMTP_EXTERNAL_PORT)" \
        "$(stack_value staging MAIL_UI_EXTERNAL_PORT)"
      compose_listen_ports deploy/staging/docker-compose.staging.yaml
      ;;
    prod)
      printf '%s\n' \
        "$(stack_value prod DB_PORT)" \
        "$(stack_value prod REDIS_PORT)"
      ;;
  esac
}

# Every stack must answer on a number; an empty value would silently drop out
# of the collision check.
while IFS= read -r port; do
  [ -n "$port" ] || fail 'a stack port resolved to an empty value'
done < <(ports_for local; ports_for staging; ports_for prod)

stack_ports() {
  ports_for "$1" | grep -E '^[0-9]+$' | sort -n -u
}

overlap=$(comm -12 <(stack_ports local) <(stack_ports staging) | tr '\n' ' ')
[ -z "$overlap" ] || fail "staging and local share host ports: $overlap"
overlap=$(comm -12 <(stack_ports staging) <(stack_ports prod) | tr '\n' ' ')
[ -z "$overlap" ] || fail "staging and production share host ports: $overlap"
# The local and production stacks never share a host: local runs on the
# development host and production on the deployment host. Their shared loopback
# contract (edge 18080, admin 2019, management 8081/8082, Prometheus 9090) is
# therefore not a collision, which is why only staging is checked against both.

# The listener each stack names in CTT_PROMETHEUS_URL is the one its Compose
# file actually starts.
for pair in 'local:docker-compose.local.yaml' 'staging:deploy/staging/docker-compose.staging.yaml'; do
  stack=${pair%%:*}
  file=${pair#*:}
  prom=$(port_of_host "$(stack_value "$stack" CTT_PROMETHEUS_URL)")
  if ! compose_listen_ports "$file" | grep -qx "$prom"; then
    fail "$stack Prometheus URL names port $prom, which $file does not listen on"
  fi
done

# --- PostgreSQL databases --------------------------------------------------
postgres_db_default=$(sed -n 's/.*POSTGRES_DB:-\([A-Za-z0-9_]*\).*/\1/p' docker-compose.yaml | head -n 1)
local_db=$(stack_value local POSTGRES_DB)
[ -n "$local_db" ] || local_db=$postgres_db_default
staging_db=$(stack_value staging POSTGRES_DB)
prod_db=$(stack_value prod DB_NAME)
[ -n "$local_db" ] || fail 'the local PostgreSQL database name is empty'
[ -n "$staging_db" ] || fail 'the staging PostgreSQL database name is empty'
[ -n "$prod_db" ] || fail 'the production PostgreSQL database name is empty'
[ "$local_db" != "$staging_db" ] || fail "staging and local share database $local_db"
[ "$local_db" != "$prod_db" ] || fail "local and production share database $local_db"
[ "$staging_db" != "$prod_db" ] || fail "staging and production share database $staging_db"
grep -qF '${POSTGRES_DB:-ctt_server_staging}' deploy/staging/docker-compose.staging.yaml ||
  fail 'the staging datasource does not read POSTGRES_DB'
grep -qF '${DB_NAME:-ctt_server_prod}' deploy/prod/docker-compose.prod.yaml ||
  fail 'the production datasource does not read DB_NAME'

# --- Redis keyspaces -------------------------------------------------------
# Local and staging each own a Redis container, so the same logical index is
# still a different keyspace. Production shares the host Redis and must stay on
# db2: db1 belongs to another service.
local_redis_port=$(stack_value local REDIS_EXTERNAL_PORT)
[ -n "$local_redis_port" ] || local_redis_port=$(compose_default REDIS_EXTERNAL_PORT)
staging_redis_port=$(stack_value staging REDIS_EXTERNAL_PORT)
prod_redis_port=$(stack_value prod REDIS_PORT)
local_redis_db=$(stack_value local REDIS_DATABASE)
[ -n "$local_redis_db" ] || local_redis_db=0
staging_redis_db=$(stack_value staging REDIS_DATABASE)
[ -n "$staging_redis_db" ] || staging_redis_db=0
prod_redis_db=$(stack_value prod REDIS_DATABASE)
[ -n "$prod_redis_db" ] || prod_redis_db=2
[ "$local_redis_port" != "$staging_redis_port" ] ||
  fail "staging and local share the Redis endpoint port $local_redis_port"
[ "$local_redis_port" != "$prod_redis_port" ] ||
  fail "local and production share the Redis endpoint port $local_redis_port"
[ "$staging_redis_port" != "$prod_redis_port" ] ||
  fail "staging and production share the Redis endpoint port $staging_redis_port"
[ "$prod_redis_db" = 2 ] || fail "production Redis must stay on db2, not db$prod_redis_db"
[ "$local_redis_db" != "$prod_redis_db" ] || fail 'local and production share a Redis logical database'
[ "$staging_redis_db" != "$prod_redis_db" ] || fail 'staging and production share a Redis logical database'
local_redis_ns="ctt-redis:$local_redis_port/$local_redis_db"
staging_redis_ns="ctt-stg-redis:$staging_redis_port/$staging_redis_db"
prod_redis_ns="host:$prod_redis_port/$prod_redis_db"
[ "$local_redis_ns" != "$staging_redis_ns" ] || fail "both stacks use Redis $local_redis_ns"
[ "$local_redis_ns" != "$prod_redis_ns" ] || fail "local and production use Redis $local_redis_ns"
[ "$staging_redis_ns" != "$prod_redis_ns" ] || fail "staging and production use Redis $staging_redis_ns"
grep -qF '${REDIS_EXTERNAL_PORT:-26379}' deploy/staging/docker-compose.staging.yaml ||
  fail 'the staging Redis port does not come from REDIS_EXTERNAL_PORT'
grep -qF '${REDIS_PORT:-6379}' deploy/prod/docker-compose.prod.yaml ||
  fail 'the production Redis port does not come from REDIS_PORT'

# The staging stack inherits the base Redis service and only renames its
# container. That service bypasses docker-entrypoint.sh, so Docker's
# root-owned tmpfs is never chowned for redis (uid 999): the first snapshot
# fails with `Failed opening the temp RDB file ... Permission denied`, and
# Redis then rejects writes as a MISCONF. The effective mount must belong to
# the writer; a staging override may replace the list, but not drop that.
redis_block() {
  sed -n '/^  redis:/,/^  [a-z][a-z0-9-]*:/p' "$1"
}
redis_tmpfs=$(redis_block docker-compose.yaml)
if redis_block deploy/staging/docker-compose.staging.yaml | grep -q '^    tmpfs:'; then
  redis_tmpfs=$(redis_block deploy/staging/docker-compose.staging.yaml)
fi
printf '%s\n' "$redis_tmpfs" | grep -qF -- '/data:uid=999,gid=999,mode=700' ||
  fail 'the staging Redis /data tmpfs is not mounted for redis (uid 999)'

# --- rendered secrets ------------------------------------------------------
secret_paths() {
  sed -n 's/^[[:space:]]*file:[[:space:]]*//p' "$1"
}
basenames() {
  printf '%s\n' "$1" | sed 's#.*/##' | sort -u
}
local_secrets=$(secret_paths docker-compose.yaml)
staging_secrets=$(secret_paths deploy/staging/docker-compose.staging.yaml)
prod_secrets=$(secret_paths deploy/prod/docker-compose.prod.yaml)
[ -n "$local_secrets" ] || fail 'the base Compose file declares no secret files'
[ -n "$staging_secrets" ] || fail 'the staging overlay declares no secret files'
[ -n "$prod_secrets" ] || fail 'the production overlay declares no secret files'
while IFS= read -r path; do
  case "$path" in
    deploy/secrets/run/*) ;;
    *) fail "a local secret path is outside deploy/secrets/run/: $path" ;;
  esac
done <<<"$local_secrets"
while IFS= read -r path; do
  case "$path" in
    deploy/secrets/run-staging/*) ;;
    *) fail "a staging secret path is outside deploy/secrets/run-staging/: $path" ;;
  esac
done <<<"$staging_secrets"
if printf '%s\n' "$prod_secrets" | grep -q 'run-staging'; then
  fail 'the production overlay reads a staging secret path'
fi
[ "$(basenames "$local_secrets")" = "$(basenames "$staging_secrets")" ] ||
  fail 'the staging overlay does not rename every base secret into run-staging/'
[ "$(printf '%s\n' "$staging_secrets" | sed 's#/[^/]*$##' | sort -u)" = 'deploy/secrets/run-staging' ] ||
  fail 'the staging secrets are split across more than one directory'
grep -qF -- '--out deploy/secrets/run-staging' deploy/staging/up.sh ||
  fail 'staging up.sh does not render into deploy/secrets/run-staging'
grep -qF 'deploy/secrets/run*/' .gitignore ||
  fail '.gitignore does not cover the rendered secret directories'

# --- container names -------------------------------------------------------
# Container names are global on a host. Everything the staging overlay renames
# must stay inside its ctt-stg-* namespace, including the two names the stack
# file hands to the release and backup scripts.
staging_containers=$(sed -n 's/^[[:space:]]*container_name:[[:space:]]*//p' deploy/staging/docker-compose.staging.yaml)
[ -n "$staging_containers" ] || fail 'the staging overlay renames no containers'
while IFS= read -r name; do
  case "$name" in
    ctt-stg-*) ;;
    *) fail "a staging container name is outside ctt-stg-*: $name" ;;
  esac
done <<<"$staging_containers"
[ "$(stack_value staging CTT_EDGE_CONTAINER)" = 'ctt-stg-edge' ] ||
  fail 'the staging stack file does not name ctt-stg-edge'
[ "$(stack_value staging CTT_DB_CONTAINER)" = 'ctt-stg-postgres' ] ||
  fail 'the staging stack file does not name ctt-stg-postgres'
for name in ctt-stg-edge ctt-stg-postgres; do
  printf '%s\n' "$staging_containers" | grep -qx "$name" ||
    fail "the staging overlay does not define container $name"
done

printf 'staging-stack: PASS\n'
