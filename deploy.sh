#!/usr/bin/env bash
# ai-generated: 60% - started from the course deploy-skeleton.sh and set-flag.sh; gate logic, shadow phase, flag ramp and change record prose written with assistant
#
# deploy-skeleton.sh - the plumbing of a Lab 6 deploy.sh, and NO gate.
#
# Copy it to deploy.sh at your repository root (chmod +x deploy.sh), then write the section marked
# "TODO: your gate". Everything above that marker is helpers: arguments and environment (R-12, R-13), reading
# deploy.config.yaml (R-07, R-11), Caddy's admin API (R-06, R-14), a Prometheus query, the canary (R-14) and the
# change record (R-23, R-24). Unchanged, the script rolls back every candidate: that is a constant strategy, and
# it fails L6-CORE-3.03 on the honest candidate.
#
#   ./deploy.sh <candidate image reference>          # e.g. ghcr.io/swasik/svcdesk-v2-seeded:2.1.0-rc.1
#
# Exit status (R-15): 0 = promoted, 3 = rolled back; 1 = the script failed (a run without an outcome).
#
# Run by the course (itsmlab release 6, itsmlab verify 6, the grader): inside the checker image, on your stack's
# network, with stdin at end-of-file and every variable of R-13 set. Run by hand: on your machine against the stack
# you started with `docker compose -f release/compose.yml up -d --wait`, with the defaults below. By hand it needs
# bash 4 or newer, curl, jq, yq v4 (https://github.com/mikefarah/yq) and docker with Compose v2, as the checker
# image has; nothing else. It never reads stdin: nobody is there to answer (R-12).
set -euo pipefail

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "deploy.sh: needs bash 4 or newer (macOS ships 3.2: brew install bash, or run it with itsmlab release 6)" >&2
  exit 1
fi

# --- arguments ----------------------------------------------------------------------------------------------------
if [[ $# -ne 1 || -z ${1:-} || $1 == -* ]]; then
  echo "usage: ./deploy.sh <candidate image reference>" >&2
  exit 1
fi
CANDIDATE=$1                               # the reference exactly as given: it goes into CHANGE.md verbatim (R-25)

# --- environment (R-13); the defaults are for running by hand -----------------------------------------------------
# COMPOSE_FILE: the course sets your stack plus its override; use `docker compose` without -f and -p.
export COMPOSE_FILE=${COMPOSE_FILE:-release/compose.yml}
# COMPOSE_PROJECT_NAME: the course sets it. Unset, Compose takes `name:` from release/compose.yml (svcdesk-release
# in the template), which is the project `docker compose -f release/compose.yml up` started. Leave it unset by hand
# unless you started the stack with -p.
# PROMETHEUS_URL: the course sets http://prometheus:9090. By hand: the port release/compose.yml publishes.
PROMETHEUS_URL=${PROMETHEUS_URL:-http://127.0.0.1:${PROMETHEUS_PORT:-9090}}
# CADDY_ADMIN_URL: the course sets http://edge:2019. By hand it is unset, because the template does not publish the
# admin API on your machine (and should not: it can reconfigure the proxy). Unset, every admin call runs curl
# INSIDE the edge container, `docker compose exec -T edge curl http://127.0.0.1:2019/...`: the same API, reached
# from where it listens. Set it yourself only if you publish the port on loopback and point it there.
CADDY_ADMIN_URL=${CADDY_ADMIN_URL:-}
CADDY_SERVICE=${CADDY_SERVICE:-edge}       # the compose service that runs caddy:2.11.4 (exec mode only)
# RELEASE_RECORD_DIR: the course gives an empty directory per run. By hand: a new temporary directory, printed at
# the end (never under changes/: that is for the four runs `itsmlab verify 6 --save` records, R-26).
if [[ -z ${RELEASE_RECORD_DIR:-} ]]; then
  RELEASE_RECORD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lab6-change.XXXXXX")
fi
RELEASE_STRATEGY=${RELEASE_STRATEGY:-canary}   # canary, or flag in Stretch 2's runs (R-31)
CONFIG_FILE=${CONFIG_FILE:-deploy.config.yaml}

# --- logging and time -----------------------------------------------------------------------------------------------
# Everything the script says goes to stderr, so that helpers can print values on stdout for $(...). The course keeps
# both streams as run.log (R-26): say what you read and what you decided, with the numbers.
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }        # ISO 8601 UTC with Z (R-23)
now_s() { date -u +%s; }
STARTED=$(now_utc)
STARTED_S=$(now_s)
elapsed_s() { echo $(( $(now_s) - STARTED_S )); }

# calc <expression>: floating-point arithmetic, which bash does not have.   calc '10 * (1 - 0.995)'  ->  0.05
calc() { awk "BEGIN { printf \"%.10g\n\", ($1) }"; }
# check <condition>: true when the awk condition holds.                     if check "$share > $threshold"; then ...
check() { awk "BEGIN { exit !($1) }"; }

# dur_seconds <Prometheus duration>: 45s -> 45, 1m30s -> 90, 500ms -> 0.5 (R-07: durations are Prometheus durations)
dur_seconds() {
  local d=$1 total=0 n u
  [[ $d =~ ^([0-9]+(ms|s|m|h|d|w|y))+$ ]] || die "not a Prometheus duration: '$d'"
  while [[ $d =~ ^([0-9]+)(ms|s|m|h|d|w|y)(.*)$ ]]; do
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}; d=${BASH_REMATCH[3]}
    case $u in
      ms) total=$(calc "$total + $n / 1000") ;;
      s) total=$(calc "$total + $n") ;;
      m) total=$(calc "$total + $n * 60") ;;
      h) total=$(calc "$total + $n * 3600") ;;
      d) total=$(calc "$total + $n * 86400") ;;
      w) total=$(calc "$total + $n * 604800") ;;
      y) total=$(calc "$total + $n * 31536000") ;;
    esac
  done
  echo "$total"
}

# --- tools ------------------------------------------------------------------------------------------------------------
for tool in curl jq yq docker awk; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is missing (R-12 lists what the checker image has; by hand, install it or use itsmlab release 6)"
done
yq --version 2>&1 | grep -q 'mikefarah' || die "yq is not mikefarah's yq v4 (https://github.com/mikefarah/yq): $(yq --version 2>&1 | head -n 1)"
docker compose version >/dev/null 2>&1 || die "docker compose (Compose v2) is missing"

# --- deploy.config.yaml (R-07, R-11) ----------------------------------------------------------------------------------
[[ -f $CONFIG_FILE ]] || die "$CONFIG_FILE not found: copy deploy.config.example.yaml to deploy.config.yaml and fill it in"

# cfg <path below lab6_deploy>: one value of the file, or an error when it is missing or null.
cfg() {
  local v
  v=$(yq -e ".lab6_deploy.$1" "$CONFIG_FILE" 2>/dev/null) || die "$CONFIG_FILE: lab6_deploy.$1 is missing or null (R-07)"
  printf '%s\n' "$v"
}

SLO_WINDOW=$(cfg slo.window)
AVAILABILITY_OBJECTIVE=$(cfg slo.availability.objective)
LATENCY_OBJECTIVE=$(cfg slo.latency.objective)
LATENCY_THRESHOLD_S=$(cfg slo.latency.threshold_seconds)
AVAILABILITY_MAX_BURN=$(cfg gate.availability.max_burn_rate)
LATENCY_MAX_BURN=$(cfg gate.latency.max_burn_rate)
MIN_REQUESTS=$(cfg gate.min_requests)
interval=$(cfg gate.interval)
INTERVAL_S=$(dur_seconds "$interval")
timeout=$(cfg timeout)
TIMEOUT_S=$(dur_seconds "$timeout")
mapfile -t STEP_WEIGHTS < <(yq '.lab6_deploy.steps[].weight' "$CONFIG_FILE")
mapfile -t step_durations < <(yq '.lab6_deploy.steps[].min_duration' "$CONFIG_FILE")
(( ${#STEP_WEIGHTS[@]} > 0 )) || die "$CONFIG_FILE: lab6_deploy.steps is empty (R-10)"
STEP_MIN_S=()                              # STEP_WEIGHTS[i] per cent for at least STEP_MIN_S[i] seconds
for d in "${step_durations[@]}"; do
  STEP_MIN_S+=("$(dur_seconds "$d")")
done

# time_left_s: seconds until your own deadline (lab6_deploy.timeout). The course kills the script at 180 s, and a
# killed run has no outcome (R-15): leave yourself the time to roll back and write the record.
time_left_s() { calc "$TIMEOUT_S - $(elapsed_s)"; }

# --- the stack ----------------------------------------------------------------------------------------------------------
# stack_curl <curl arguments...>: curl as seen from inside the stack's network. Run by the course the script is on
# that network already; by hand (CADDY_ADMIN_URL unset) it runs inside the edge container, which has curl.
stack_curl() {
  if [[ -n $CADDY_ADMIN_URL ]]; then
    curl "$@"
  else
    docker compose exec -T "$CADDY_SERVICE" curl "$@"
  fi
}

# caddy_admin <METHOD> <path> [<content type> <body>]: one call of Caddy's admin API; prints the answer.
caddy_admin() {
  local method=$1 path=$2 base=${CADDY_ADMIN_URL:-http://127.0.0.1:2019}
  local args=(-sS --fail-with-body --max-time 10 -X "$method")
  if [[ $# -ge 4 ]]; then
    args+=(-H "Content-Type: $3" --data-binary "$4")
  fi
  stack_curl "${args[@]}" "${base%/}$path"
}

# The stack as Compose resolves it (with the course's override, when the course runs the script).
STACK_JSON=$(docker compose config --format json) || die "docker compose config failed for COMPOSE_FILE=$COMPOSE_FILE"

# The Caddyfile is the one in release/compose.yml (the config named $CADDYFILE_CONFIG, as `docker compose config`
# resolves it); set_weights changes the numbers after weighted_round_robin and nothing else, so the stack's file
# and what the script loads never drift apart. Keep `admin 0.0.0.0:2019` in it: POST /load replaces the WHOLE
# configuration, the admin listener included, and without that line the admin API moves to the container's own
# localhost, where the course's runner no longer reaches it.
CADDYFILE_CONFIG=${CADDYFILE_CONFIG:-caddyfile}
CADDYFILE_TEMPLATE=$(jq -er --arg c "$CADDYFILE_CONFIG" '.configs[$c].content' <<<"$STACK_JSON") \
  || die "no config '$CADDYFILE_CONFIG' with inline content in the stack (R-01: configuration goes in through configs: content:)"
n=$(grep -cE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" || true)
[[ $n == 1 ]] || die "the Caddyfile must have exactly one 'lb_policy weighted_round_robin <weights>' line (it has $n)"

# caddyfile_with_weights <w1> <w2> ...: the stack's Caddyfile with these weights.
caddyfile_with_weights() {
  sed -E "s/weighted_round_robin([[:space:]]+[0-9]+)+/weighted_round_robin $*/" <<<"$CADDYFILE_TEMPLATE"
}

# get_weights: the weights Caddy runs now, space-separated in upstream order, e.g. "90 10".
# weights_by_upstream: the same as lines "<upstream> <weight>", e.g. "svcdesk-canary:8080 10".
WRR='[.. | objects | select(.handler? == "reverse_proxy" and .load_balancing.selection_policy.policy? == "weighted_round_robin")] | first // empty'
get_weights() {
  caddy_admin GET /config/ | jq -r "$WRR"' | .load_balancing.selection_policy.weights | map(tostring) | join(" ")'
}
weights_by_upstream() {
  caddy_admin GET /config/ \
    | jq -r "$WRR"' | [.upstreams, .load_balancing.selection_policy.weights] | transpose[] | "\(.[0].dial) \(.[1])"'
}

# set_weights <stable> <canary>: load the Caddyfile with these weights (whole numbers, in upstream order; a stack
# with a third upstream, such as Stretch 1's recipe, passes three). Refuses all-zero weights (R-06: Caddy 2.11.4
# then answers no request at all), then reads the weights back and fails unless Caddy runs exactly these.
set_weights() {
  local w sum=0 got body
  (( $# >= 2 )) || die "set_weights needs one weight per upstream, e.g. set_weights 90 10"
  for w in "$@"; do
    [[ $w =~ ^[0-9]+$ ]] || die "set_weights: '$w' is not a whole number"
    sum=$(( sum + w ))
  done
  (( sum > 0 )) || die "set_weights $*: refused - with every weight at 0 Caddy 2.11.4 answers no request at all (R-06)"
  body=$(caddyfile_with_weights "$@")
  [[ -n $body ]] || die "set_weights: empty Caddyfile"
  caddy_admin POST /load text/caddyfile "$body" >/dev/null \
    || { log "set_weights $*: Caddy refused the configuration"; return 1; }
  got=$(get_weights) || { log "set_weights $*: could not read the weights back"; return 1; }
  [[ $got == "$*" ]] || { log "set_weights $*: Caddy runs '$got'"; return 1; }
  log "weights now $*"
}

# start_canary <image>: put an image into svcdesk-canary, the one command R-14 allows for it. Only svcdesk-canary is
# recreated; it keeps whatever weight Caddy gives it (put it at 0 first). Waits until the new container answers
# /health. Your own requests to svcdesk-canary are not the users' (R-14), but a search you send counts towards the
# hang's onset like any other (RELEASE-SPEC.md R-30).
start_canary() {
  local image=$1 i
  CANARY_IMAGE=$image docker compose up -d --no-deps --wait svcdesk-canary >&2 \
    || { log "start_canary: compose could not start svcdesk-canary with $image"; return 1; }
  for i in $(seq 1 30); do
    if stack_curl -fsS --max-time 2 http://svcdesk-canary:8080/health >/dev/null 2>&1; then
      log "svcdesk-canary runs $image"
      return 0
    fi
    sleep 1
  done
  log "start_canary: svcdesk-canary did not answer /health within 30 s"
  return 1
}

# --- Prometheus -----------------------------------------------------------------------------------------------------
# prom_query <PromQL> [<time>]: one instant query against your Prometheus, evaluated now or at <time> (Unix seconds).
# The query must return exactly one number (use sum(...) around a vector). Prints it and returns:
#   0  a number (possibly +Inf);
#   1  Prometheus did not answer, refused the query, or returned more than one series;
#   2  NO DATA: an empty result, or NaN (0 divided by 0: nothing to count yet).
# 2 is not a pass and not a failure: what it means for your gate is your decision (the empty-data case, R-28).
# Under set -e, call it inside `if` or with `||`, never bare:
#   if share=$(prom_query "$q"); then ...; else rc=$?; ...; fi
# Two numbers that belong together - a count and its 5xx or its le bucket - must come from the same scrape: read them
# in one query, or give every query of one look the same <time>, a second or two in the past (trap 4):
#   at=$(( $(now_s) - 2 )); n=$(prom_query "$q_all" "$at") && bad=$(prom_query "$q_5xx" "$at") || ...
prom_query() {
  local body n value
  local -a at=()
  [[ -n ${2:-} ]] && at=(--data-urlencode "time=$2")
  body=$(curl -sS --fail-with-body --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" --data-urlencode "query=$1" \
    ${at[@]+"${at[@]}"} 2>&1) \
    || { log "prom_query: no answer from $PROMETHEUS_URL, or an error: ${body:0:300}"; return 1; }
  [[ $(jq -r '.status' <<<"$body" 2>/dev/null) == success ]] \
    || { log "prom_query: ${body:0:300}"; return 1; }
  case $(jq -r '.data.resultType' <<<"$body") in
    scalar) value=$(jq -r '.data.result[1]' <<<"$body") ;;
    vector)
      n=$(jq '.data.result | length' <<<"$body")
      (( n == 0 )) && return 2
      (( n == 1 )) || { log "prom_query: $n series, expected one (aggregate with sum): $1"; return 1; }
      value=$(jq -r '.data.result[0].value[1]' <<<"$body") ;;
    *) log "prom_query: a range or string result, expected one number: $1"; return 1 ;;
  esac
  [[ $value == NaN ]] && return 2
  printf '%s\n' "$value"
}

# --- the change record (R-23, R-24, R-27) ---------------------------------------------------------------------------
# Your decisions about this change, the same for every run. The record check accepts only the values listed.
CHANGE_TYPE=standard             # standard | normal | emergency
RISK=low                        # low | medium | high
ROLLBACK_PLAN="Reset routing weights to 100 0 0 via Caddy admin API (or set flag svcdesk-2-1 to 0% off via flagd); svcdesk-stable 2.0.0 remains running throughout and absorbs 100% of traffic immediately."

STABLE_IMAGE=$(jq -r '.services["svcdesk-stable"].image // empty' <<<"$STACK_JSON")
[[ -n $STABLE_IMAGE ]] || die "the stack has no service svcdesk-stable (R-01)"

ACTIONS=()
RECORD_WRITTEN=0

# yaml_str <text>: a quoted YAML string (a JSON string is one).
yaml_str() { jq -Rn --arg s "$1" '$s'; }

# record_action <autonomy> <what the script did> [<approval>]: one entry of `actions`, stamped now. The autonomy
# ladder of Lecture 6: read-only, suggest, approve-then-act, closed-loop. approve-then-act needs the approval that
# existed before the run (a change ticket, a CAB decision): nobody can approve during it (R-24).
record_action() {
  local autonomy=$1 text=$2 approval=${3:-} entry
  case $autonomy in
    read-only|suggest|approve-then-act|closed-loop) ;;
    *) die "record_action: autonomy '$autonomy' is not one of read-only, suggest, approve-then-act, closed-loop" ;;
  esac
  entry="{at: $(now_utc), action: $(yaml_str "$text"), autonomy: $autonomy"
  if [[ $autonomy == approve-then-act ]]; then
    [[ ${#approval} -ge 5 ]] || die "record_action: approve-then-act needs the approval it acts on (R-24)"
    entry+=", approval: $(yaml_str "$approval")"
  fi
  ACTIONS+=("$entry}")
  log "action [$autonomy] $text"
}

# record_body: the prose below the front matter, read by the lecturer (R-27). Write yours: it is the same reasoning
# for every run, and you may add what this run saw (the variables of the script are in scope).
record_body() {
  cat <<'EOF'
# Change record

## Why this change type

This is a standard change under ITIL 4: a low-risk, pre-authorised change whose procedure is fixed before the run
and whose authorisation is the merge of this process into the repository, not a decision taken while it runs. What
changes is one container's image - svcdesk-canary - behind Caddy on edge; the stable build 2.0.0 keeps running and
keeps every weight unless the gate explicitly gives the candidate a share. The procedure is well understood: the
weights go from 100/0 through a shadow and two small weighted steps to 100/0 or 0/100, the gate reads the same two
Lab 3 SLIs on the canary track, and every action is automatic and idempotent. It would be a normal change instead
if the plan changed materially - a new first step above 20 %, a different candidate family, a different SLO, or a
change to edge or the proxy configuration rather than to one service's image - or if this procedure had never been
seen to roll a bad candidate back in practice. It would be an emergency change only to stop an active incident, and
then the same gate would lose its meaning: an emergency release is authorised by the incident, not by the evidence.

## Risk and what bounds it

A user can meet a bad candidate only from the first weighted step; during the shadow step the mirror's answers are
discarded, so a bad candidate costs nothing there and is caught before any user is answered. The cost of a bad
candidate that reaches users is bounded by Lecture 6's c + R * w * q * D. c is the failures the gate needs before it
fails: 5 canary 5xx for availability and 6 searches slower than 0.125 s for latency; R is the traffic's 40 searches
a second; w is the canary's share of the user answers; q is the bad share of the candidate's searches; D is the
reaction delay, about 12 s (one scrape, one look of the 5 s interval, the admin call). In the shadow phase w is 0
for users, so the worst case is 0 whatever q is, however bad the candidate; the gate sees about 600 canary searches
in 15 s, and a hang - which answers at most 120 searches and then stops - is caught by the throughput floor
(0.25 x 40 x 15 = 150 searches per 15 s) before it can ever reach the 150 searches a shadow pass needs. At the first
weighted step w = 0.10 and q = 0.30, so 5 + 40 x 0.10 x 0.30 x 12 is about 19 failures for the errors or slow
candidate. At w = 0.50 the same arithmetic gives 40 x 0.50 x 1 x 12 = 240 for a hang that somehow started there,
which is why the shadow runs first, why the first step is at most 20 %, and why the gate looks every 5 s with a 15 s
throughput window. The second bound is the deadline: timeout 170 s is shorter than the runner's kill at 180 s, so a
gate still undecided rolls back and writes its record instead of being killed without an outcome. What is left
unbounded: a candidate whose failures stay under the thresholds, the 5xx share the stable build itself produces,
and anything the gate cannot observe - a held search is never recorded, which is exactly why throughput, not only
the two SLIs, is the signal.

## The actions and their autonomy

Reading Prometheus is read-only: it changes nothing, and it is recorded as such in every phase. Starting the
candidate in svcdesk-canary at weight 0, switching the weights, stepping the flag, promoting and rolling back are
closed-loop: the script decides from its own readings and acts, with nobody at the keyboard, and it can always put
the weights back to 100/0 because the stable build never stopped. No action is suggest or approve-then-act: the
pre-authorisation is the change classification above and the gate, not an approval obtained during the run, and
R-12's stdin at end-of-file means there is nobody to ask. If this were not a course lab, I would still keep the
weight changes closed-loop but put a person on the other side of the first weighted step for a new image family -
an approve-then-act with a ticket that existed before the run - and I would keep the rollback automatic in every
case, because waiting for an approval to stop a bad candidate spends the users' error budget.
EOF
}

# write_record <promoted|rolled-back> <reason>: $RELEASE_RECORD_DIR/CHANGE.md with R-23's front matter.
write_record() {
  local outcome=$1 reason=$2 finished a
  finished=$(now_utc)
  case $CHANGE_TYPE in standard|normal|emergency) ;; *) log "WARNING: change_type '$CHANGE_TYPE' is not standard, normal or emergency" ;; esac
  case $RISK in low|medium|high) ;; *) log "WARNING: risk '$RISK' is not low, medium or high" ;; esac
  (( ${#ROLLBACK_PLAN} >= 20 )) || log "WARNING: rollback_plan is shorter than 20 characters"
  (( ${#reason} >= 10 )) || log "WARNING: reason is shorter than 10 characters"
  (( ${#ACTIONS[@]} >= 3 )) || log "WARNING: ${#ACTIONS[@]} actions recorded; R-24 wants at least three"
  mkdir -p "$RELEASE_RECORD_DIR"
  {
    echo "---"
    echo "lab6_change:"
    echo "  id: CHG-${STARTED//[-:]/}"
    echo "  candidate: $(yaml_str "$CANDIDATE")"
    echo "  stable: $(yaml_str "$STABLE_IMAGE")"
    echo "  strategy: $RELEASE_STRATEGY"
    echo "  change_type: $CHANGE_TYPE"
    echo "  risk: $RISK"
    echo "  rollback_plan: $(yaml_str "$ROLLBACK_PLAN")"
    echo "  started: $STARTED"
    echo "  finished: $finished"
    echo "  outcome: $outcome"
    echo "  reason: $(yaml_str "$reason")"
    echo "  actions:"
    for a in "${ACTIONS[@]}"; do
      echo "    - $a"
    done
    echo "---"
    record_body
  } >"$RELEASE_RECORD_DIR/CHANGE.md"
  RECORD_WRITTEN=1
  log "record: $RELEASE_RECORD_DIR/CHANGE.md"
}

# finish <promoted|rolled-back> <reason>: write the record and exit 0 or 3 (R-15). Call it only once the routing it
# reports is in place. In a canary run it checks Caddy first - promoted: every upstream but svcdesk-canary at 0;
# rolled back: svcdesk-canary at 0 - and exits 1, a run without an outcome, when the weights disagree.
finish() {
  local outcome=$1 reason=$2 weights canary others
  case $outcome in promoted|rolled-back) ;; *) die "finish: the outcome is promoted or rolled-back, not '$outcome'" ;; esac
  if [[ $RELEASE_STRATEGY == canary ]]; then
    weights=$(weights_by_upstream) || die "finish: could not read Caddy's weights"
    canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
    others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
    if [[ $outcome == promoted ]] && ! (( ${canary:-0} > 0 && others == 0 )); then
      die "finish promoted, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the stable build still takes requests"
    fi
    if [[ $outcome == rolled-back ]] && (( ${canary:-0} != 0 )); then
      die "finish rolled-back, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the candidate still takes requests"
    fi
  fi
  write_record "$outcome" "$reason"
  log "outcome: $outcome - $reason ($(elapsed_s) s)"
  if [[ $outcome == promoted ]]; then exit 0; else exit 3; fi
}

on_exit() {
  local rc=$?
  if (( RECORD_WRITTEN == 0 )); then
    log "exited with status $rc before finish: no record, no outcome (R-15, R-23)"
  fi
}
trap on_exit EXIT

log "candidate $CANDIDATE, stable $STABLE_IMAGE, strategy $RELEASE_STRATEGY"
log "config: SLO window $SLO_WINDOW; availability $AVAILABILITY_OBJECTIVE (max burn $AVAILABILITY_MAX_BURN);" \
    "latency $LATENCY_OBJECTIVE under ${LATENCY_THRESHOLD_S}s (max burn $LATENCY_MAX_BURN);" \
    "min_requests $MIN_REQUESTS; interval ${INTERVAL_S}s; timeout ${TIMEOUT_S}s;" \
    "steps ${STEP_WEIGHTS[*]} % for ${STEP_MIN_S[*]} s"
log "Prometheus $PROMETHEUS_URL; Caddy admin ${CADDY_ADMIN_URL:-via docker compose exec $CADDY_SERVICE}"

# =====================================================================================================================
# The gate (RELEASE-SPEC.md R-09, R-10, R-15, R-19 to R-22, R-30, R-31)
# =====================================================================================================================
# Thresholds from deploy.config.yaml (R-11): a phase fails when a bad share exceeds max_burn_rate x (1 - objective).
AVAIL_THRESH=$(calc "$AVAILABILITY_MAX_BURN * (1 - $AVAILABILITY_OBJECTIVE)")
LAT_THRESH=$(calc "$LATENCY_MAX_BURN * (1 - $LATENCY_OBJECTIVE)")
log "gate thresholds: 5xx share > $AVAIL_THRESH, share slower than ${LATENCY_THRESHOLD_S}s > $LAT_THRESH"

# Stretch 1/2 declarations, read without cfg() so that a null `shadow:` or `flag:` is not an error.
SHADOW_TOOL=$(yq -r '.lab6_deploy.shadow.tool // ""' "$CONFIG_FILE" 2>/dev/null || true)
SHADOW_MIN_REQUESTS=$MIN_REQUESTS
SHADOW_MIN_S=15
if [[ -n $SHADOW_TOOL ]]; then
  SHADOW_MIN_REQUESTS=$(cfg shadow.min_requests)
fi
FLAG_NAME=$(yq -r '.lab6_deploy.flag.name // ""' "$CONFIG_FILE" 2>/dev/null || true)
FLAG_PERCENTS=()
FLAG_MIN_S=()
if [[ -n $FLAG_NAME ]]; then
  mapfile -t FLAG_PERCENTS < <(yq '.lab6_deploy.flag.steps[].percent' "$CONFIG_FILE")
  mapfile -t flag_durations < <(yq '.lab6_deploy.flag.steps[].min_duration' "$CONFIG_FILE")
  for d in "${flag_durations[@]}"; do
    FLAG_MIN_S+=("$(dur_seconds "$d")")
  done
fi

# The Caddyfile's lb_policy names one weight per upstream. Stretch 1 adds a third (shadow); `route` fills it with 0.
WEIGHT_SLOTS=$(grep -oE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" | awk '{ print NF - 1 }')
[[ ${WEIGHT_SLOTS:-0} -ge 2 ]] || die "cannot count the upstreams in the Caddyfile's weighted_round_robin line"
# route <stable> <canary>: the weights with the shadow upstream (if any) at 0.
route() {
  if (( WEIGHT_SLOTS >= 3 )); then
    set_weights "$1" "$2" 0
  else
    set_weights "$1" "$2"
  fi
}

# --- Prometheus selectors -----------------------------------------------------------------------------------------
# In a flag run only the searches with the flag on exercise the candidate (R-31): the gate reads those series.
SELECTOR='job="svcdesk", track="canary", http_route="/kb/search"'
if [[ $RELEASE_STRATEGY == flag ]]; then
  SELECTOR+=', feature_flag_variant="on"'
fi
Q_TOTAL="sum(http_server_request_duration_seconds_count{$SELECTOR} or vector(0))"
Q_5XX=$(printf 'sum(http_server_request_duration_seconds_count{%s, http_response_status_code=~"5.."} or vector(0))' "$SELECTOR")
Q_FAST=$(printf 'sum(http_server_request_duration_seconds_bucket{%s, le="%s"} or vector(0))' "$SELECTOR" "$LATENCY_THRESHOLD_S")
Q_RATE15=$(printf 'sum(increase(http_server_request_duration_seconds_count{%s}[15s]) or vector(0))' "$SELECTOR")

# query_num <PromQL> <time> <variable>: a number (0 for no data), or failure after one retry. Under set -e, always
# call it with `||` and decide what a persistent failure means.
query_num() {
  local q=$1 ts=$2 name=$3 val rc
  val=$(prom_query "$q" "$ts") && { printf -v "$name" '%s' "$val"; return 0; }
  rc=$?
  (( rc == 2 )) && { printf -v "$name" '%s' 0; return 0; }
  sleep 1
  val=$(prom_query "$q" "$ts") && { printf -v "$name" '%s' "$val"; return 0; }
  rc=$?
  (( rc == 2 )) && { printf -v "$name" '%s' 0; return 0; }
  return 1
}

# --- one phase of measurement --------------------------------------------------------------------------------------
# evaluate_phase <label> <expected searches/s> <min searches> <min seconds>
#   0 = pass, 1 = fail; sets VERDICT_REASON.
# The counters are cumulative and the canary is not recreated during the run, so the phase reads its own start
# values once and compares deltas. Every query of one look uses the same <time>, 2 s ago, so a count and its 5xx or
# le bucket come from the same scrape. A 15 s `increase` is the second signal: a hang adds nothing to any counter
# after its onset, and only throughput can see that. 15 s is the shortest window that still holds two or three
# scrapes at a 5 s scrape interval; a shorter one reads empty at a phase boundary and fails an honest candidate.
evaluate_phase() {
  local label=$1 expected_rps=$2 min_req=$3 min_dur=$4
  local at tot0 err0 fast0 tot err fast rate15 dn derr dfast dslow elapsed
  local tot_5s_ago=-1 tot_10s_ago=-1   # the total at the previous two looks, for the 10 s stall detector
  at=$(( $(now_s) - 2 ))
  query_num "$Q_TOTAL" "$at" tot0 \
    || { VERDICT_REASON="$label: Prometheus did not answer the canary's total count"; return 1; }
  query_num "$Q_5XX" "$at" err0 \
    || { VERDICT_REASON="$label: Prometheus did not answer the canary's 5xx count"; return 1; }
  query_num "$Q_FAST" "$at" fast0 \
    || { VERDICT_REASON="$label: Prometheus did not answer the canary's fast bucket"; return 1; }
  log "$label: baseline at ${at}: ${tot0} searches, ${err0} 5xx, ${fast0} at or under ${LATENCY_THRESHOLD_S}s"
  record_action read-only "read the $label baseline from Prometheus: ${tot0} canary searches, ${err0} 5xx, ${fast0} at or under ${LATENCY_THRESHOLD_S}s"

  local t0
  t0=$(now_s)
  while :; do
    sleep "$INTERVAL_S"
    elapsed=$(( $(now_s) - t0 ))
    at=$(( $(now_s) - 2 ))
    query_num "$Q_TOTAL" "$at" tot \
      || { VERDICT_REASON="$label: Prometheus stopped answering the canary's total count"; return 1; }
    query_num "$Q_5XX" "$at" err \
      || { VERDICT_REASON="$label: Prometheus stopped answering the canary's 5xx count"; return 1; }
    query_num "$Q_FAST" "$at" fast \
      || { VERDICT_REASON="$label: Prometheus stopped answering the canary's fast bucket"; return 1; }
    query_num "$Q_RATE15" "$at" rate15 || rate15=0

    if check "$tot < $tot0"; then
      VERDICT_REASON="$label: the canary's counters went backwards (the container restarted); the candidate is not stable"
      return 1
    fi
    # A total that has not moved for two full looks (10 s at the 5 s interval) means no search completed at all:
    # the candidate is frozen, whatever its old count or its 15 s rate says. This catches a hang about 5 s sooner
    # than the 15 s throughput window (10 s instead of 15 s of exposure) and cannot fire on an honest candidate,
    # which completes ~40 searches every 10 s even in a 10 % step of the 40 rps load.
    if (( elapsed >= 15 )) && [[ $tot_10s_ago != -1 ]] && check "$tot <= $tot_10s_ago"; then
      VERDICT_REASON="$label: canary throughput stalled (0 searches completed in the last 10 s; hang detected)"
      return 1
    fi
    tot_10s_ago=$tot_5s_ago
    tot_5s_ago=$tot
    dn=$(calc "$tot - $tot0")
    derr=$(calc "$err - $err0")
    dfast=$(calc "$fast - $fast0")
    dslow=$(calc "$dn - $dfast")

    # Fail on a bad share once there is enough evidence to tell it from the honest floor: at least 5 5xx and the
    # share above the burn-rate threshold, or at least 6 slow searches and the share above its threshold.
    if check "$dn >= 20"; then
      if check "$derr >= 5" && check "$derr / $dn > $AVAIL_THRESH"; then
        VERDICT_REASON=$(printf '%s: availability failed - %s of %s canary searches were 5xx (%.2f %%), above the %.2f %% threshold' \
          "$label" "${derr%.*}" "${dn%.*}" "$(calc "100 * $derr / $dn")" "$(calc "100 * $AVAIL_THRESH")")
        return 1
      fi
      if check "$dslow >= 6" && check "$dslow / $dn > $LAT_THRESH"; then
        VERDICT_REASON=$(printf '%s: latency failed - %s of %s canary searches were slower than %ss (%.2f %%), above the %.2f %% threshold' \
          "$label" "${dslow%.*}" "${dn%.*}" "$LATENCY_THRESHOLD_S" "$(calc "100 * $dslow / $dn")" "$(calc "100 * $LAT_THRESH")")
        return 1
      fi
    fi

    # A hang answers at most 120 searches and then stops being observed: its 5xx share stays 0 and its latency share
    # stays 0, so only throughput reveals it. Below a quarter of the rate the weight predicts over the last 15 s,
    # the candidate has stopped taking searches.
    if (( elapsed >= 15 )) && check "$rate15 < 0.25 * $expected_rps * 15"; then
      VERDICT_REASON=$(printf '%s: canary throughput stalled - %s searches arrived in the last 15 s, about %s expected (hang detected)' \
        "$label" "${rate15%.*}" "$(calc "15 * $expected_rps")")
      return 1
    fi

    # Pass once the phase has run its min_duration, has seen min_requests searches, and at least half of what the
    # weight predicts arrived in the last 15 s: a candidate that stopped shortly before cannot pass on its old count.
    if (( elapsed >= min_dur )) && check "$dn >= $min_req" \
        && check "$rate15 >= 0.5 * $expected_rps * 15"; then
      VERDICT_REASON=$(printf '%s passed: %s canary searches in %ss, %s 5xx, %s slower than %ss, %s in the last 15 s' \
        "$label" "${dn%.*}" "$elapsed" "${derr%.*}" "${dslow%.*}" "$LATENCY_THRESHOLD_S" "${rate15%.*}")
      log "$VERDICT_REASON"
      return 0
    fi

    if check "$(time_left_s) <= 5"; then
      VERDICT_REASON="$label: the ${TIMEOUT_S}s deadline came before the phase could pass (${dn} of ${min_req} searches, ${elapsed}s)"
      return 1
    fi
    log "$label: ${dn} searches (${min_req} needed), ${derr} 5xx, ${dslow} slow, ${rate15} in the last 15 s; waiting"
  done
}

# set_flag_percent <0-100>: Stretch 2's helper, pasted from stretch/flagd/set-flag.sh. Writes a fresh flags.json
# (world-readable, so flagd can read it) and copies it into the container; flagd notices within about a second.
set_flag_percent() {
  local p=$1 f
  [[ $p =~ ^[0-9]+$ ]] && (( p <= 100 )) || die "set_flag_percent: '$p' is not a whole number from 0 to 100"
  f=$(mktemp)
  jq -n --argjson p "$p" '{flags: {"svcdesk-2-1": {state: "ENABLED", variants: {on: true, off: false},
    defaultVariant: "off", targeting: {fractional: [["on", $p], ["off", (100 - $p)]]}}}}' >"$f"
  chmod 644 "$f"
  if ! docker compose cp "$f" flagd:/etc/flagd/flags.json >/dev/null 2>&1; then
    rm -f "$f"
    log "set_flag_percent $p: docker compose cp into flagd failed"
    return 1
  fi
  rm -f "$f"
  log "flag svcdesk-2-1 on for $p % of searches"
}

# rollback <reason>: put the routing back and finish. The stable build never stopped, so this is one admin call.
rollback() {
  local reason=$1
  if [[ $RELEASE_STRATEGY == flag ]]; then
    set_flag_percent 0 || log "rollback: set_flag_percent 0 failed"
    record_action closed-loop "set flag $FLAG_NAME off for every search (roll back)"
  fi
  route 100 0 || die "rollback: could not set the weights to 100/0"
  record_action closed-loop "set weights 100/0 (roll back): svcdesk-stable 2.0.0 serves every user request again"
  finish rolled-back "$reason"
}

start_canary "$CANDIDATE" || die "the candidate did not start"
record_action closed-loop "start svcdesk-canary with $CANDIDATE at weight 0"

VERDICT_REASON=""
if [[ $RELEASE_STRATEGY == canary ]]; then
  if [[ -n $SHADOW_TOOL ]]; then
    log "shadow pre-gate: weights 0/0/100 - users are served by 2.0.0 through $SHADOW_TOOL, which mirrors a copy of every search to the candidate"
    set_weights 0 0 100 || die "could not switch the weights to the shadow (0/0/100)"
    record_action closed-loop "set weights 0/0/100: every user request is served by svcdesk-stable through the $SHADOW_TOOL shadow, which mirrors a copy of it to the candidate and discards the answer"
    evaluate_phase "shadow ($SHADOW_TOOL, no user answers)" 40 "$SHADOW_MIN_REQUESTS" "$SHADOW_MIN_S" \
      || rollback "$VERDICT_REASON"
    record_action read-only "the shadow passed: the candidate answered the mirrored searches without a bad share, and no user request had reached it"
  fi

  for (( i = 0; i < ${#STEP_WEIGHTS[@]}; i++ )); do
    w=${STEP_WEIGHTS[i]}
    stable_w=$(( 100 - w ))
    log "canary step $(( i + 1 ))/${#STEP_WEIGHTS[@]}: weights ${stable_w}/${w} for at least ${STEP_MIN_S[i]}s"
    route "$stable_w" "$w" || die "could not set the weights to ${stable_w}/${w}"
    record_action closed-loop "set weights ${stable_w}/${w}: ${w} % of user requests reach the candidate, ${stable_w} % stay on 2.0.0"
    evaluate_phase "canary step $(( i + 1 )) (${w} %)" "$(calc "40 * $w / 100")" "$MIN_REQUESTS" "${STEP_MIN_S[i]}" \
      || rollback "$VERDICT_REASON"
  done

  route 0 100 || die "could not promote the candidate (0/100)"
  record_action closed-loop "set weights 0/100: the candidate serves every user request (promote)"
  finish promoted "the candidate passed the shadow pre-gate and every weighted step within the gate thresholds"
else
  [[ -n $FLAG_NAME ]] || die "RELEASE_STRATEGY=flag, but $CONFIG_FILE declares no flag (R-31)"
  set_flag_percent 0 || die "could not turn $FLAG_NAME off"
  record_action closed-loop "set flag $FLAG_NAME off: the candidate serves 2.0.0's path on every search (dark)"
  route 0 100 || die "could not put the candidate at 100 % behind the dark flag (0/100)"
  record_action closed-loop "set weights 0/100: every user request goes to the candidate, which is dark (flag off)"
  sleep 2

  for (( i = 0; i < ${#FLAG_PERCENTS[@]}; i++ )); do
    p=${FLAG_PERCENTS[i]}
    min_req=$(( MIN_REQUESTS * p / 100 ))
    (( min_req < 20 )) && min_req=20
    # Stretch 2 / R-30: a hang candidate answers k in [20, 120] flag-on searches and then stops. The first flag
    # step is 10 % of the load (about 4 searches/s), so requiring 125 searches there means a hang can never reach
    # the count a pass needs: it freezes at dn = k <= 120 while the throughput floor and the 10 s stall detector
    # fail the step, and traffic is still only at 10 %. An honest candidate reaches 125 at ~4 rps in ~31 s, inside
    # the step's 35 s min_duration.
    if (( i == 0 && min_req < 125 )); then min_req=125; fi
    set_flag_percent "$p" || die "could not set $FLAG_NAME on for $p % of searches"
    record_action closed-loop "set flag $FLAG_NAME on for $p % of searches"
    evaluate_phase "flag step $(( i + 1 )) (${p} %)" "$(calc "40 * $p / 100")" "$min_req" "${FLAG_MIN_S[i]}" \
      || rollback "$VERDICT_REASON"
  done

  set_flag_percent 100 || die "could not set $FLAG_NAME on for every search"
  record_action closed-loop "set flag $FLAG_NAME on for 100 % of searches (promote)"
  finish promoted "the candidate passed every flag step within the gate thresholds; the flag is on for every search and the candidate serves every user request"
fi
