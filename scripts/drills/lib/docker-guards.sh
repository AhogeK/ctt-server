#!/usr/bin/env bash
# Isolation guards shared by the P5.3 fault drills.
#
# A drill may only touch a container when all of the following hold:
#
#   1. its name is in the allow-list of the selected stack (no prefix guessing),
#   2. it is running and carries a Compose project label,
#   3. neither the name nor the project is one of the production markers,
#   4. for staging, the project is exactly ctt-staging,
#   5. every container the drill touches belongs to the same Compose project,
#   6. the application describes a non-production profile, the target stack's
#      database name, and a sandbox SMTP host.
#
# Any failed check refuses with exit 3 before the injection step. The guards
# are deliberately checked from the containers rather than from a stack file:
# a stack file can point at containers that are not the ones actually running.
#
# shellcheck shell=bash

guard_require_docker() {
  command -v docker >/dev/null 2>&1 || drill_refuse "docker is not installed"
  docker info >/dev/null 2>&1 || drill_refuse "the Docker daemon is unreachable"
}

guard_allowed_container_name() {
  local name=$1 role=$2
  case "$DRILL_STACK" in
    local)
      case "$name" in
        ctt-postgres | ctt-redis | ctt-app-blue | ctt-app-green | ctt-server) ;;
        *) drill_refuse "$role container '$name' is not in the local allow-list" ;;
      esac
      ;;
    staging)
      case "$name" in
        ctt-stg-postgres | ctt-stg-redis | ctt-stg-app-blue | ctt-stg-app-green | ctt-stg-app) ;;
        *) drill_refuse "$role container '$name' is not in the staging allow-list" ;;
      esac
      ;;
    *)
      drill_refuse "no container allow-list for stack '$DRILL_STACK'"
      ;;
  esac
  local marker
  for marker in $DRILL_PRODUCTION_MARKERS; do
    case "$name" in
      *"$marker"*) drill_refuse "container '$name' matches production marker '$marker'" ;;
    esac
  done
}

# Validate one container and remember its Compose project so the next guard can
# prove that every container the drill touches belongs to the same stack.
guard_container() {
  local name=$1 role=$2
  [ -n "$name" ] || drill_refuse "$role container name is empty"
  guard_allowed_container_name "$name" "$role"

  docker inspect "$name" >/dev/null 2>&1 ||
    drill_refuse "$role container '$name' does not exist; start the stack first"
  local state project
  state=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || true)
  [ "$state" = running ] ||
    drill_refuse "$role container '$name' is '$state', expected 'running'"

  project=$(container_label "$name" com.docker.compose.project)
  if [ -z "$project" ] || [ "$project" = "<no value>" ]; then
    drill_refuse "$role container '$name' has no Compose project label; refusing an unmanaged container"
  fi
  local marker
  for marker in $DRILL_PRODUCTION_MARKERS; do
    case "$project" in
      *"$marker"*) drill_refuse "$role container '$name' belongs to production project '$project'" ;;
    esac
  done
  if [ -n "$DRILL_PROJECT_EXPECTED" ] && [ "$project" != "$DRILL_PROJECT_EXPECTED" ]; then
    drill_refuse "$role container '$name' is in project '$project', expected '$DRILL_PROJECT_EXPECTED'"
  fi
  if [ -n "$DRILL_PROJECT" ] && [ "$project" != "$DRILL_PROJECT" ]; then
    drill_refuse "$role container '$name' is in project '$project', but the drill already resolved project '$DRILL_PROJECT'"
  fi
  DRILL_PROJECT=$project
  drill_guard_ok "$role '$name' running in Compose project '$project'"
}

# Resolve exactly one application colour, or refuse and name the choice that
# has to be made. Two running colours is the normal state of a blue-green
# stack, so the caller must say which one the drill is about.
guard_pick_app() {
  if [ -n "$DRILL_APP_CONTAINER" ]; then
    DRILL_APP=$DRILL_APP_CONTAINER
    return 0
  fi
  local candidate running=()
  for candidate in $DRILL_APP_CANDIDATES; do
    if container_running "$candidate"; then
      running+=("$candidate")
    fi
  done
  case ${#running[@]} in
    0) drill_refuse "no running application container among: $DRILL_APP_CANDIDATES" ;;
    1) DRILL_APP=${running[0]} ;;
    *)
      drill_refuse "more than one application colour is running (${running[*]}); pass --app-container"
      ;;
  esac
}

# The application's own view of where it writes. A container named correctly
# but pointed at production is exactly the failure this guard exists for.
guard_app_environment() {
  local app=$1 profiles datasource mail_host redis_port
  profiles=$(container_env "$app" SPRING_PROFILES_ACTIVE)
  datasource=$(container_env "$app" SPRING_DATASOURCE_URL)
  mail_host=$(container_env "$app" SPRING_MAIL_HOST)
  redis_port=$(container_env "$app" SPRING_DATA_REDIS_PORT)

  case ",$profiles," in
    *,prod,* | *,production,*) drill_refuse "application '$app' runs the production profile ('$profiles')" ;;
  esac

  [ -n "$datasource" ] ||
    drill_refuse "application '$app' does not expose SPRING_DATASOURCE_URL; cannot prove which database it uses"
  local marker
  for marker in $DRILL_PRODUCTION_MARKERS; do
    case "$datasource" in
      *"$marker"*) drill_refuse "application '$app' datasource names production ('$datasource')" ;;
    esac
  done
  if [ "$DRILL_STACK" = staging ]; then
    case "$datasource" in
      *"$DRILL_STAGING_DB"*) ;;
      *) drill_refuse "application '$app' datasource is not the staging database ('$datasource')" ;;
    esac
  else
    case "$datasource" in
      *"$DRILL_STAGING_DB"*) drill_refuse "application '$app' datasource is the staging database ('$datasource')" ;;
    esac
    case "$datasource" in
      */"$DRILL_LOCAL_DB" | */"$DRILL_LOCAL_DB"?*) ;;
      *) drill_refuse "application '$app' datasource is not the local database ('$datasource')" ;;
    esac
  fi

  case "$DRILL_STACK" in
    local)
      case "$redis_port" in
        6379 | 16379) ;;
        *) drill_refuse "application '$app' Redis port '$redis_port' is not a local-stack value" ;;
      esac
      ;;
    staging)
      [ "$redis_port" = 26379 ] ||
        drill_refuse "application '$app' Redis port '$redis_port' is not the staging value 26379"
      ;;
  esac

  local allowed=0 host
  for host in $DRILL_SANDBOX_SMTP_HOSTS; do
    [ "$mail_host" = "$host" ] && allowed=1
  done
  if [ "$allowed" != 1 ]; then
    drill_refuse "application '$app' SMTP host '$mail_host' is not a sandbox; refusing to inject mail traffic"
  fi

  DRILL_APP_MANAGEMENT_PORT=$(container_env "$app" MANAGEMENT_PORT)
  DRILL_APP_SERVER_PORT=$(container_env "$app" SERVER_PORT)
  case "$DRILL_APP_MANAGEMENT_PORT" in
    '' | *[!0-9]*) drill_refuse "application '$app' has no numeric MANAGEMENT_PORT" ;;
  esac
  case "$DRILL_APP_SERVER_PORT" in
    '' | *[!0-9]*) drill_refuse "application '$app' has no numeric SERVER_PORT" ;;
  esac
  DRILL_APP_READINESS_URL="http://127.0.0.1:$DRILL_APP_MANAGEMENT_PORT/actuator/health/readiness"
  DRILL_APP_LIVENESS_URL="http://127.0.0.1:$DRILL_APP_MANAGEMENT_PORT/actuator/health/liveness"
  DRILL_APP_API_URL="http://127.0.0.1:$DRILL_APP_SERVER_PORT/ctt-server/api/v1/config/public"
  drill_guard_ok "app '$app' profile='${profiles:-default}' datasource names '$DRILL_EXPECTED_DB' smtp='$mail_host'"
  drill_guard_ok "probes point at 127.0.0.1 (management $DRILL_APP_MANAGEMENT_PORT, app $DRILL_APP_SERVER_PORT)"
}

# The database container is used as the SQL entry point for the outbox drill,
# so the role and database it was created with must be the stack's, not a
# value passed in by the caller.
guard_postgres_credentials() {
  local pg=$1
  DRILL_DB_USER=$(container_env "$pg" POSTGRES_USER)
  DRILL_DB_NAME=$(container_env "$pg" POSTGRES_DB)
  [ -n "$DRILL_DB_USER" ] || drill_refuse "postgres container '$pg' has no POSTGRES_USER"
  [ -n "$DRILL_DB_NAME" ] || drill_refuse "postgres container '$pg' has no POSTGRES_DB"
  [ "$DRILL_DB_NAME" = "$DRILL_EXPECTED_DB" ] ||
    drill_refuse "postgres container '$pg' serves '$DRILL_DB_NAME', expected '$DRILL_EXPECTED_DB'"
  drill_guard_ok "postgres '$pg' serves database '$DRILL_DB_NAME' as role '$DRILL_DB_USER'"
}
