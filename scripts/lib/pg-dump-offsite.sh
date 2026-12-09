#!/usr/bin/env bash
# Shared helpers for the encrypted offsite pg_dump scripts.
# Every value is passed as argv; no configuration string is interpolated into
# a shell command, and no secret value is printed.

pg_dump_offsite_validate_name() {
  local name=${1-}
  case "$name" in
    ctt-prod-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump.age) return 0 ;;
    *)
      printf 'invalid artifact name: %s\n' "$name" >&2
      return 1
      ;;
  esac
}

# BSD date uses -r for a Unix timestamp; GNU date uses -d @timestamp. The
# access-host receiver and the deployment producer may run different distros.
pg_dump_offsite_artifact_name() {
  local now=$1 stamp
  case "$now" in
    ''|*[!0-9]*) printf 'artifact timestamp must be numeric\n' >&2; return 1 ;;
  esac
  stamp=$(date -u -r "$now" +%Y%m%dT%H%M%SZ 2>/dev/null || date -u -d "@$now" +%Y%m%dT%H%M%SZ)
  printf 'ctt-prod-%s.dump.age\n' "$stamp"
}

pg_dump_offsite_validate_digest() {
  local digest=${1-}
  case "$digest" in
    *[!0-9a-f]*) ;;
    *)
      [ "${#digest}" -eq 64 ] && return 0
      ;;
  esac
  printf 'invalid sha256 digest: %s\n' "$digest" >&2
  return 1
}

pg_dump_offsite_render_metrics() {
  local status=$1 last_success=$2 count=$3 now=${4:-$(date +%s)}
  local age="+Inf"
  case "$last_success" in
    ''|*[!0-9]*) last_success=0 ;;
  esac
  case "$count" in
    ''|*[!0-9]*) count=0 ;;
  esac
  if [ "$last_success" -gt 0 ]; then
    age=$((now - last_success))
    [ "$age" -ge 0 ] || age=0
  fi
  cat <<EOF
# HELP ctt_offsite_dump_status Last encrypted offsite dump and transfer succeeded; 1 when ok.
# TYPE ctt_offsite_dump_status gauge
ctt_offsite_dump_status{artifact="offsite"} $status
# HELP ctt_offsite_dump_last_success_timestamp_seconds Unix time of the last verified offsite dump.
# TYPE ctt_offsite_dump_last_success_timestamp_seconds gauge
ctt_offsite_dump_last_success_timestamp_seconds{artifact="offsite"} $last_success
# HELP ctt_offsite_dump_count Verified encrypted dumps retained on the access host.
# TYPE ctt_offsite_dump_count gauge
ctt_offsite_dump_count{artifact="offsite"} $count
# HELP ctt_offsite_dump_age_seconds Age of the last verified offsite dump.
# TYPE ctt_offsite_dump_age_seconds gauge
ctt_offsite_dump_age_seconds{artifact="offsite"} $age
EOF
}
