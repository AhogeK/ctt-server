#!/usr/bin/env bash
# Replace one colour and move traffic to it, with an observation window that can
# send traffic back (P3.4).
#
#   ./deploy/local/release.sh green                  # the local stack
#   ./deploy/local/on-engine.sh ./deploy/staging/release.sh green --no-jar
#                                                    # staging, where the probes are
#   ./deploy/prod/release.sh --next --image ghcr.io/ahogek/ctt-server@sha256:…
#                                                    # production, the verified digest
#   ./deploy/prod/release.sh --next --first-release --image …
#                                                    # nothing is serving yet
#
# One implementation for every stack (P3.6, P3.8): the ports, the Compose files
# and the Prometheus it reads come from the stack file named in `CTT_STACK_FILE`.
#
# The colour being replaced is the one *not* serving, so the new build starts
# next to the live one and the switch itself is a reload (see switch-colour.sh).
# Nobody is served by a container that is still starting.
#
# The window is not decoration. Five minutes is long enough for a scrape, a
# token refresh and one connection pool cycle to happen against the new colour;
# the release fails — and returns traffic — on the first sample that shows a
# probe failure, a 5xx, or a p95 above the 300 ms contract. A rollback command
# exists because the other colour is still running with the previous image; it
# is a switch, not a deploy.

# Before the switch, an optional CTT_RELEASE_WARMUP executable warms the new
# colour's real request path. It is run with CTT_TARGET_COLOUR and
# CTT_TARGET_URL (the edge URL), must exit 0 within CTT_RELEASE_WARMUP_TIMEOUT_S
# (default 420; timeout(1) enforces it where available), and is followed by
# CTT_RELEASE_WARMUP_SETTLE_S (default 65) so the warmup samples leave the
# one-minute p95 window before the real switch. The edge is temporarily pointed
# at the ready target for the warmup and returned to the old colour before the
# settle. A failed warmup tries to return the edge; if that switch-back fails,
# the edge stays on the target and the release exits with a restore message.
#
# A caller that needs to judge the new colour's window can set
# CTT_RELEASE_SWITCH_MARKER to a path; the release writes the switch epoch
# there just before the edge reload.
set -euo pipefail

cd "$(dirname "$0")/../.."

. "$(dirname "$0")/load-stack.sh"
read -r -a compose <<<"docker compose $CTT_COMPOSE_FILES"
prometheus=$CTT_PROMETHEUS_URL
edge="${CTT_EDGE_URL:-http://127.0.0.1:$CTT_EDGE_PUBLIC_PORT}"
app_host="${CTT_APP_HOST:-127.0.0.1}"


# Prove the colour runs the bytes the caller verified. A release that reports
# "replaced" while the container still holds an older image is exactly the
# failure this exists for: the window would then be judging code nobody deployed.
assert_image() {
  local colour=$1 ref=$2 id actual digests
  id="$("${compose[@]}" ps -q "app-$colour" 2>/dev/null | head -1)"
  if [ -z "$id" ]; then
    echo "app-$colour has no container; cannot prove which image is running" >&2
    return 1
  fi
  actual="$(docker inspect --format '{{.Config.Image}}' "$id")"
  if [ "$actual" != "$ref" ]; then
    echo "app-$colour runs $actual, not the reference the deploy job verified" >&2
    return 1
  fi
  # Compose records the reference it was given; the image metadata is what shows
  # the pulled manifest carries that digest rather than a tag resolving to it.
  digests="$(docker image inspect --format '{{join .RepoDigests "\n"}}' "$ref")"
  if ! printf '%s\n' "$digests" | grep -Fqx "$ref"; then
    echo "$ref did not pull with that digest; RepoDigests lists: $digests" >&2
    return 1
  fi
  echo "app-$colour runs $ref"
}
observe=300
target=""
rollback=0
next=0
no_build=0
no_jar=0
# The digest the deploy job verified. Passing it is what makes this a release of
# signed bytes: the image is pulled by that reference, Compose runs it, and the
# container is checked afterwards against what the caller asked for.
image=""
# A host that has never released has no colour the edge points at. Only an
# explicit flag turns that into a first release; guessing it would make a broken
# edge look like a fresh install.
first_release=0
warmup=${CTT_RELEASE_WARMUP:-}
warmup_timeout=${CTT_RELEASE_WARMUP_TIMEOUT_S:-420}
warmup_settle=${CTT_RELEASE_WARMUP_SETTLE_S:-65}
switch_marker=${CTT_RELEASE_SWITCH_MARKER:-}

while [ $# -gt 0 ]; do
  case "$1" in
    --observe) observe=${2:?--observe needs a number of seconds}; shift 2 ;;
    --rollback) rollback=1; shift ;;
    --next) next=1; shift ;;
    --no-build) no_build=1; shift ;;
    --no-jar) no_jar=1; shift ;;
    --image) image=${2:?--image needs a reference with @sha256:}; no_build=1; shift 2 ;;
    --first-release) first_release=1; shift ;;
    blue|green) target=$1; shift ;;
    *) echo "usage: $0 blue|green [--observe SECONDS] [--no-build] [--no-jar] [--image REF] [--first-release] | --next [--image REF] [--first-release] | --rollback [--observe SECONDS]" >&2; exit 2 ;;
  esac
done

serving="$("$(dirname "$0")/switch-colour.sh")" || { echo "cannot read which colour serves now; is the edge up?" >&2; exit 1; }
current="${serving%% *}"
case "$current" in
  blue|green) ;;
  unknown)
    # `unknown` means no release has been recorded on this host: nothing to
    # replace, and nothing to roll back to. Both are answered below with the
    # reason rather than with a colour that is not real.
    if [ "$first_release" -eq 1 ] || [ "$rollback" -eq 1 ]; then
      current=""
    else
      echo "cannot tell which colour serves now: $current (pass --first-release on a host that has never released)" >&2
      exit 1
    fi ;;
  *) echo "cannot tell which colour serves now: $current" >&2; exit 1 ;;
esac

if [ "$rollback" -eq 1 ]; then
  if [ -n "$image" ]; then
    echo "--rollback does not take --image: it switches to the colour that is already running" >&2
    exit 2
  fi
  if [ "$next" -eq 1 ]; then
    echo "--rollback does not take --next: a rollback goes back, not forward" >&2
    exit 2
  fi
  if [ -z "$current" ]; then
    echo "nothing is serving yet: there is no colour to roll back to" >&2
    exit 1
  fi
  if [ "$current" = blue ]; then target=green; else target=blue; fi
  echo "rollback: $current → $target"
elif [ "$next" -eq 1 ]; then
  # Which colour a release means is a rule, not a caller's guess: the one that is
  # not serving, or blue when nothing serves yet. Keeping it here means the deploy
  # job never learns the colour names.
  if [ -n "$target" ]; then
    echo "--next picks the colour; do not name one as well" >&2
    exit 2
  fi
  if [ -z "$current" ]; then
    target=blue
  elif [ "$current" = blue ]; then
    target=green
  else
    target=blue
  fi
elif [ -z "$target" ]; then
  echo "usage: $0 blue|green [--observe SECONDS] [--no-build] [--no-jar] [--image REF] [--first-release] | --next [--image REF] [--first-release] | --rollback [--observe SECONDS]" >&2
  exit 2
elif [ -n "$current" ] && [ "$target" = "$current" ]; then
  echo "$target is already serving; release the other colour and switch to it" >&2
  exit 2
fi

if [ "$rollback" -eq 0 ] && [ -n "$warmup" ]; then
  [ -x "$warmup" ] || { echo "CTT_RELEASE_WARMUP is not executable: $warmup" >&2; exit 2; }
  case "$warmup_timeout" in
    '' | *[!0-9]*) echo "CTT_RELEASE_WARMUP_TIMEOUT_S must be a positive integer: $warmup_timeout" >&2; exit 2 ;;
    *) [ "$warmup_timeout" -ge 1 ] || { echo "CTT_RELEASE_WARMUP_TIMEOUT_S must be at least 1" >&2; exit 2; } ;;
  esac
  case "$warmup_settle" in
    '' | *[!0-9]*) echo "CTT_RELEASE_WARMUP_SETTLE_S must be a non-negative integer: $warmup_settle" >&2; exit 2 ;;
  esac
fi

query() {
  # `sed -n ... p` prints nothing and still exits 0 when the series has no
  # sample; a pipeline ending in grep would fail the script under `pipefail`
  # and turn "no data yet" into a crash. `|| true` keeps a Prometheus that
  # stopped answering from aborting the window: an empty answer is read as
  # "no data", which ends the release the way a breach does.
  curl -sf -G "$prometheus/api/v1/query" --data-urlencode "query=$1" 2>/dev/null \
    | sed -n 's/.*"value":\[[0-9.]*,"\([^"]*\)"\].*/\1/p' \
    | head -1 \
    || true
}

if ! curl -sf "$prometheus/-/ready" >/dev/null; then
  echo "Prometheus is not answering on $prometheus; the observation window needs the probes." >&2
  echo "Start the stack first: ./deploy/${stack_name}/up.sh" >&2
  exit 1
fi

if [ "$rollback" -eq 1 ]; then
  echo "[1/4] rollback: no build, the previous image is still what this colour runs"
  echo "[2/4] nothing to replace"
  echo "[3/4] $target has been running its image since before the last release"
elif [ "$no_build" -eq 1 ]; then
  # --image is the production path: the deploy job verified a digest, so the
  # colour has to run that digest and not whatever this host happens to have.
  if [ -n "$image" ]; then
    echo "[1/4] pulling $image"
    docker pull "$image"
  else
    echo "[1/4] no build: the image this stack already has"
  fi
  echo "[2/4] replacing $target"
  if [ -n "$image" ]; then
    IMAGE_REF="$image" "${compose[@]}" --profile bluegreen up -d --no-build --no-deps "app-$target"
  else
    "${compose[@]}" --profile bluegreen up -d --no-build --no-deps "app-$target"
  fi
  echo "[3/4] waiting for $target to be ready"
else
  # Two builds, and only one of them needs this machine: `stage-jar.sh` runs the
  # Gradle wrapper (JDK, network), while `compose up --build` copies the staged
  # jar into an image (the engine). A rehearsal runs on the engine, where the
  # probes work, so `--no-jar` keeps the jar the host built and still rebuilds the
  # image — which is what makes the release a release.
  if [ "$no_jar" -eq 0 ]; then
    echo "[1/4] building the jar"
    "$(dirname "$0")/stage-jar.sh"
  else
    echo "[1/4] keeping the jar staged on the host"
  fi
  echo "[2/4] replacing $target"
  # --force-recreate: with one jar and two colours, the image this build produces
  # is the one both containers already run, so Compose would leave them alone and
  # the window would watch the container the stack started with. A rehearsal has
  # to replace it to prove anything.
  "${compose[@]}" --profile bluegreen up -d --build --force-recreate --no-deps "app-$target"
  echo "[3/4] waiting for $target to be ready"
fi

if [ "$rollback" -eq 0 ]; then
  # --no-deps above: postgres and redis keep running. Recreating the data plane
  # in the middle of a release would turn a code change into an outage of its own.
  management="$(management_of "$target")"
  deadline=$((SECONDS + 180))
  until curl -sf "http://$app_host:$management/actuator/health/readiness" >/dev/null 2>&1; do

    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "$target never became ready at http://$app_host:$management; $current is still serving" >&2

      exit 1
    fi
    sleep 3
  done

  # What the window judges has to be the image the deploy job verified. This is
  # the release's own claim, checked against Docker rather than against what the
  # last command printed.
  if [ -n "$image" ]; then
    assert_image "$target" "$image"
  fi

  port="$(port_of "$target")"

  # The warmup goes through the edge: its X-Forwarded-* headers are part of the
  # measured filter path, and a direct colour-port request does not load it.
  # Point the edge at the ready target for this phase, warm it at the steady
  # cadence, measure the warm p95, then put the old colour back. The real switch
  # happens after the settle.
  if [ -n "$warmup" ]; then
    warmup_url="$edge/ctt-server"
    echo "[3/4] edge → $target for warmup"
    if ! "$(dirname "$0")/switch-colour.sh" "$target"; then
      echo "temporary warmup switch to $target failed; traffic stays on ${current:-the target}" >&2
      exit 1
    fi
    echo "[3/4] warming $target through the edge at $warmup_url"
    warmup_started=$SECONDS
    warmup_status=0
    if command -v timeout >/dev/null 2>&1; then
      CTT_TARGET_COLOUR="$target" CTT_TARGET_URL="$warmup_url" \
        timeout "$warmup_timeout" "$warmup" || warmup_status=$?
    else
      CTT_TARGET_COLOUR="$target" CTT_TARGET_URL="$warmup_url" "$warmup" || warmup_status=$?
    fi
    if [ "$warmup_status" -ne 0 ]; then
      if [ -n "$current" ]; then
        if ! "$(dirname "$0")/switch-colour.sh" "$current"; then
          echo "$target warmup failed and the edge is still on $target; restore $current manually before retrying" >&2
          exit 1
        fi
      fi
      echo "$target warmup failed (exit $warmup_status); traffic was not cut over" >&2
      exit 1
    fi
    if [ -n "$current" ]; then
      echo "[3/4] edge → $current after warmup"
      if ! "$(dirname "$0")/switch-colour.sh" "$current"; then
        echo "warmup succeeded but the edge is still on $target; restore $current manually before retrying" >&2
        exit 1
      fi
    fi
    echo "[3/4] $target warm in $((SECONDS - warmup_started))s"

    # The window's p95 is a one-minute rate. Let the warmup samples leave it
    # before the real switch, or the first post-switch sample would judge the
    # warmup instead of the warm colour.
    echo "[3/4] settling ${warmup_settle}s before the cutover switch"
    sleep "$warmup_settle"
  fi

  # One request through the application port, before waiting on Prometheus. The
  # `http_server_requests` timer is registered by Micrometer on the first
  # recorded request, so a colour that has just started has no series at all —
  # and the edge is still pointing at the other colour, so nothing else will
  # call it. The management port does not count: its endpoints are not timed.
  curl -sf -o /dev/null "http://$app_host:$port/ctt-server/api/v1/config/public" || true

fi

# The window computes rates from the target slot, and a rate needs two scrapes: a
# container that started seconds ago has one sample, so the first window sample
# would read as "no data" and fail a release that is in fact fine. Wait for the
# series here instead of relaxing the emptiness check inside the window.
series_deadline=$((SECONDS + 120))
until [ -n "$(query "$(printf 'count(rate(http_server_requests_seconds_count{job="ctt-server",slot="%s"}[1m]))' "$target")")" ]; do
  if [ "$SECONDS" -ge "$series_deadline" ]; then
    echo "$target has no rateable metrics in Prometheus; the window cannot judge it" >&2
    exit 1
  fi
  sleep 5
done

if [ -n "$switch_marker" ]; then
  date +%s >"$switch_marker"
fi

echo "[4/4] switching and watching for ${observe}s"
"$(dirname "$0")/switch-colour.sh" "$target"

breach=""
measured=0
elapsed=0
while [ "$elapsed" -lt "$observe" ]; do
  sleep 10
  elapsed=$((elapsed + 10))

  # Synthetic traffic is part of the observation: without requests the 5xx and
  # latency series have no samples, and an empty result would read as healthy.
  status="$(curl -s -o /dev/null -w '%{http_code}' "$edge/ctt-server/api/v1/config/public" || echo 000)"
  case "$status" in
    2??) ;;
    *) breach="edge answered $status to a probe request" ;;
  esac

  probe="$(query "$(printf 'max(probe_success{job="%s"})' "$CTT_PROBE_JOB")")"
  if [ -z "$probe" ]; then
    breach="probe_success has no data: the public probe is not reporting"
  elif [ "$probe" != 1 ]; then
    breach="probe_success is $probe, the public path is failing"
  fi

  # `or vector(0)`: summing a counter with no 5xx series yet yields an empty
  # vector, which is the healthy case, not missing data. With this default an
  # empty answer really does mean the query did not run.
  #
  # The slot filter is what makes the window judge the colour that serves:
  # both slots are scraped, so the idle one keeps contributing samples, and
  # the 5xx it was serving before the switch would judge the new colour.
  fivexx="$(query "$(printf 'sum(rate(http_server_requests_seconds_count{job="ctt-server",slot="%s",status=~"5.."}[1m])) or vector(0)' "$target")")"
  if [ -z "$fivexx" ]; then
    breach="the 5xx rate has no data: the application series are missing"
  elif [ "$(awk -v v="$fivexx" 'BEGIN { print (v > 0) }')" = 1 ]; then
    breach="the application is answering 5xx at ${fivexx}/s"
  fi

  # A quantile over too few observations is NaN or missing entirely; neither
  # proves anything about latency, and treating NaN as zero is how a gate goes
  # quietly green. Count what was actually measured, and refuse to call the
  # window clean when the contract was never measured.
  p95="$(query "$(printf 'histogram_quantile(0.95, sum by (le) (rate(http_server_requests_seconds_bucket{job="ctt-server",slot="%s"}[1m])))' "$target")")"
  if [ -z "$p95" ] || [ "$p95" = NaN ]; then
    p95_label=n/a
  else
    measured=$((measured + 1))
    p95_label="${p95}s"
    if [ "$(awk -v v="$p95" 'BEGIN { print (v > 0.3) }')" = 1 ]; then
      breach="p95 is ${p95}s, above the 300 ms contract"
    fi
  fi

  if [ -n "$breach" ]; then
    echo "  ${elapsed}s: $breach" >&2
    if [ "$rollback" -eq 1 ]; then
      # Both colours fail the contract now. The colour we rolled back to runs
      # the older image, and putting traffic back on the build we rolled away
      # from would undo the rollback, so traffic stays where it is.
      echo "  traffic stays on $target: rolling back to it did not make it healthy" >&2
      echo "  fix forward: both colours breach the window" >&2
    else
      echo "  returning traffic to $current" >&2
      if ! "$(dirname "$0")/switch-colour.sh" "$current" >&2; then
        echo "  traffic did not return to $current; stop and fix the edge before retrying" >&2
        exit 1
      fi
    fi
    exit 1
  fi
  echo "  ${elapsed}s: probe_success=$probe 5xx=$fivexx/s p95=$p95_label http=$status"
done

if [ "$measured" -eq 0 ]; then
  echo "$target is serving, but the window never measured p95: only the probe and the 5xx rate were judged" >&2
  echo "observe longer, or check the release by hand before trusting it" >&2
  exit 1
fi

echo "$target is serving: ${observe}s with ${measured} p95 samples, no probe failure and no 5xx"
if [ "$rollback" -eq 1 ]; then
  # The colour the rollback left behind still runs the image the deploy job
  # verified, so moving forward is a switch. Naming release.sh with a colour
  # would build this checkout instead, and the digest assertion would never run.
  echo "switch forward without rebuilding: ./deploy/${stack_name}/switch-colour.sh $current"
  echo "release a newly published image: ./deploy/${stack_name}/release.sh --next --image <digest>"
  echo "roll back with: ./deploy/${stack_name}/release.sh --rollback"
fi
