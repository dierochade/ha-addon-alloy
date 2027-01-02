#!/usr/bin/env bash
# End-to-end test of the add-on image UNDER ITS APPARMOR PROFILE, in enforce
# mode, against a real journal and a real Loki. This is the gate that lets
# dependency bumps merge without a human: a new Alloy that needs a path the
# profile does not grant fails here, on the runner, not inside a household's
# Home Assistant.
#
# Proves, in order:
#   0. the image carries the Alloy version config.yaml promises
#   1. the profile parses and loads (apparmor_parser)
#   2. with DEFAULT options: the container is healthy, a line written to the
#      runner's journal arrives in Loki under job="systemd-journal" with exactly
#      the default label set, and no detail field leaked into the labels;
#      no pprof, no support bundle, the HTTP server on loopback only, and no
#      SUPERVISOR_TOKEN in Alloy's environment (debug_ui: true in step 3
#      opens it to the container's address)
#   3. with OPINIONATED options (custom job, more labels, structured metadata,
#      level_from_message): the config validates under the profile and the line
#      arrives under the custom job with the extra labels present; a journal
#      entry without a MESSAGE is dropped, not shipped whole as JSON
#   5-6. metrics (and host metrics for alloy-host) reach a real Prometheus;
#      host_metrics: false renders no exporter
#   7. basic auth, a bearer token and a tenant reach a Loki that checks them
#   8. a localhost loki_url, contradictory credentials and an invalid
#      multiline_containers regex are refused with a reason; a job with
#      quotes and backslashes ships as that exact label; a password in the
#      URL is masked in the log, its query string too; a metrics_url with
#      user:password@ is refused, and a URL refused for any reason is not shown
#   9. host_label: the line carries a static host label and no hostname
#  10. strip_ansi: colour codes are gone from the stored line, and the level
#      token behind one is still found
#  11. multiline_containers: a Python traceback written line by line arrives as
#      one entry with the header's level, on the JSON and the plain path; with
#      the pattern .* host lines stay apart, and a level named in the traceback
#      does not become the record's
#  12. a Loki outage: with the default loki_max_retries (0) a line written
#      while Loki is down arrives after it returns and nothing is dropped;
#      with loki_max_retries 1 a batch is sent exactly twice, then dropped;
#      a 429 is retried
#  14. loki_ca_pem: a private-CA Loki over https is reached with the CA and not
#      without it; a non-certificate or a key in the option is refused
#  13. a single Alloy crash is restarted in place; three within 60 s stop the
#      container with 128 + the signal as its exit code
#   5. (also) self_metrics: Alloy's own series reach Prometheus as job=alloy
#   4. the kernel logged ZERO apparmor DENIED (or ALLOWED) events for the
#      profile - last, so it covers every run above
#
# Usage: e2e.sh <image> <loki-url-as-seen-from-the-container> <loki-url-as-seen-from-the-runner>
#
# E2E_LOCAL=1 runs the same script on a machine without AppArmor or journald
# (Docker Desktop, WSL): steps 1 and 4 are skipped, a stub journal directory
# is mounted, the probe is pushed to Loki from inside the container rather
# than written to a journal, and label assertions are skipped (no real journal
# fields exist). Run it before every push - it catches everything except the
# profile itself and the label shape.
set -euo pipefail

IMAGE="${1:?image}"
LOKI_PUSH="${2:?loki push url for the container}"
LOKI_QUERY="${3:?loki base url for the runner}"
LOCAL="${E2E_LOCAL:-}"
# Which add-on directory is under test (alloy, or alloy-host). Its slug names
# the AppArmor profile; the CI profile is ci_<slug> so the sub-profile's
# peer=*_<slug> still matches.
APP="${APP:-alloy}"
SLUG=$(sed -n 's/^slug: *//p' "$APP/config.yaml")
PROFILE_SRC="$APP/apparmor.txt"
CI_PROFILE="ci_$SLUG"
NAME="alloy-e2e"
RUN_ID="${GITHUB_RUN_ID:-local}"
# marker <prefix>: a probe marker that no other marker contains. Loki's |= is
# a substring match, so markers need a fixed width (none a prefix of another)
# and real entropy: two "lvl-<run>-$RANDOM" markers overlapped on 2026-12-18
# and the level check read the wrong line.
marker() { printf '%s-%s-%s' "$1" "$RUN_ID" "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"; }

say() { printf '\n== %s\n' "$*"; }
# aa_events: the kernel's AppArmor events for the profile since this script
# started - not "the last 15 minutes", which a slow run outlives. Fails when
# the journal cannot be read: no answer is not "no denials".
AA_SINCE="@$(date +%s)"
aa_events() {
  [ -n "$LOCAL" ] && return 0
  local log
  log=$(sudo journalctl -k --since "$AA_SINCE" -o cat) || { echo "cannot read the kernel journal"; return 1; }
  printf '%s\n' "$log" | grep -E 'apparmor="(DENIED|ALLOWED|AUDIT)"' | grep -E "$CI_PROFILE|alloy_bin" || true
}
fail() {
  printf '\n!! %s\n' "$*"
  printf -- '-- container log (tail) --\n'; docker logs "$NAME" 2>&1 | tail -40 || true
  printf -- '-- apparmor events for the profile --\n'; aa_events || true
  printf -- '-- docker security --\n'; docker info --format '{{json .SecurityOptions}}' 2>/dev/null || true
  exit 1
}

# run_addon <options-json>: (re)start the container with these options.
DATA=""
run_addon() {
  # A fresh directory per run: the container writes into it as root, and the
  # runner user cannot remove that afterwards. KEEP_DATA=1 reuses the one the
  # previous run left, for the tests that check what a new start cleans up.
  if [ -z "${KEEP_DATA:-}" ] || [ -z "$DATA" ]; then
    DATA="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/addon-data-$RANDOM$RANDOM"
    mkdir -p "$DATA"; chmod 777 "$DATA"
  fi
  local opts="$1"
  # The host variant has host_metrics on by default and refuses to start
  # without somewhere to send them - so every run of it gets the Prometheus.
  if [ "$SLUG" = "alloy-host" ]; then
    opts=$(printf '%s' "$opts" | python3 -c "import json,sys; o=json.load(sys.stdin); o.setdefault('metrics_remote_write_url', 'http://host.docker.internal:$PROM_PORT/api/v1/write'); print(json.dumps(o))")
  fi
  printf '%s' "$opts" > "$DATA/options.json"
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  local journal_mounts=() security=()
  if [ -n "$LOCAL" ]; then
    mkdir -p "$DATA/journal"
    journal_mounts+=(-v "$DATA/journal:/var/log/journal:ro")
  else
    [ -d /var/log/journal ] && journal_mounts+=(-v /var/log/journal:/var/log/journal:ro)
    [ -d /run/log/journal ] && journal_mounts+=(-v /run/log/journal:/run/log/journal:ro)
    [ ${#journal_mounts[@]} -gt 0 ] || fail "no journal directory on this runner"
    security+=(--security-opt "apparmor=$CI_PROFILE")
  fi
  # SUPERVISOR_TOKEN as the Supervisor sets it for every app: step 2 checks
  # that Grafana Alloy does not inherit it.
  docker run -d --name "$NAME" \
    "${security[@]}" \
    -e SUPERVISOR_TOKEN=e2e-supervisor-token \
    --add-host=host.docker.internal:host-gateway \
    -v "$DATA:/data" \
    "${journal_mounts[@]}" \
    "$IMAGE" >/dev/null
}

# start_addon <options-json>: run_addon, then wait for its HEALTHCHECK.
start_addon() {
  run_addon "$1"
  local st=missing
  for _ in $(seq 1 30); do
    st=$(docker inspect -f '{{.State.Health.Status}}' "$NAME" 2>/dev/null || echo missing)
    [ "$st" = "healthy" ] && break
    [ "$st" = "unhealthy" ] && fail "HEALTHCHECK reports unhealthy"
    sleep 3
  done
  [ "$st" = "healthy" ] || fail "not healthy after 90s (state: $st)"
  # One capture, then string tests: `docker logs | grep -q` under pipefail fails
  # spuriously when grep exits early and docker logs takes the SIGPIPE.
  local logs; logs=$(docker logs "$NAME" 2>&1)
  echo "healthy; container chose $(printf '%s\n' "$logs" | sed -n 's/^ Journal path: //p' | head -1)"
  case "$logs" in *"Alloy config validated"*) : ;; *) fail "the init script did not report a validated config" ;; esac
  if [ -z "$LOCAL" ]; then
    case "$logs" in *"error creating journal target"*) fail "journal source could not open the journal" ;; esac
  fi
  # A command run by accident from the generator (backticks in an unquoted
  # heredoc did that) shows up only as this line in the log.
  case "$logs" in *"command not found"*) fail "the init script ran something it should not have: $(printf '%s\n' "$logs" | grep 'command not found')" ;; esac
}

# expect_refusal <options-json> <text>: the add-on must refuse these options -
# stop instead of starting - and say why in its log.
expect_refusal() {
  run_addon "$1"
  local running=true
  for _ in $(seq 1 20); do
    running=$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || echo false)
    [ "$running" = "false" ] && break
    sleep 3
  done
  [ "$running" = "false" ] || fail "the add-on kept running with options it should refuse: $1"
  local logs; logs=$(docker logs "$NAME" 2>&1)
  case "$logs" in *"$2"*) echo "refused, saying: $(printf '%s\n' "$logs" | grep -F -- "$2" | head -1)" ;; *) fail "refused, but without saying '$2'" ;; esac
}

# http_from_runner: the HTTP status of Alloy's /-/ready asked from the runner
# at the container's address (000 = nothing answered), i.e. what Home
# Assistant Core and the other apps on the app network would see.
http_from_runner() {
  local ip
  ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")
  [ -n "$ip" ] || fail "no container address"
  curl -s -m 3 -o /dev/null -w '%{http_code}' "http://$ip:12345/-/ready" || true
}

# lq <value>: the value inside a double-quoted LogQL or JSON string.
lq() { local s="${1//\\/\\\\}"; printf '%s' "${s//\"/\\\"}"; }

# write_probe <probe-text>: one line into the runner's journal (CI only).
write_probe() {
  local text="$1"
  # Inside a transient unit, so the line carries _SYSTEMD_UNIT like a real
  # service's does; a bare `logger` from the runner's session has none, and
  # the exact-label assertion below would then rightly find `unit` missing.
  # The unit's own stdout is the journal stream, created by systemd with the
  # unit identity attached - no sender-cgroup lookup, so no attribution race
  # (logger from a short-lived process lost _SYSTEMD_UNIT on the runner).
  # The text is read from a file, not passed as an argument: systemd logs
  # "Started <unit> - <command line>" and that line would match the probe
  # query before the probe itself does.
  printf '%s\n' "$text" > /tmp/ci-probe.txt
  sudo systemd-run --quiet --wait --unit "ci-probe-$RANDOM" -p SyslogIdentifier=ci-probe cat /tmp/ci-probe.txt
}

# probe <job> <probe-text>: write the probe (journal, or a direct push locally)
# and wait for it under {job=<job>} in Loki. Leaves the matching stream's JSON
# in $STREAM.
STREAM=""
probe() {
  local job="$1" text="$2"
  if [ -n "$LOCAL" ]; then
    docker exec "$NAME" curl -sf -X POST -H 'Content-Type: application/json' \
      -d "{\"streams\":[{\"stream\":{\"job\":\"$(lq "$job")\",\"e2e\":\"local\"},\"values\":[[\"$(date +%s)000000000\",\"$text\"]]}]}" \
      "$LOKI_PUSH" || fail "container cannot push to Loki at $LOKI_PUSH"
  else
    write_probe "$text"
  fi
  wait_line "$job" "$text"
}

# wait_line <job> <probe-text> [tries]: wait (5 s per try, 24 by default) for
# the line under {job=<job>} in Loki; leaves the stream's JSON in $STREAM.
wait_line() {
  local job="$1" text="$2" tries="${3:-24}" q="" found=""
  for _ in $(seq 1 "$tries"); do
    sleep 5
    # categorize-labels: stream labels and structured metadata come back apart;
    # without it Loki merges the metadata into the labels of the response.
    q=$(curl -sG -H 'X-Loki-Response-Encoding-Flags: categorize-labels' "$LOKI_QUERY/loki/api/v1/query_range" \
          --data-urlencode "query={job=\"$(lq "$job")\"} |= \"$text\"" \
          --data-urlencode "start=$(( $(date +%s) - 900 ))000000000" \
          --data-urlencode "end=$(( $(date +%s) + 60 ))000000000" \
          --data-urlencode "limit=5")
    case "$q" in *"$text"*) found=1; break ;; esac
  done
  [ -n "$found" ] || { printf '%s\n' "$q" | head -c 600; fail "probe line never reached Loki under job=$job"; }
  STREAM=$(printf '%s' "$q" | python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"][0]; v=r["values"][0]; extra=v[2] if len(v)>2 else {}; print(json.dumps({"labels": r["stream"], "meta": extra.get("structuredMetadata", {}) if isinstance(extra, dict) else {}}))')
  echo "line received under job=$job: $STREAM"
}

# probe_level <expected level> <message> [FIELD=value ...]: write a journal
# entry that looks like a docker container's stderr line (CONTAINER_NAME set,
# PRIORITY 3 = err) with the given MESSAGE and extra fields, through the
# journal's native API, and assert the level label Loki holds for it.
# CI only: needs the host journal and python3-systemd.
probe_level() {
  local want="$1" msg="$2"; shift 2
  local text; text=$(marker lvl)
  # Message and fields go through a file, never argv: sudo logs its command
  # line to the journal, and that line would carry the probe text too.
  { printf '%s %s\n' "$msg" "$text"; for kv in "$@"; do printf '%s\n' "$kv"; done; } > /tmp/ci-level.txt
  sudo python3 - /tmp/ci-level.txt <<'PY'
import sys
from systemd import journal
lines = open(sys.argv[1]).read().splitlines()
fields = dict(kv.split("=", 1) for kv in lines[1:])
journal.send(lines[0], CONTAINER_NAME="e2e-container", PRIORITY=3, SYSLOG_IDENTIFIER="ci-probe", **fields)
PY
  local q="" got="" hit=""
  for _ in $(seq 1 24); do
    sleep 5
    q=$(curl -sG -H 'X-Loki-Response-Encoding-Flags: categorize-labels' "$LOKI_QUERY/loki/api/v1/query_range" \
          --data-urlencode "query={job=\"$CUR_JOB\"} |= \"$text\"" \
          --data-urlencode "start=$(( $(date +%s) - 900 ))000000000" \
          --data-urlencode "end=$(( $(date +%s) + 60 ))000000000" --data-urlencode "limit=5")
    case "$q" in *"$text"*)
      hit=$(printf '%s' "$q" | python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(json.dumps([{"labels": x["stream"], "line": x["values"][0][1][:80]} for x in r]))')
      got=$(printf '%s' "$q" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["result"][0]["stream"].get("level",""))')
      # The stored line itself, for steps that check what the pipeline did to the text.
      LEVEL_LINE=$(printf '%s' "$q" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["result"][0]["values"][0][1])'); break ;;
    esac
  done
  [ "$got" = "$want" ] || fail "level for message '$msg' ($*) is '$got', expected '$want'; matched: $hit"
  echo "level_from_message: '$msg' ($*) -> level=$got"
}
CUR_JOB="systemd-journal"

# assert_labels <expected-sorted-comma-list> : exact label set of $STREAM,
# ignoring what Loki adds on its own (service_name from its service discovery).
assert_labels() {
  local have; have=$(printf '%s' "$STREAM" | python3 -c 'import json,sys; print(",".join(sorted(k for k in json.load(sys.stdin)["labels"] if k not in ("service_name",))))')
  [ "$have" = "$1" ] || fail "label set is [$have], expected [$1]"
}
# our_meta: the structured-metadata keys THIS add-on sets, ignoring Loki's own
# (detected_level). Prints them comma-separated, possibly empty.
our_meta() {
  printf '%s' "$STREAM" | python3 -c 'import json,sys; m=json.load(sys.stdin)["meta"]; print(",".join(sorted(k for k in m if k in ("syslog_identifier","container_name","transport","priority"))))'
}

# ── Metrics side: a Prometheus with the remote-write receiver on, and a stub
# /metrics endpoint that answers only to one exact bearer token. Both are
# reachable from the container as host.docker.internal.
# renovate: datasource=docker depName=prom/prometheus
PROM_TAG="v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c"
PROM_PORT=9090
STUB_PORT=9111
STUB_TOKEN="e2e-token-$RUN_ID-$RANDOM"
PY=python3; command -v python3 >/dev/null || PY=python
docker rm -f e2e-prom >/dev/null 2>&1 || true
docker run -d --name e2e-prom -p "$PROM_PORT:9090" "prom/prometheus:$PROM_TAG" \
  --config.file=/etc/prometheus/prometheus.yml --web.enable-remote-write-receiver >/dev/null
$PY .github/scripts/metrics-stub.py "$STUB_PORT" "$STUB_TOKEN" 2>/tmp/stub.log &
STUB_PID=$!
# ── A Loki that wants credentials: the auth proxy in front of the real one.
# Allowed are exactly one basic-auth and one bearer value, with one tenant.
PROXY_PORT=9112
LOKI_USER="e2e-user"
LOKI_PASS="e2e-pass-$RUN_ID-$RANDOM"
LOKI_TOKEN="e2e-bearer-$RUN_ID-$RANDOM"
LOKI_TENANT="e2e-tenant"
$PY .github/scripts/loki-auth-proxy.py "$PROXY_PORT" "$LOKI_QUERY" "$LOKI_TENANT" \
  "Basic $(printf '%s:%s' "$LOKI_USER" "$LOKI_PASS" | base64 -w0)" "Bearer $LOKI_TOKEN" 2>/tmp/proxy.log &
PROXY_PID=$!
RETRY_PID=""
cleanup() { docker rm -f "$NAME" e2e-prom >/dev/null 2>&1 || true; kill "$STUB_PID" "$PROXY_PID" ${RETRY_PID:+"$RETRY_PID"} >/dev/null 2>&1 || true; }
trap cleanup EXIT
for _ in $(seq 1 30); do curl -sf "http://localhost:$PROM_PORT/-/ready" >/dev/null && break; sleep 2; done
curl -sf "http://localhost:$PROM_PORT/-/ready" >/dev/null || fail "Prometheus never became ready"
# The stub is a Python process starting in the background; give it a moment.
for _ in $(seq 1 15); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$STUB_PORT/metrics")" = "401" ] && break
  sleep 1
done
[ "$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$STUB_PORT/metrics")" = "401" ] || { cat /tmp/stub.log; fail "the metrics stub is not answering (expected 401 without a token)"; }
for _ in $(seq 1 15); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://localhost:$PROXY_PORT/loki/api/v1/push")" = "401" ] && break
  sleep 1
done
[ "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://localhost:$PROXY_PORT/loki/api/v1/push")" = "401" ] || { cat /tmp/proxy.log; fail "the Loki auth proxy is not answering (expected 401 without credentials)"; }

say "1. AppArmor on the runner"
if [ -n "$LOCAL" ]; then
  echo "skipped (E2E_LOCAL)"
else
  sudo aa-enabled || fail "AppArmor is not enabled on this runner"
  # Home Assistant loads the profile under <repo-hash>_<slug>, so the sub-profile
  # receives signals from peer=*_<slug>. Mirror that shape: ci_<slug> matches it.
  # The complain flag, if present, is stripped: the test must run in ENFORCE.
  sed -e "s/^profile $SLUG /profile $CI_PROFILE /" -e 's/,complain)/)/; s/(complain,/(/' "$PROFILE_SRC" > "/tmp/$CI_PROFILE.profile"
  grep -q "^profile $CI_PROFILE " "/tmp/$CI_PROFILE.profile" || fail "profile rename did not take"
  # Flags only: a comment may mention complain mode.
  grep -q '^[^#]*complain' "/tmp/$CI_PROFILE.profile" && fail "complain flag still present after strip"
  # Home Assistant OS compiles the profile against its own AppArmor's
  # abstractions (3.1.7, home-assistant/buildroot package/apparmor), and what
  # abstractions/base allows changes between versions: 4.x, the runner's, pulls
  # in abstractions/openssl, 3.x does not. Compile against the same tree, or the
  # gate allows what Home Assistant OS denies. Move both when HA OS moves.
  AA_TAG=v3.1.7
  AA_COMMIT=7279fae3d1e4e9e3c3d9a42079184d638a38bd3c
  AA_TREE="/tmp/apparmor-$AA_TAG"
  if [ ! -d "$AA_TREE" ]; then
    git -c core.autocrlf=false -c advice.detachedHead=false clone -q --depth 1 --filter=blob:none --sparse \
      --branch "$AA_TAG" https://gitlab.com/apparmor/apparmor.git "$AA_TREE" || fail "cannot fetch AppArmor $AA_TAG"
    git -C "$AA_TREE" sparse-checkout set profiles/apparmor.d || fail "cannot check out AppArmor $AA_TAG's profiles"
  fi
  [ "$(git -C "$AA_TREE" rev-parse HEAD)" = "$AA_COMMIT" ] || fail "AppArmor $AA_TAG is not commit $AA_COMMIT"
  sudo apparmor_parser -r -W -b "$AA_TREE/profiles/apparmor.d" "/tmp/$CI_PROFILE.profile" || fail "profile does not parse"
  [ "$(sudo aa-status | grep -c "$CI_PROFILE")" -gt 0 ] || fail "profile not loaded"
  echo "profile loaded in enforce mode"
  echo "runner journald writes to: $(sudo journalctl --header 2>/dev/null | sed -n 's/^File path: //p' | head -1)"
fi

say "0. The image carries the Alloy version config.yaml promises"
# config.yaml carries <alloy>.<add-on revision>; the first three components must
# be the Alloy inside the image. A VARIANT (alloy-host) is built on top of the
# base under test here - its own config.yaml still names the published base
# until Renovate bumps it after that base publishes - so for a variant the
# promise to check is the base's config.yaml, the one this image was built
# from. Its own version is asserted against the published base by Renovate's
# bump PR, which builds on that base.
VERSION_SRC="$APP/config.yaml"
[ "$SLUG" = "alloy" ] || VERSION_SRC="alloy/config.yaml"
want=$(sed -n 's/^version: "\(.*\)"$/\1/p' "$VERSION_SRC" | cut -d. -f1-3)
have=$(docker run --rm --entrypoint /usr/bin/alloy "$IMAGE" --version | sed -n 's/^alloy, version v\([^ ]*\).*/\1/p')
echo "config.yaml alloy version=$want  image alloy=$have"
[ -n "$want" ] && [ "$want" = "$have" ] || fail "version mismatch: the published tag would lie about what is inside"
# unzip only unpacks Alloy at build time; it must not stay in the image.
docker run --rm --entrypoint /bin/sh "$IMAGE" -c 'command -v unzip' >/dev/null && fail "unzip is still in the image"
if [ "$SLUG" != "alloy" ]; then
  # The variant's own version is the base tag it is built on, optionally with
  # a further component for a host-only revision. Renovate writes the plain
  # base tag into both files in one PR; this catches a hand edit that moves
  # one without the other.
  pinned=$(sed -n 's/^ARG BASE_IMAGE=ghcr.io\/[^/]*\/ha-addon-alloy:\([0-9.]*\)@.*/\1/p' "$APP/Dockerfile")
  own=$(sed -n 's/^version: "\(.*\)"$/\1/p' "$APP/config.yaml")
  echo "$APP version tracks base tag: pinned=$pinned own=$own"
  [ -n "$pinned" ] || fail "no base image tag pinned in $APP/Dockerfile"
  case "$own" in
    "$pinned" | "$pinned".*) : ;;
    *) fail "$APP/config.yaml version $own does not start with the base tag pinned in its Dockerfile ($pinned)" ;;
  esac
fi

# And the changelog shows that version. Home Assistant slices CHANGELOG.md for
# the section of the version it installs and silently shows the whole file when
# it cannot find it - which is what a dependency bump that moves config.yaml
# alone leaves behind. Renovate writes the top section with every Alloy bump;
# this is the net under that.
python3 .github/scripts/changelog-check.py "$APP" \
  || fail "Home Assistant would not show this version's release notes - see above"

say "2. Default options: faithful and minimal"
start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"log_level\":\"info\"}"
probe systemd-journal "$(marker ci-probe-default)"
if [ -z "$LOCAL" ]; then
  # Exactly the documented default set, nothing leaked in as a label.
  assert_labels "hostname,job,level,unit"
  # The detail fields travel nowhere by default (structured_metadata is off).
  [ -z "$(our_meta)" ] || fail "structured metadata present although the option defaults off: $STREAM"
  echo "default label set exact; no structured metadata from the add-on"
fi
# The HTTP server has no authentication: no profiling endpoints on it. With
# pprof on, /debug/pprof/cmdline answers with Alloy's command line.
pprof=$(docker exec "$NAME" sh -c 'curl -s http://127.0.0.1:12345/debug/pprof/cmdline | tr "\0" " "')
case "$pprof" in *storage.path*) fail "/debug/pprof is served" ;; esac
echo "no /debug/pprof"
# No support bundle: it would hand out the config, the log and profiles.
sb=$(docker exec "$NAME" curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1:12345/-/support?duration=1' || true)
[ "$sb" = "403" ] || fail "/-/support answered $sb, not 403 (disabled)"
echo "no /-/support"
if [ -z "$LOCAL" ]; then
  # Loopback only by default: nothing answers at the container's address.
  code=$(http_from_runner)
  [ "$code" = "000" ] || fail "the HTTP server answers at the container's address ($code) with debug_ui off"
  echo "HTTP server on loopback only"
  # Grafana Alloy's own environment carries no SUPERVISOR_TOKEN. Read from
  # the runner: inside the container the profile denies reading it, rightly.
  apid=$(docker top "$NAME" -eo pid,args | awk '$2 == "/usr/bin/alloy" && $3 == "run" {print $1; exit}')
  [ -n "$apid" ] || fail "cannot find the Alloy process"
  env_out=$(sudo cat "/proc/$apid/environ" | tr '\0' '\n')
  case "$env_out" in *SUPERVISOR_TOKEN*) fail "Grafana Alloy inherited SUPERVISOR_TOKEN" ;; esac
  case "$(docker exec "$NAME" printenv SUPERVISOR_TOKEN || true)" in e2e-supervisor-token) : ;; *) fail "the test token never reached the container - the check above proves nothing" ;; esac
  echo "no SUPERVISOR_TOKEN in Grafana Alloy's environment"
fi

say "3. Opinionated options: custom job, extra labels, metadata, level_from_message"
start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"log_level\":\"info\",\"job\":\"e2e-custom\",\"stream_labels\":[\"hostname\",\"unit\",\"level\",\"syslog_identifier\"],\"structured_metadata\":true,\"level_from_message\":true,\"debug_ui\":true}"
probe e2e-custom "$(marker ci-probe-custom)"
if [ -z "$LOCAL" ]; then
  code=$(http_from_runner)
  [ "$code" = "200" ] || fail "debug_ui is on but the container's address answers $code"
  echo "debug_ui: the HTTP server answers at the container's address"
fi
if [ -z "$LOCAL" ]; then
  assert_labels "hostname,job,level,syslog_identifier,unit"
  case "$(our_meta)" in *transport*) : ;; *) fail "structured metadata requested but transport not carried: $STREAM" ;; esac
  printf '%s' "$STREAM" | python3 -c 'import json,sys; l=json.load(sys.stdin)["labels"]; sys.exit(0 if l.get("syslog_identifier")=="ci-probe" else 1)' \
    || fail "syslog_identifier label wrong: $STREAM"
  echo "custom label set exact; structured metadata carried"
  # level_from_message on the JSON path: the level must come from MESSAGE
  # alone. A level token in another journal field must not be taken.
  CUR_JOB="e2e-custom"
  probe_level warning "level=warn container said so"
  probe_level error   "a plain line with no level token" "CONTAINER_TAG=level=info"
  probe_level info    "INFO: bare token form"
  probe_level info    "s6-rc: info: service e2e successfully started"
  probe_level warning "[warn] bracketed lowercase"
  probe_level error   "disk info: not a level token"
  # The leftmost level in the head of the line wins; logfmt in any case;
  # nginx's bracketed lowercase; a logfmt level beyond the head as fallback.
  probe_level error   "ERROR job failed; retry with level=debug"
  probe_level info    "time=2026-01-01T00:00:00.000+01:00 level=INFO msg=slog form"
  probe_level warning "2026/01/01 00:00:00 [warn] 12#12: nginx form"
  probe_level warning "ts=2026-01-01T00:00:00.123456789Z caller=internal/component/some/long/path/to/file.go:123 component=e2e level=warn msg=late"
  # An entry without a MESSAGE (journald allows it) must not arrive as the JSON
  # of all its fields. The probe written after it proves the pipeline got past.
  nomsg="$(marker nomsg)"
  printf '%s' "$nomsg" > /tmp/ci-nomsg.txt
  sudo python3 -c 'from systemd import journal; journal.sendv("PRIORITY=3", "SYSLOG_IDENTIFIER=ci-probe", "E2E_FIELD=" + open("/tmp/ci-nomsg.txt").read())'
  probe e2e-custom "$(marker ci-probe-after-nomsg)"
  nq=$(curl -sfG "$LOKI_QUERY/loki/api/v1/query_range" --data-urlencode "query={job=\"e2e-custom\"} |= \"$nomsg\"" \
        --data-urlencode "start=$(( $(date +%s) - 900 ))000000000" --data-urlencode "limit=5") || fail "cannot query Loki for the entry without a MESSAGE"
  case "$nq" in *"$nomsg"*) fail "a journal entry without a MESSAGE was shipped as JSON: $(printf '%s' "$nq" | head -c 600)" ;; esac
  echo "a journal entry without a MESSAGE is dropped"
fi

say "3b. level_from_message on the plain (non-JSON) path"
if [ -z "$LOCAL" ]; then
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"log_level\":\"info\",\"job\":\"e2e-plain\",\"level_from_message\":true}"
  CUR_JOB="e2e-plain"
  probe_level warning "level=warn container said so"
  probe_level error   "a plain line with no level token" "CONTAINER_TAG=level=info"
  probe_level info    "INFO: bare token form"
  probe_level info    "s6-rc: info: service e2e successfully started"
  probe_level warning "[warn] bracketed lowercase"
  probe_level error   "disk info: not a level token"
  # The leftmost level in the head of the line wins; logfmt in any case;
  # nginx's bracketed lowercase; a logfmt level beyond the head as fallback.
  probe_level error   "ERROR job failed; retry with level=debug"
  probe_level info    "time=2026-01-01T00:00:00.000+01:00 level=INFO msg=slog form"
  probe_level warning "2026/01/01 00:00:00 [warn] 12#12: nginx form"
  probe_level warning "ts=2026-01-01T00:00:00.123456789Z caller=internal/component/some/long/path/to/file.go:123 component=e2e level=warn msg=late"
  CUR_JOB="systemd-journal"
else
  echo "skipped (E2E_LOCAL: needs the host journal)"
fi

say "3c. raw_config: additional_config is the whole pipeline"
# A user-written pipeline with its own label names (unit_name instead of
# unit, a job of its own). Nothing of the generated pipeline may appear.
# The job is set in a stage, as DOCS.md tells raw_config users to: Alloy
# 1.19.0-1.19.2 overwrite a job declared on the source (grafana/alloy#6980).
RAW_PIPELINE='loki.source.journal "mine" {
  path          = "/var/log/journal"
  forward_to    = [loki.process.mine.receiver]
  relabel_rules = loki.relabel.mine.rules
}
loki.relabel "mine" {
  forward_to = []
  rule {
    source_labels = ["__journal__systemd_unit"]
    target_label  = "unit_name"
  }
}
loki.process "mine" {
  stage.static_labels {
    values = { job = "e2e-raw" }
  }
  forward_to = [loki.write.mine.receiver]
}
loki.write "mine" {
  endpoint {
    url = "'"$LOKI_PUSH"'"
  }
}'
raw_opts=$(python3 -c 'import json,sys; print(json.dumps({"loki_url":"http://ignored.invalid:1/loki/api/v1/push","log_level":"info","raw_config":True,"additional_config":sys.argv[1]}))' "$RAW_PIPELINE")
if [ -z "$LOCAL" ]; then
  start_addon "$raw_opts"
  logs=$(docker logs "$NAME" 2>&1)
  case "$logs" in *"RAW CONFIG"*) : ;; *) fail "raw_config did not take (no RAW CONFIG banner)" ;; esac
  [ "$(docker exec "$NAME" grep -c 'loki.process "journal"' /etc/alloy/config.alloy)" = "0" ] || fail "the generated pipeline leaked into raw_config mode"
  probe e2e-raw "$(marker ci-probe-raw)"
  assert_labels "job,unit_name"
  echo "raw pipeline shipped under its own job with its own label names"
else
  # The raw pipeline reads a journal; locally there is none. Prove the mode
  # itself: banner, no generated pipeline, config validated.
  start_addon "$raw_opts"
  logs=$(docker logs "$NAME" 2>&1)
  case "$logs" in *"RAW CONFIG"*) : ;; *) fail "raw_config did not take (no RAW CONFIG banner)" ;; esac
  [ "$(docker exec "$NAME" grep -c 'loki.process "journal"' /etc/alloy/config.alloy)" = "0" ] || fail "the generated pipeline leaked into raw_config mode"
  echo "raw mode: banner, no generated pipeline, validated (journal probe needs the runner)"
fi

say "5. Metrics: an authenticated scrape reaches Prometheus through remote_write"
# The stub 401s anything but the exact token, so this proves the token file
# is written, read, and sent without a stray newline - not just configured.
start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"log_level\":\"info\",\"metrics_enabled\":true,\"self_metrics\":true,\"metrics_url\":\"http://host.docker.internal:$STUB_PORT/metrics\",\"metrics_token\":\"$STUB_TOKEN\",\"metrics_remote_write_url\":\"http://host.docker.internal:$PROM_PORT/api/v1/write\",\"metrics_interval\":\"5s\"}"
tlen=$(docker exec "$NAME" sh -c 'wc -c < /data/metrics.token')
[ "$tlen" = "${#STUB_TOKEN}" ] || fail "token file is $tlen bytes, token is ${#STUB_TOKEN}: a stray byte (newline?) would break the header"
[ "$(docker exec "$NAME" stat -c '%a' /data/metrics.token)" = "600" ] || fail "token file is not 0600"
case "$(docker logs "$NAME" 2>&1)" in *"$STUB_PORT/metrics is http:// - the credentials cross the network unencrypted"*) : ;; *) fail "no warning for the metrics bearer token over http://" ;; esac
found=""
for _ in $(seq 1 24); do
  sleep 5
  v=$(curl -sG "http://localhost:$PROM_PORT/api/v1/query" --data-urlencode 'query=e2e_stub_up{job="homeassistant"}' \
        | python3 -c 'import json,sys; r=json.load(sys.stdin).get("data",{}).get("result",[]); print(r[0]["value"][1] if r else "")' 2>/dev/null || true)
  [ "$v" = "1" ] && { found=1; break; }
done
[ -n "$found" ] || { printf -- '-- stub log --\n'; cat /tmp/stub.log; fail "e2e_stub_up never arrived in Prometheus under job=homeassistant"; }
grep -q '200 authenticated' /tmp/stub.log || fail "Prometheus has the metric but the stub never saw an authenticated scrape"
echo "authenticated scrape -> remote_write -> Prometheus: e2e_stub_up{job=\"homeassistant\"} = 1"
# self_metrics, same run: Alloy's build info and its loki.write counters.
for m in alloy_build_info loki_write_sent_entries_total; do
  found=""
  for _ in $(seq 1 24); do
    v=$(curl -sG "http://localhost:$PROM_PORT/api/v1/query" --data-urlencode "query=count($m{job=\"alloy\"})" \
          | python3 -c 'import json,sys; r=json.load(sys.stdin).get("data",{}).get("result",[]); print(r[0]["value"][1] if r else "")' 2>/dev/null || true)
    [ -n "$v" ] && [ "$v" != "0" ] && { found=1; break; }
    sleep 5
  done
  [ -n "$found" ] || fail "self_metrics: $m{job=\"alloy\"} never arrived in Prometheus"
done
echo "self_metrics -> Prometheus: alloy_build_info and loki_write_sent_entries_total under job=alloy"

if [ "$SLUG" = "alloy-host" ]; then
  say "6. Host metrics (alloy-host): the unix exporter's series reach Prometheus"
  # host_metrics defaults on in this variant; only the remote_write is needed.
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"log_level\":\"info\",\"metrics_remote_write_url\":\"http://host.docker.internal:$PROM_PORT/api/v1/write\",\"host_metrics_interval\":\"5s\"}"
  found=""
  for _ in $(seq 1 24); do
    sleep 5
    v=$(curl -sG "http://localhost:$PROM_PORT/api/v1/query" --data-urlencode 'query=count(node_cpu_seconds_total{job="node"}) and on() node_memory_MemTotal_bytes{job="node"} > 0' \
          | python3 -c 'import json,sys; r=json.load(sys.stdin).get("data",{}).get("result",[]); print(r[0]["value"][1] if r else "")' 2>/dev/null || true)
    [ -n "$v" ] && [ "$v" != "0" ] && { found=1; break; }
  done
  [ -n "$found" ] || fail "node_cpu_seconds_total / node_memory_MemTotal_bytes never arrived in Prometheus under job=node"
  echo "unix exporter -> remote_write -> Prometheus: cpu series present, MemTotal > 0"
  # jq's // reads false like a missing value; the generator must not.
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"log_level\":\"info\",\"host_metrics\":false}"
  [ "$(docker exec "$NAME" grep -c 'prometheus.exporter.unix' /etc/alloy/config.alloy)" = "0" ] || fail "host_metrics: false still renders the unix exporter"
  echo "host_metrics: false renders no exporter"
fi

say "7. Loki authentication: basic auth, bearer token, tenant"
# The proxy forwards only exact credentials and the exact tenant, so a line
# arriving in Loki through it proves all three were sent as configured.
PROXY_PUSH="http://host.docker.internal:$PROXY_PORT/loki/api/v1/push"
if [ -z "$LOCAL" ]; then
  start_addon "$(python3 -c 'import json,sys; print(json.dumps({"loki_url":sys.argv[1],"job":"e2e-basic","loki_username":sys.argv[2],"loki_password":sys.argv[3],"loki_tenant_id":sys.argv[4]}))' "$PROXY_PUSH" "$LOKI_USER" "$LOKI_PASS" "$LOKI_TENANT")"
  plen=$(docker exec "$NAME" sh -c 'wc -c < /data/loki.password')
  [ "$plen" = "${#LOKI_PASS}" ] || fail "password file is $plen bytes, password is ${#LOKI_PASS}"
  [ "$(docker exec "$NAME" stat -c '%a' /data/loki.password)" = "600" ] || fail "password file is not 0600"
  docker exec "$NAME" grep -qF "$LOKI_PASS" /etc/alloy/config.alloy && fail "the password is in the generated config"
  case "$(docker logs "$NAME" 2>&1)" in *"cross the network unencrypted"*) : ;; *) fail "no warning for basic auth over http://" ;; esac
  probe e2e-basic "$(marker ci-probe-basic)"
  grep -q 'forwarded 0' /tmp/proxy.log || { cat /tmp/proxy.log; fail "the line arrived, but not through basic auth"; }
  echo "basic auth + tenant: accepted by the proxy, line in Loki"

  # Over the data the basic-auth run just left: the password file it wrote
  # must be there before, and gone after, or the cleanup check proves nothing.
  [ -e "$DATA/loki.password" ] || fail "no password file from the basic-auth run to clean up"
  KEEP_DATA=1 start_addon "$(python3 -c 'import json,sys; print(json.dumps({"loki_url":sys.argv[1],"job":"e2e-bearer","loki_bearer_token":sys.argv[2],"loki_tenant_id":sys.argv[3]}))' "$PROXY_PUSH" "$LOKI_TOKEN" "$LOKI_TENANT")"
  docker exec "$NAME" test -e /data/loki.password && fail "the unused password file was left behind"
  probe e2e-bearer "$(marker ci-probe-bearer)"
  grep -q 'forwarded 1' /tmp/proxy.log || { cat /tmp/proxy.log; fail "the line arrived, but not through the bearer token"; }
  echo "bearer token + tenant: accepted by the proxy, line in Loki"
else
  echo "skipped (E2E_LOCAL: the local probe pushes past Alloy)"
fi

say "8. Options that must be refused, and values that must be escaped"
expect_refusal "{\"loki_url\":\"http://localhost:3100/loki/api/v1/push\"}" "is the add-on itself"
expect_refusal "{\"loki_url\":\"http://loki.localhost:3100/loki/api/v1/push\"}" "is the add-on itself"
expect_refusal "{\"loki_url\":\"http://[0:0:0:0:0:0:0:1]:3100/loki/api/v1/push\"}" "is the add-on itself"
# A password in the URL never reaches the log (which is shipped to Loki).
SECRET="e2e-secret-$RUN_ID-$RANDOM"
QSECRET="e2e-qsecret-$RUN_ID-$RANDOM"
start_addon "{\"loki_url\":\"${LOKI_PUSH/:\/\//://e2e:$SECRET@}?token=$QSECRET\",\"job\":\"e2e-userinfo\"}"
case "$(docker logs "$NAME" 2>&1)" in *"$SECRET"*) fail "the password in loki_url is in the add-on log" ;; esac
case "$(docker logs "$NAME" 2>&1)" in *"$QSECRET"*) fail "the query string of loki_url is in the add-on log" ;; esac
case "$(docker logs "$NAME" 2>&1)" in *"://***@"*"?***"*) : ;; *) fail "the URL in the log is not masked" ;; esac
echo "password and query string in the URL masked in the log"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"metrics_enabled\":true,\"metrics_url\":\"http://u:p@host.docker.internal:9/metrics\",\"metrics_remote_write_url\":\"http://host.docker.internal:9/api/v1/write\"}" "must not carry user:password@"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"loki_username\":\"u\",\"loki_bearer_token\":\"t\"}" "one or the other"
# A refused URL is named, never shown: it may be the password that broke it.
refuse_unseen() {
  expect_refusal "$1" "$2"
  case "$(docker logs "$NAME" 2>&1)" in *"$SECRET"*) fail "a refused URL is in the add-on log: $1" ;; esac
}
RWOK="http://host.docker.internal:9/api/v1/write"
refuse_unseen "{\"loki_url\":\"http://e2e:$SECRET/x@host.docker.internal:3100/\"}" "loki_url is not a usable URL"
refuse_unseen "{\"loki_url\":\"$LOKI_PUSH\",\"self_metrics\":true,\"metrics_remote_write_url\":\"$RWOK?token=$SECRET\\t\"}" "metrics_remote_write_url contains a control character"
refuse_unseen "{\"loki_url\":\"$LOKI_PUSH\",\"metrics_enabled\":true,\"metrics_url\":\"http://host.docker.internal:9/metrics#$SECRET\",\"metrics_remote_write_url\":\"$RWOK\"}" "query string or fragment"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"metrics_enabled\":true,\"metrics_url\":\"https:///metrics\",\"metrics_remote_write_url\":\"$RWOK\"}" "metrics_url is not a usable URL"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"self_metrics\":true,\"metrics_remote_write_url\":\"https://\"}" "metrics_remote_write_url is not a usable URL"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"self_metrics\":true,\"metrics_remote_write_url\":\"$RWOK\",\"metrics_remote_write_password\":\"p\"}" "basic auth needs both"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"raw_config\":true,\"additional_config\":\" \\n// only a comment\\n\"}" "nothing to run"
# Regexes `alloy validate` would pass and Alloy would then fail to build.
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"multiline_containers\":\"x|y)\"}" "not a valid regex"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"multiline_containers\":\"a++\"}" "stacked quantifier"
# jq compiles this, Go's RE2 (Alloy) does not know the x flag.
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"multiline_containers\":\"(?x)a\"}" "must not contain '(?'"
# raw_config ignores multiline_containers, so a bad value left over from the
# generated mode must not stop it.
start_addon "$(printf '%s' "$raw_opts" | python3 -c 'import json,sys; o=json.load(sys.stdin); o["multiline_containers"]="x|y)"; print(json.dumps(o))')"
case "$(docker logs "$NAME" 2>&1)" in *"RAW CONFIG"*) echo "raw_config started despite an invalid multiline_containers" ;; *) fail "raw_config did not start with a leftover multiline_containers" ;; esac
# Intervals: zero is no interval, and a leading zero is decimal (08s was an
# arithmetic error, 010s a timeout of four seconds, in the octal reading).
RW="http://host.docker.internal:$PROM_PORT/api/v1/write"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"self_metrics\":true,\"metrics_remote_write_url\":\"$RW\",\"metrics_interval\":\"0s\"}" "above zero"
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"self_metrics\":true,\"metrics_remote_write_url\":\"$RW\",\"metrics_interval\":\"0m\"}" "above zero"
for iv_t in 08s:4s 010s:5s; do
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"job\":\"e2e-interval\",\"self_metrics\":true,\"metrics_remote_write_url\":\"$RW\",\"metrics_interval\":\"${iv_t%%:*}\"}"
  docker exec "$NAME" grep -q "scrape_timeout *= \"${iv_t##*:}\"" /etc/alloy/config.alloy || fail "metrics_interval ${iv_t%%:*}: the timeout is not ${iv_t##*:}"
done
echo "intervals: zero refused, a leading zero read as decimal"
# A query string in metrics_url would be sent escaped as part of the path.
expect_refusal "{\"loki_url\":\"$LOKI_PUSH\",\"metrics_enabled\":true,\"metrics_url\":\"http://host.docker.internal:9/metrics?format=openmetrics\",\"metrics_remote_write_url\":\"$RW\"}" "must not carry a query string"
# A job with a quote and a backslash is a label value like any other, not
# the end of an Alloy string.
QJOB='e2e "quoted" \ job'
start_addon "$(python3 -c 'import json,sys; print(json.dumps({"loki_url":sys.argv[1],"job":sys.argv[2]}))' "$LOKI_PUSH" "$QJOB")"
probe "$QJOB" "$(marker ci-probe-quoted)"
echo "a job with a quote and a backslash shipped as that label"

say "9. host_label: a static host label in place of hostname"
start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"job\":\"e2e-host\",\"host_label\":\"e2e-haos\"}"
probe e2e-host "$(marker ci-probe-host)"
if [ -z "$LOCAL" ]; then
  # hostname is in the default stream_labels; host_label must replace it.
  assert_labels "host,job,level,unit"
  printf '%s' "$STREAM" | python3 -c 'import json,sys; l=json.load(sys.stdin)["labels"]; sys.exit(0 if l.get("host")=="e2e-haos" else 1)' \
    || fail "host label wrong: $STREAM"
  echo "host label set, hostname gone"
fi

say "10. strip_ansi: colour codes removed before the level is read"
if [ -z "$LOCAL" ]; then
  # JSON path (structured_metadata), the one where the text is an extracted
  # field rather than the line: the harder case for a replace stage.
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"job\":\"e2e-ansi\",\"structured_metadata\":true,\"level_from_message\":true,\"strip_ansi\":true}"
  CUR_JOB="e2e-ansi"
  # ESC[1;33m directly before the token: without the strip, "mWARNING" is no
  # bare token and the line would fall back to error.
  probe_level warning $'\e[1;33mWARNING\e[0m coloured token'
  case "$LEVEL_LINE" in *$'\e'*) fail "colour code left in the stored line: $(printf '%q' "$LEVEL_LINE")" ;; esac
  case "$LEVEL_LINE" in "WARNING coloured token "*) : ;; *) fail "stored line is not the stripped text: $(printf '%q' "$LEVEL_LINE")" ;; esac
  echo "colour codes stripped, level read behind them"
  CUR_JOB="systemd-journal"
else
  echo "skipped (E2E_LOCAL: needs the host journal)"
fi

say "11. multiline_containers: a traceback becomes one entry"
if [ -z "$LOCAL" ]; then
  for SM in true false; do
    start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"job\":\"e2e-multi\",\"structured_metadata\":$SM,\"level_from_message\":true,\"multiline_containers\":\"e2e-python\"}"
    mt="$(marker ml)"
    # Five entries as Docker's journald driver writes a Python traceback: a
    # header, three continuation lines, the next record. Through a file, as
    # in probe_level, so no command line carries the probe text.
    {
      printf '%s\n' "2026-01-01 00:00:00.000 WARNING (MainThread) [e2e] header $mt"
      printf '%s\n' "Traceback (most recent call last):"
      printf '%s\n' '  File "e2e.py", line 1, in <module>'
      printf '%s\n' "ValueError: $mt-tail"
      printf '%s\n' "2026-01-01 00:00:01.000 INFO (MainThread) [e2e] next $mt-next"
    } > /tmp/ci-multi.txt
    sudo python3 - /tmp/ci-multi.txt <<'PY'
import sys
from systemd import journal
for line in open(sys.argv[1]).read().splitlines():
    journal.send(line, CONTAINER_NAME="e2e-python", PRIORITY=3, SYSLOG_IDENTIFIER="ci-probe")
PY
    mq=""
    for _ in $(seq 1 24); do
      sleep 5
      mq=$(curl -sG "$LOKI_QUERY/loki/api/v1/query_range" \
            --data-urlencode "query={job=\"e2e-multi\"} |= \"$mt-tail\"" \
            --data-urlencode "start=$(( $(date +%s) - 900 ))000000000" \
            --data-urlencode "end=$(( $(date +%s) + 60 ))000000000" --data-urlencode "limit=10")
      case "$mq" in *"$mt-tail"*) break ;; esac
    done
    # Exactly one entry holds the tail, it starts with the header, has four
    # lines, and carries the header's level.
    printf '%s' "$mq" | python3 -c '
import json,sys
mt=sys.argv[1]
r=json.load(sys.stdin)["data"]["result"]
vals=[(s["stream"],v[1]) for s in r for v in s["values"]]
assert len(vals)==1, "expected one entry holding the tail, got %d: %r" % (len(vals), vals)
labels,line=vals[0]
lines=line.split("\n")
assert lines[0].endswith("header "+mt) and lines[-1]=="ValueError: "+mt+"-tail" and len(lines)==4, "not joined as expected: %r" % line
assert labels.get("level")=="warning", "level %r, expected warning (from the header)" % labels.get("level")
' "$mt" || fail "multiline (structured_metadata=$SM): $(printf '%s' "$mq" | head -c 800)"
    echo "structured_metadata=$SM: traceback joined into one entry, level from the header"
  done
  # .* can match an empty container name too, and host lines have none: they
  # must stay apart. And a header without a level keeps "error", whatever level
  # its traceback mentions.
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"job\":\"e2e-multi-any\",\"level_from_message\":true,\"multiline_containers\":\".*\"}"
  mt="$(marker mla)"
  printf '%s' "$mt" > /tmp/ci-multi.txt
  sudo python3 - /tmp/ci-multi.txt <<'PY'
import sys
from systemd import journal
mt = open(sys.argv[1]).read()
for who in ({}, {"CONTAINER_NAME": "e2e-python"}):
    kind = "ctr" if who else "host"
    journal.send(f"2026-01-01 00:00:00.000 request failed {mt}-{kind}", PRIORITY=3, SYSLOG_IDENTIFIER="ci-probe", **who)
    journal.send(f"ValueError: level=debug in response {mt}-{kind}-tail", PRIORITY=3, SYSLOG_IDENTIFIER="ci-probe", **who)
PY
  mq=""
  for _ in $(seq 1 24); do
    sleep 5
    mq=$(curl -sG "$LOKI_QUERY/loki/api/v1/query_range" \
          --data-urlencode "query={job=\"e2e-multi-any\"} |= \"$mt\"" \
          --data-urlencode "start=$(( $(date +%s) - 900 ))000000000" \
          --data-urlencode "end=$(( $(date +%s) + 60 ))000000000" --data-urlencode "limit=10")
    case "$mq" in *"$mt-ctr-tail"*) case "$mq" in *"$mt-host-tail"*) break ;; esac ;; esac
  done
  printf '%s' "$mq" | python3 -c '
import json,sys
mt=sys.argv[1]
r=json.load(sys.stdin)["data"]["result"]
got=sorted((v[1].count("\n")+1, s["stream"].get("level"), "ctr" if mt+"-ctr" in v[1] else "host") for s in r for v in s["values"])
assert got==[(1,"error","host"),(1,"error","host"),(2,"error","ctr")], got
' "$mt" || fail "multiline_containers .*: $(printf '%s' "$mq" | head -c 800)"
  echo "pattern .*: container lines joined, host lines apart, level not taken from the traceback"
else
  echo "skipped (E2E_LOCAL: needs the host journal)"
fi

say "12. A Loki outage delays lines; loki_max_retries is honoured"
if [ -z "$LOCAL" ]; then
  LOKI_CTR=$(docker ps -q --filter publish=3100 | head -1)
  [ -n "$LOKI_CTR" ] || fail "cannot find the Loki container (published port 3100)"
  loki_back() {
    docker start "$LOKI_CTR" >/dev/null
    for _ in $(seq 1 40); do curl -sf "$LOKI_QUERY/ready" >/dev/null && return 0; sleep 3; done
    fail "Loki did not come back after the outage"
  }
  # Default: retry until it succeeds. 45 s of outage spans several
  # retries; nothing may be dropped, and the line arrives once Loki is back
  # (the next attempt can be a minute or two later: backoff).
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"job\":\"e2e-outage\"}"
  docker exec "$NAME" grep -q 'max_backoff_retries = 0$' /etc/alloy/config.alloy || fail "the default loki_max_retries is not 0"
  docker stop "$LOKI_CTR" >/dev/null
  t="$(marker ci-probe-outage)"
  write_probe "$t"
  sleep 45
  loki_back
  case "$(docker logs "$NAME" 2>&1)" in *"dropping data"*) fail "a batch was dropped during the outage although retries are unlimited" ;; esac
  wait_line e2e-outage "$t" 60
  echo "45 s Loki outage: the line arrived after Loki came back, nothing dropped"

  # loki_max_retries 1 is one push and one retry, counted by a stub Loki:
  # with every attempt failing the batch is dropped after the second, and with
  # only the first one failing - a 429, which is retried like a 5xx - it is not.
  RETRY_PORT=9113
  RETRY_PUSH="http://host.docker.internal:$RETRY_PORT/loki/api/v1/push"
  # retry_run <status> <failures> <text>: run against the stub until <text> is
  # in its log or Alloy's; the most attempts at one batch goes into $attempts.
  retry_run() {
    $PY .github/scripts/loki-retry-stub.py "$RETRY_PORT" "$1" "$2" 2>/tmp/retry.log &
    RETRY_PID=$!
    start_addon "{\"loki_url\":\"$RETRY_PUSH\",\"job\":\"e2e-retry\",\"loki_max_retries\":1}"
    write_probe "$(marker ci-probe-retry)"
    local hit=""
    for _ in $(seq 1 30); do
      case "$(docker logs "$NAME" 2>&1; cat /tmp/retry.log)" in *"$3"*) hit=1; break ;; esac
      sleep 2
    done
    # Read before the stub goes away: without it every batch would be dropped.
    dropped=""
    case "$(docker logs "$NAME" 2>&1)" in *"dropping data"*) dropped=1 ;; esac
    attempts=$(sed -n 's/^stub: attempt \([0-9]*\) .*/\1/p' /tmp/retry.log | sort -n | tail -1)
    docker rm -f "$NAME" >/dev/null
    kill "$RETRY_PID"; wait "$RETRY_PID" 2>/dev/null || true
    RETRY_PID=""
    [ -n "$hit" ] || { tail -20 /tmp/retry.log; fail "loki_max_retries 1, status $1: never saw '$3'"; }
  }
  retry_run 503 1000 "dropping data"
  [ "$attempts" = "2" ] || { tail -20 /tmp/retry.log; fail "loki_max_retries 1: a batch was sent $attempts times, expected 2"; }
  retry_run 429 1 "attempt 2 "
  [ "$attempts" = "2" ] && [ -z "$dropped" ] || { tail -20 /tmp/retry.log; fail "loki_max_retries 1: a 429 was not retried (attempts $attempts, dropped ${dropped:-no})"; }
  echo "loki_max_retries 1: one retry, then the batch is dropped; a 429 is retried"
else
  echo "skipped (E2E_LOCAL: needs the CI Loki container)"
fi

say "13. Crashes: one is restarted in place, a series stops the add-on"
if [ -z "$LOCAL" ]; then
  start_addon "{\"loki_url\":\"$LOKI_PUSH\",\"job\":\"e2e-crash\"}"
  SVC=/run/service/alloy
  # s6-svc -k queues a signal. Another "up" check can still see the
  # previous process. Require each counted crash AND the new HTTP
  # listener before the next kill, within the same 60-second window.
  deadline=$((SECONDS + 50))
  for n in 1 2; do
    docker exec "$NAME" /command/s6-svc -k "$SVC"
    while :; do
      [ "$SECONDS" -lt "$deadline" ] || fail "No counted crash and ready replacement after SIGKILL $n"
      case "$(docker logs "$NAME" 2>&1)" in
        *"was killed by signal 9; restarting ($n of 3 "*)
          if docker exec "$NAME" curl -sf --max-time 1 -o /dev/null http://127.0.0.1:12345/-/ready; then
            echo "crash $n counted, replacement ready"
            break
          fi ;;
      esac
      sleep 1
    done
  done
  docker exec "$NAME" /command/s6-svc -k "$SVC"
  running=true
  for _ in $(seq 1 30); do
    running=$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || echo false)
    [ "$running" = "false" ] && break
    sleep 1
  done
  [ "$running" = "false" ] || fail "three crashes within 60 s, and the add-on is still running"
  code=$(docker inspect -f '{{.State.ExitCode}}' "$NAME")
  [ "$code" = "137" ] || fail "the add-on stopped with exit code $code, expected 137 (128 + SIGKILL)"
  case "$(docker logs "$NAME" 2>&1)" in *"stopping the add-on"*) : ;; *) fail "the add-on stopped without saying why" ;; esac
  echo "three crashes within 60 s: the add-on stopped, exit code $code"
else
  echo "skipped (E2E_LOCAL: no AppArmor, but the s6 behaviour is the same; run it in CI)"
fi

say "14. loki_ca_pem: a Loki behind a private CA"
# The same auth proxy over TLS, with a certificate from a CA made for this run.
TLS_DIR=$(mktemp -d)
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
  -subj "/CN=e2e CA" -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=host.docker.internal" \
  -keyout "$TLS_DIR/leaf.key" -out "$TLS_DIR/leaf.csr" 2>/dev/null
openssl x509 -req -in "$TLS_DIR/leaf.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" -CAcreateserial -days 2 \
  -extfile <(echo "subjectAltName=DNS:host.docker.internal") -out "$TLS_DIR/leaf.crt" 2>/dev/null
# tls_opts <job> <loki_url> <ca text> [log_level]
tls_opts() { python3 -c 'import json,sys; print(json.dumps(dict(zip(["job","loki_url","loki_ca_pem","loki_username","loki_password","loki_tenant_id","log_level"], sys.argv[1:]))))' "$1" "$2" "$3" "$LOKI_USER" "$LOKI_PASS" "$LOKI_TENANT" "${4:-info}"; }
# Refusals: text that is no certificate, and a key pasted along with one.
expect_refusal "$(tls_opts e2e-tls "$LOKI_PUSH" "not a certificate")" "loki_ca_pem is not a PEM certificate"
expect_refusal "$(tls_opts e2e-tls "$LOKI_PUSH" $'-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----')" "loki_ca_pem is not a PEM certificate"
expect_refusal "$(tls_opts e2e-tls "$LOKI_PUSH" "$(cat "$TLS_DIR/ca.crt" "$TLS_DIR/ca.key")")" "loki_ca_pem is not a PEM certificate"
# The key just refused must not be in the log (the second line of the file is
# the start of its base64 body).
case "$(docker logs "$NAME" 2>&1)" in *"$(sed -n 2p "$TLS_DIR/ca.key")"*) fail "a pasted private key is in the add-on log" ;; esac
if [ -z "$LOCAL" ]; then
  TLS_PORT=9113
  TLS_CERT="$TLS_DIR/leaf.crt" TLS_KEY="$TLS_DIR/leaf.key" $PY .github/scripts/loki-auth-proxy.py "$TLS_PORT" "$LOKI_QUERY" "$LOKI_TENANT" \
    "Basic $(printf '%s:%s' "$LOKI_USER" "$LOKI_PASS" | base64 -w0)" 2>/tmp/tls-proxy.log &
  RETRY_PID=$!
  TLS_PUSH="https://host.docker.internal:$TLS_PORT/loki/api/v1/push"
  # Without the CA the push must fail on the certificate, or the next run
  # proves nothing.
  start_addon "$(tls_opts e2e-tls-noca "$TLS_PUSH" "" debug)"
  write_probe "$(marker ci-probe-noca)"
  seen=""
  for _ in $(seq 1 24); do
    case "$(docker logs "$NAME" 2>&1)" in *"unknown authority"*) seen=1; break ;; esac
    sleep 5
  done
  [ -n "$seen" ] || fail "no certificate error without loki_ca_pem"
  # One line, as the options form delivers a pasted PEM.
  start_addon "$(tls_opts e2e-tls "$TLS_PUSH" "$(tr -d '\n' < "$TLS_DIR/ca.crt")")"
  probe e2e-tls "$(marker ci-probe-tls)"
  grep -q 'forwarded 0' /tmp/tls-proxy.log || { cat /tmp/tls-proxy.log; fail "the line arrived, but not over TLS"; }
  echo "private CA trusted: line in Loki over https"
else
  echo "push skipped (E2E_LOCAL: the local probe pushes past Alloy)"
fi

say "4. Zero AppArmor denials for the profile"
if [ -n "$LOCAL" ]; then
  echo "skipped (E2E_LOCAL)"
else
  events=$(aa_events) || fail "$events - whether the profile denied anything is unknown"
  case "$events" in *DENIED*|*ALLOWED*) fail "the profile denied (or would have denied) something - add it to apparmor.txt" ;; esac
  echo "none"
fi

docker rm -f "$NAME" >/dev/null
[ -n "$LOCAL" ] || sudo apparmor_parser -R "/tmp/$CI_PROFILE.profile" || true
say "PASS"
