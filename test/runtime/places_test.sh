#!/usr/bin/env bash
#
# places_test.sh - several organisations on one host, one number of jobs at a
# time (PLACES in lib.sh): gha-places, gha-jitconfig, gha-jitreap, the wrapper
# and the job hook, driven as shipped, together, through whole stories.
#
# What stands in for a box, beyond harness.sh:
#   - GitHub: a curl that keeps its registrations as files, checks the token of
#     each request, and answers as GitHub does. A deletion: 204, 404, or 422
#     while the runner has a job. Labels: those given with the registration are
#     read-only for ever, and only the others can be set (200, 404 without a
#     registration) or taken away. gh_down <org> takes it away for one.
#   - systemd: up, over and systemd_settles start and end a unit's cycle the
#     way it does, running the real ExecStartPre, ExecStop and ExecStopPost
#     helpers.
#   - time: a file with the seconds since the boot (RUNNER_UPTIME_FILE), and a
#     sleep that moves it. A story of an hour takes no hour.
#
# Run from anywhere:  bash test/runtime/places_test.sh   (or: make test)

# shellcheck source=harness.sh
. "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/harness.sh"

if ! command -v jq >/dev/null; then
  pass "skipped: jq is not installed"; finish
fi

new_box

# The service's own functions, called one look at a time.
# shellcheck source=../../roles/runner_github/files/gha-places.sh
. "${GITHUB_FILES}/gha-places.sh"
ensure_root_dir() { mkdir -p "$1"; }
chgrp() { printf '%s\n' "$*" >> "$BOX/state/chgrp.log"; }
runner_uid() { printf '%s\n' "$(( 70000 + $1 ))"; }

# Everything below deletes and kills only inside these two. Neither may ever be
# empty: without a scratch directory this file stops here.
[[ -d "${WORK:-}" && "${BOX:-}" == "${WORK}/box" ]] || { fail "places_test.sh" "there is no scratch box"; exit 1; }
RUN="${BOX}/run/gha-runner"
readonly WORK BOX RUN
ORGS=(your-org second-org third-org fourth-org)

# ---- the box ---------------------------------------------------------------

# places_box <places> <organisations> [KEY=VALUE...] - a host where the
# organisations have a runner each in every place, all of them in service
places_box() {
  local p="$1" orgs="$2" k n org runners
  shift 2
  new_box RUNNER_PLACES="$p" RUNNER_COUNT="$(( p * orgs ))" RUNNER_UPTIME_FILE="$BOX/state/uptime" "$@"
  mkdir -p "$BOX/state/gh" "$BOX/etc/github-runner/registrations" "$BOX/var/lib/runner-hardening/registered"
  printf '1000.00 0.00\n' > "$BOX/state/uptime"
  cat > "$BOX/etc/github-runner/env" <<'EOT'
GHA_SCOPE="org"
GHA_ORG="your-org"
GHA_REPO=""
GHA_GROUP_ID="1"
GHA_LABELS="self-hosted"
GHA_HEAVY_RUNNERS="1"
RUNNER_NAME_PREFIX="build-01"
EOT
  printf 'fixture-token-placeholder-your-org' > "$BOX/etc/github-runner/pat"
  for (( k = 0; k < orgs; k++ )); do
    org="${ORGS[$k]}"; runners=""
    for (( n = k * p + 1; n <= (k + 1) * p; n++ )); do
      runners+="${n} "
      printf '%s\n' "$org" > "$BOX/var/lib/runner-hardening/registered/gha${n}"
      mkdir -p "$BOX/opt/actions-runner/${n}/_diag"
      : > "$BOX/opt/actions-runner/${n}/.env"
    done
    if (( k == 0 )); then
      printf 'GHA_RUNNERS="%s"\n' "${runners% }" > "$BOX/etc/github-runner/registrations/main"
    else
      cat > "$BOX/etc/github-runner/registrations/${org}.env" <<EOT
GHA_SCOPE="org"
GHA_ORG="${org}"
GHA_REPO=""
GHA_GROUP_ID="1"
GHA_LABELS="self-hosted"
GHA_RUNNERS="${runners% }"
EOT
      printf 'fixture-token-placeholder-%s' "$org" > "$BOX/etc/github-runner/registrations/${org}.pat"
    fi
  done
  github_double; systemctl_double; df_double
  service_starts
}

github_double() {
  cat > "$BOX/bin/curl" <<'EOF'
#!/usr/bin/env bash
# GitHub, as far as these scripts know it
state="${STANDIN_STATE:?}"; m=GET; out=""; token=""; code_only=0
. "${state}/curl-request"
url="$address"
while (( $# )); do
  case "$1" in
    -X) m="$2"; shift ;; -o) out="$2"; shift ;; -w) code_only=1; shift ;;
    -D|-d|--config|--max-time) shift ;;
    -H) [[ "$2" == @* ]] && token=$(sed -n 's/^Authorization: Bearer //p' "${2#@}"); shift ;;
  esac
  shift
done
org="${url#*/orgs/}"; org="${org%%/*}"; id="${url##*/runners/}"; id="${id%%\?*}"
answer() { # <code> <body>
  printf '%s %s %s -> %s\n' "$m" "$org" "$id" "$1" >> "${state}/api.log"
  if [[ -n "$out" ]]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi
  (( code_only )) && printf '%s' "$1"
  [[ "$1" == 2* ]] || (( code_only )) || exit 22
  exit 0
}
if [[ -e "${state}/down.${org}" ]]; then
  printf '%s %s %s -> down\n' "$m" "$org" "$id" >> "${state}/api.log"
  exit 28
fi
if [[ -e "${state}/refuses.${org}" ]]; then answer 403 '{}'; fi
[[ "$token" == "fixture-token-placeholder-${org}" ]] || { echo "${org} got ${token}" >> "${state}/wrong-token.log"; answer 401 '{}'; }
case "$m" in
  POST)
    name=$(jq -r .name <<<"$body")
    grep -qsx "name=${name}" "${state}"/gh/*."$org" && answer 409 '{"message":"Already exists"}'
    n=$(( $(cat "${state}/last-id" 2>/dev/null || echo 100) + 1 )); echo "$n" > "${state}/last-id"
    printf 'name=%s\nfixed=%s\n' "$name" "$(jq -c .labels <<<"$body")" > "${state}/gh/${n}.${org}"
    printf '%s\n' "$name" >> "${state}/names.log"
    [[ -x "${state}/after-post" ]] && "${state}/after-post"
    answer 201 "{\"encoded_jit_config\":\"fixture-jit-placeholder\",\"runner\":{\"id\":${n}}}" ;;
  PUT|DELETE)
    f="${state}/gh/${id%/labels}.${org}"
    [[ -e "$f" ]] || answer 404 '{}'
    if [[ "$id" == */labels ]]; then
      sed -i '/^labels=/d' "$f"
      if [[ "$m" == PUT ]]; then printf 'labels=%s\n' "$(jq -c .labels <<<"$body")" >> "$f"; fi
      [[ -x "${state}/after-labels" ]] && "${state}/after-labels"
      answer 200 '{"labels":[]}'
    fi
    grep -qx busy "$f" && answer 422 '{"message":"is currently running a job and cannot be deleted"}'
    rm -f "$f"
    answer 204 '' ;;
  GET)
    [[ "$url" == *"page=1" ]] || answer 200 '{"runners":[]}'
    list=$(for f in "${state}"/gh/*."$org"; do [[ -e "$f" ]] || continue
      i="${f##*/}"; jq -nc --arg n "$(sed -n 's/^name=//p' "$f")" --argjson i "${i%%.*}" \
        --argjson f "$(sed -n 's/^fixed=//p' "$f")" --argjson l "$(sed -n 's/^labels=//p' "$f" | grep . || echo '[]')" \
        '{id:$i,name:$n,status:"online",labels:([$f[]|{name:.,type:"read-only"}]+[$l[]|{name:.,type:"custom"}])}'; done | jq -sc '{runners:.}')
    answer 200 "$list" ;;
esac
EOF
  chmod 0755 "$BOX/bin/curl"
}
# How full every disk is: state/disk, or 10%. One line in df.log for each look.
df_double() {
  cat > "$BOX/bin/df" <<'EOF'
#!/usr/bin/env bash
echo "${*: -1}" >> "${STANDIN_STATE}/df.log"
printf 'Use%%\n %s%%\n' "$(cat "${STANDIN_STATE}/disk" 2>/dev/null || echo 10)"
EOF
  chmod 0755 "$BOX/bin/df"
}
gh_down() { : > "$BOX/state/down.$1"; }
gh_up()   { rm -f "$BOX/state/down.$1" "$BOX/state/refuses.$1"; }
gh_refuses() { : > "$BOX/state/refuses.$1"; }
api()     { cat "$BOX/state/api.log" 2>/dev/null; }
count_api() { grep -c "$1" "$BOX/state/api.log" 2>/dev/null || true; }

# The harness's systemctl, but a try-restart is left for systemd_settles.
systemctl_double() {
  mv "$BOX/bin/systemctl" "$BOX/bin/systemctl.harness"
  cat > "$BOX/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "try-restart" ]]; then echo "${*: -1}" >> "${STANDIN_STATE}/restarts"; fi
exec "${0}.harness" "$@"
EOF
  chmod 0755 "$BOX/bin/systemctl"
}

unit()  { printf 'gha-runner@%s.service\n' "$1"; }
sub()   { cat "$BOX/state/props/$(unit "$1").SubState" 2>/dev/null; }
rests() { exists "$RUN/$1.rest"; }
queued() { # <n> -> does GitHub give runner n jobs? With a registration, and with labels.
  local id; id=$(cat "$RUN/$1.id" 2>/dev/null)
  if [[ -n "$id" ]] && grep -qs '^labels=' "$BOX/state/gh/${id}".*; then echo yes; else echo no; fi
}
registered() { # <n> -> has it a registration at all?
  local id; id=$(cat "$RUN/$1.id" 2>/dev/null)
  if [[ -n "$id" ]] && compgen -G "$BOX/state/gh/${id}.*" >/dev/null; then echo yes; else echo no; fi
}
queues() { local n out=""; for (( n = 1; n <= RUNNER_COUNT; n++ )); do out+="$(queued "$n") "; done; printf '%s\n' "${out% }"; }
now()     { cut -d. -f1 "$BOX/state/uptime"; }
advance() { printf '%s.00 0.00\n' "$(( $(now) + $1 ))" > "$BOX/state/uptime"; }

# ---- the service -----------------------------------------------------------

# service_starts - as systemd starts it, again too: what it knew is only on /run
# shellcheck disable=SC2034  # gha-places' own state
service_starts() {
  UIDS=(); W_PID=(); W_START=(); W_INV=(); TOLD=(); WRITTEN=()
  DOOR=(); HOLDER=(); INV=(); START=(); SINCE=(); LAST=(); TURN_END=(); GONE=()
  ASK_PID=(); ASK_AT=(); ASK_WAIT=(); ASK_SAID=(); ENV_PID=()
  setup
  look >> "$BOX/state/service.log" 2>&1
}

# seconds <n> - n looks of the service, a second apart, each with the requests
# it sends finished before the next
seconds() {
  local i pid
  for (( i = 0; i < $1; i++ )); do
    advance 1
    look >> "$BOX/state/service.log" 2>&1
    for pid in ${ASK_PID[@]+"${ASK_PID[@]}"}; do
      while kill -0 "$pid" 2>/dev/null; do read -rt 0.01 <> <(:) || true; done
    done
  done
}

# ---- systemd ---------------------------------------------------------------
INVOCATION=0

# up <n> - one start: a new invocation, the rest check of the disk guard, and
# gha-jitconfig. START_STATUS is its exit status.
up() {
  local n="$1" u; u=$(unit "$n")
  INVOCATION=$(( INVOCATION + 1 ))
  unit_state "$u" activating start-pre
  printf '%032x\n' "$INVOCATION" > "$BOX/state/props/${u}.InvocationID"
  START_STATUS=0
  (
    . "${GITHUB_FILES}/gha-jitconfig.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    run_reset() { echo "$* $(gh_registration_key)" >> "$BOX/state/resets.log"; gh_registration_key > "$BOX/var/lib/runner-hardening/registered/gha$1"; }
    as_runner() { shift; "$@"; }
    chown() { :; }
    sleep() {
      echo "$1" >> "$BOX/state/slept"; advance "$1"
      # A service that answers and sees nothing: see it_rests_when_...
      [[ -z "${BLIND:-}" ]] || now > "$RUN/places.alive"
      [[ ! -x "$BOX/state/after-sleep" ]] || "$BOX/state/after-sleep"
    }
    main "$n"
  ) >> "$BOX/state/journal.${n}" 2>&1 || START_STATUS=$?
  if (( START_STATUS == 0 )); then unit_state "$u" active running; else unit_state "$u" activating auto-restart exit-code 1; fi
}

# jitreap <arguments> - gha-jitreap, as a unit calls it
jitreap() {
  (
    . "${GITHUB_FILES}/gha-jitreap.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    runner_uid() { printf '%s\n' "$(( 70000 + $1 ))"; }
    as_runner() { shift; "$@"; }
    main "$@"
  ) >> "$BOX/state/journal.${*: -1}" 2>&1
}
# admin <arguments> - gha-admin, as a converge or a person calls it. stops.log says of
# each runner that it stops whether that still got jobs and whether it had one, and
# at_sleep, which a test may define anew, is what happens while gha-admin waits.
# While there is a no-answer, systemd does not say where a runner's processes are.
admin() {
  (
    . "${HOST_FILES}/runner-admin.sh"
    require_root() { :; }
    # shellcheck disable=SC2034  # read by vendor.sh
    load_vendor() { . "$BOX/lib/vendor.sh"; GH_JITREAP=jitreap; }
    sleep() { echo "$1" >> "$BOX/state/admin-slept"; at_sleep; }
    systemctl() {
      local n="${*: -1}"; n="${n#*@}"; n="${n%.service}"
      if [[ -e "$BOX/state/no-answer" && "$*" == "show -p ControlGroup "* ]]; then return 1; fi
      case "$1" in
        stop|try-restart) printf '%s %s: queue %s, job %s\n' "$1" "$n" "$(queued "$n")" "$(runner_busy "$n" && echo yes || echo no)" >> "$BOX/state/stops.log" ;;
      esac
      command systemctl "$@"
    }
    main "$@"
  ) 2>> "$BOX/state/admin.log"
}
at_sleep() { :; }

# exec_stop <n> - what systemd runs before it tells a unit's processes to stop,
# and after a main process that ended by itself
exec_stop() { jitreap labels "$1"; }

# over <n> - the end of a cycle: ExecStop, then everything in the unit is gone,
# and ExecStopPost runs. Not started again: see again.
over() {
  local n="$1" u pid; u=$(unit "$n")
  : "${BOX:?}" "${RUN:?}"
  exec_stop "$n"
  while read -r pid; do kill -KILL "${pid:?}" 2>/dev/null; wait "$pid" 2>/dev/null; done < "$(unit_cgroup "$u")/cgroup.procs"
  : > "$(unit_cgroup "$u")/cgroup.procs"
  jitreap "$n"
  unit_state "$u" activating auto-restart
}
again() { over "$1"; up "$1"; }

# systemd_settles - carries out the restarts asked for, each unit once, as jobs
# of systemd's: only a unit that is up is restarted
systemd_settles() {
  local u n
  while [[ -s "$BOX/state/restarts" ]]; do
    mapfile -t queue < <(sort -u "$BOX/state/restarts"); : > "$BOX/state/restarts"
    for u in "${queue[@]}"; do
      case "$(cat "$BOX/state/props/${u}.ActiveState")" in active|activating) ;; *) continue ;; esac
      n="${u#*@}"; n="${n%.service}"
      echo "$n" >> "$BOX/state/restarted"
      echo "1 ${u} restart running" > "$BOX/state/jobs/${u}"
      over "$n"
      rm -f "$BOX/state/jobs/${u}"
      up "$n"
    done
  done
}
settle() { seconds 1; systemd_settles; seconds 1; systemd_settles; }

# ---- jobs ------------------------------------------------------------------

# job <n> - GitHub hands runner n's registration a job, and its worker starts
job() {
  local id; id=$(cat "$RUN/$1.id")
  echo busy >> "$(compgen -G "$BOX/state/gh/${id}.*")"
  worker "$1"
}
worker() {
  in_cgroup "$(unit "$1")" "/opt/actions-runner/$1/bin/Runner.Worker"
  WORKERS[$1]="$SPAWNED"
  LOGS=$(( LOGS + 1 ))
  : > "$BOX/opt/actions-runner/$1/_diag/Worker_${LOGS}.log"
  touch -d '+1 minute' "$BOX/opt/actions-runner/$1/_diag/Worker_${LOGS}.log"
}
declare -A WORKERS=()
LOGS=0
# job_ends <n> - the job is over: its worker is gone, GitHub has forgotten the
# registration, and the unit still cleans up
job_ends() {
  : "${BOX:?}" "${RUN:?}"
  kill -KILL "${WORKERS[$1]:?}" 2>/dev/null; wait "${WORKERS[$1]}" 2>/dev/null
  rm -f "$BOX/state/gh/$(cat "$RUN/$1.id").your-org" "$BOX/state/gh/$(cat "$RUN/$1.id").second-org" "$BOX/state/gh/$(cat "$RUN/$1.id").third-org"
}

# hook <n> <seconds> - the runner's job-started hook, in runner n's job, given
# that many looks before the test calls it waiting: prints its log, and
# "WAITS" when it was still there
hook() {
  (
    set -- "$1" "$2"
    export INVOCATION_ID; INVOCATION_ID=$(cat "$BOX/state/props/$(unit "$1").InvocationID")
    LOOKS="$2"; ME="gha$1"
    . "${GITHUB_FILES}/gha-job-started.sh"
    id() { echo "$ME"; }
    sleep() { LOOKS=$(( LOOKS - 1 )); if (( LOOKS <= 0 )); then echo WAITS; exit 0; fi; }
    main
  )
}
holder() { cut -d' ' -f2 "$RUN/places/$1"; }

all_up() { local n; for (( n = 1; n <= RUNNER_COUNT; n++ )); do up "$n"; done; }

# ============================================================================
echo "one place, two organisations"

it_lets_one_job_in_and_the_others_out_of_their_queues() {
  # given a host with one place, where both organisations' runners wait for work
  places_box 1 2; all_up; seconds 1
  assert_eq "should have both runners in their queues while nobody works" "yes yes" "$(queues)"

  # when the first organisation's runner gets a job
  job 1; settle

  # then the other one leaves its queue: its labels go, its registration and its
  # listener stay, and GitHub was asked with its own organisation's token
  assert_eq "should give the place to the runner with the job" "1" "$(holder 1)"
  assert_eq "should take the other runner out of its queue" "yes no" "$(queues)"
  assert_eq "should leave the other runner's listener up, registered" "yes no running" "$(registered 2) $(rests 2) $(sub 2)"
  assert_contains "should take its labels away at its own organisation" "$(api)" "DELETE second-org 102/labels -> 200"
  assert_eq "should delete no registration, which GitHub would go on giving jobs to" "0" "$(count_api 'DELETE .*-> 204')"
  assert_contains "should write GitHub's answer to the journal" "$(cat "$BOX/state/service.log")" "runner 2: labels taken away, GitHub's answer: 200"
  assert_eq "should never send a token to another organisation" "no" "$(exists "$BOX/state/wrong-token.log")"
  assert_eq "should restart no runner" "no" "$(exists "$BOX/state/restarted")"

  # when an hour goes by and the job ends
  seconds 40
  local calls; calls=$(api | wc -l)
  assert_eq "should ask GitHub nothing more while the job works" "5" "$calls"
  job_ends 1; seconds 1; systemd_settles

  # then the other one is back before the first has cleaned up, with the same
  # registration
  assert_eq "should give the labels back while the first cleans up" "yes 102" "$(queued 2) $(cat "$RUN/2.id")"
  assert_contains "should write that answer to the journal too" "$(cat "$BOX/state/service.log")" "runner 2: labels given back, GitHub's answer: 200"
  again 1; seconds 1
  assert_eq "should have both runners in their queues again" "yes yes" "$(queues)"
  # Four at first, then the five of one job: a deletion, a registration and its
  # labels for the runner that worked, and two for the labels of the other one.
  assert_eq "should cost two requests a job for each other organisation, and one more" "9" "$(api | wc -l)"
}
it_lets_one_job_in_and_the_others_out_of_their_queues

it_makes_a_job_that_came_too_late_wait_and_then_lets_it_in() {
  # given both organisations handing a job to the place within one second
  places_box 1 2; all_up; seconds 1
  job 1; read -rt 0.05 <> <(:); job 2

  # when the service looks
  seconds 2; systemd_settles
  local first second
  first=$(hook 1 5); second=$(hook 2 5)

  # then the older worker works, the other waits in its hook, and its runner was
  # left alone
  assert_eq "should give the place to the job that started first" "1" "$(holder 1)"
  assert_eq "should let the job of the place start without a word" "" "$first"
  assert_contains "should keep the other job in its hook" "$second" "WAITS"
  assert_contains "should say why the job waits" "$second" "This host is finishing another job. This one starts right after it."
  assert_eq "should not ask for the labels of a runner that has a job" "0" "$(count_api DELETE)"
  assert_eq "should not touch the unit of a runner with a job" "no" "$(exists "$BOX/state/restarted")"

  # when the first job ends, but its runner still cleans up
  job_ends 1; seconds 2
  assert_contains "should keep the job waiting while the first one's runner cleans up" "$(hook 2 3)" "WAITS"

  # when that cycle is over
  over 1; seconds 1

  # then the waiting job has the place, and the first runner rests
  assert_eq "should hand the place to the job that waited" "2" "$(holder 1)"
  assert_not_contains "should let the waiting job start" "$(hook 2 3)" "WAITS"
  up 1
  assert_eq "should have the first runner rest now" "yes" "$(rests 1)"
}
it_makes_a_job_that_came_too_late_wait_and_then_lets_it_in

it_runs_a_job_that_arrives_after_the_labels_are_gone() {
  # given a runner whose labels are gone, or go in this very moment, and a job
  # that GitHub gives it all the same
  local when got="" said
  for when in before after; do
    places_box 1 2; all_up; seconds 1; job 1
    if [[ "$when" == after ]]; then settle; fi
    echo busy >> "$BOX/state/gh/$(cat "$RUN/2.id").second-org"
    seconds 10; systemd_settles

    # when its worker is there, and the first job works on for an hour
    worker 2; seconds 3600
    said=$(hook 2 3)
    got+="${said##*$'\n'} $(registered 2) $(count_api 'DELETE second-org.*\(204\|422\)') $(exists "$BOX/state/restarted")|"

    # and when the first job is over
    job_ends 1; seconds 1; over 1; seconds 1
    got+="$(holder 1) $(hook 2 3)|"
  done

  # then it waited in its hook, nobody asked for its registration or restarted
  # its unit, and it has the place next
  assert_eq "should keep the job and run it next" "WAITS yes 0 no|2 The host is free. This job starts now.|WAITS yes 0 no|2 The host is free. This job starts now.|" \
    "$(sed 's/|2 |/|2 The host is free. This job starts now.|/g' <<<"$got")"
}
it_runs_a_job_that_arrives_after_the_labels_are_gone

it_registers_with_a_label_that_no_job_asks_for() {
  # given a host with two places, whose first one takes heavy jobs
  places_box 2 1

  # when its runners register
  all_up

  # then only the labels that came later are the ones that jobs ask for: GitHub
  # never lets go of one that is given with the registration
  assert_eq "should give no label with the registration that a job asks for" \
    'fixed=["not-for-jobs"] labels=["self-hosted","heavy"] fixed=["not-for-jobs"] labels=["self-hosted"]' \
    "$(grep -hv '^name=' "$BOX/state/gh/101.your-org" "$BOX/state/gh/102.your-org" | paste -sd' ')"
  assert_contains "should write GitHub's answer to the journal" "$(cat "$BOX/state/journal.1")" "runner 1: labels given, GitHub's answer: 200"

  # given a GitHub that registers a runner and gives it no labels
  places_box 1 1
  printf '#!/usr/bin/env bash\n: > "%s"\n' "$BOX/state/refuses.your-org" > "$BOX/state/after-post"; chmod 0755 "$BOX/state/after-post"

  # when it starts
  up 1

  # then no listener waits for jobs that cannot come: the start fails, and counts
  assert_eq "should not start a listener without labels" "1 no" "${START_STATUS} $(exists "$RUN/1.labels")"
  rm -f "$BOX/state/after-post"; gh_up your-org; over 1
  assert_eq "should delete that registration and wait before the next" "no 1" "$(exists "$BOX/state/gh/101.your-org") $(cat "$RUN/1.fails")"
}
it_registers_with_a_label_that_no_job_asks_for

it_sees_a_door_that_closes_while_a_runner_registers() {
  # given a runner that registers in the very moment in which the other gets a job
  places_box 1 2; up 1; seconds 1
  cat > "$BOX/state/after-post" <<EOF
#!/usr/bin/env bash
printf 'closed 1 - 5 5 0 0\n' > "$RUN/places/1"
EOF
  chmod 0755 "$BOX/state/after-post"

  # when GitHub answers
  up 2
  rm -f "$BOX/state/after-post"

  # then it looks at the door once more, and rests without starting a listener
  assert_eq "should rest when the door closed meanwhile" "yes" "$(rests 2)"
  assert_eq "should leave no registration for a listener to use" "no" "$(exists "$RUN/2.jit")"
  assert_eq "should delete the registration that nobody uses" "no no" "$(exists "$BOX/state/gh/102.second-org") $(exists "$RUN/2.id")"
  assert_eq "should do so before it had labels, so GitHub gives it no job" "0" "$(count_api 'PUT second-org')"

  # when the service looks
  job 1; seconds 2; systemd_settles

  # then the resting unit is left alone
  assert_eq "should not restart a unit that already rests" "no" "$(exists "$BOX/state/restarted")"

  # given a door that closes between the last look at it and the labels
  places_box 1 2; up 1; seconds 1
  printf '#!/usr/bin/env bash\nprintf "closed 1 - 5 5 0 0\\n" > "%s"\n' "$RUN/places/1" > "$BOX/state/after-labels"; chmod 0755 "$BOX/state/after-labels"
  up 2; rm -f "$BOX/state/after-labels"
  assert_eq "should start its listener then, with labels" "no yes" "$(rests 2) $(queued 2)"

  # when the service looks
  job 1; seconds 2

  # then it takes them away
  assert_eq "should take the labels away that came after the door closed" "yes no" "$(registered 2) $(queued 2)"
}
it_sees_a_door_that_closes_while_a_runner_registers

echo
echo "whose turn it is"

it_lets_the_others_register_first() {
  # given a runner whose job has just ended, with another organisation in the place
  places_box 1 2; all_up; seconds 1; job 1; settle; job_ends 1
  seconds 1; systemd_settles

  # when its unit starts again two seconds later
  local before; seconds 2; before=$(now)
  : > "$BOX/state/slept"
  again 1

  # then it registers when the turn is over, counted from the end of its job
  assert_eq "should wait for the rest of the turn" "3" "$(( $(now) - before ))"
  assert_eq "should register after the turn" "yes" "$(queued 1)"
}
it_lets_the_others_register_first

it_waits_for_no_turn_when_nobody_was_let_in() {
  # given a host whose second organisation is stopped, then drained, then absent
  local state got=""
  for state in stopped drained alone; do
    if [[ "$state" == alone ]]; then places_box 1 1; else places_box 1 2; fi
    all_up; seconds 1
    case "$state" in
      stopped) over 2; unit_state "$(unit 2)" inactive dead ;;
      drained) mkdir -p "$BOX/systemd/$(unit 2).d"; : > "$BOX/systemd/$(unit 2).d/40-drain.conf" ;;
    esac
    job 1; settle; job_ends 1; seconds 1

    # when the runner that worked starts again
    : > "$BOX/state/slept"
    again 1
    got+="${state}:$(queued 1):$(wc -l < "$BOX/state/slept") "
  done

  # then it registers at once
  assert_eq "should register without waiting for nobody" "stopped:yes:0 drained:yes:0 alone:yes:0 " "$got"
}
it_waits_for_no_turn_when_nobody_was_let_in

it_registers_where_it_belongs_after_the_turn() {
  # given a runner that waits for its turn while a converge gives it to another
  # organisation
  places_box 1 2; all_up; seconds 1; job 1; settle; job_ends 1; seconds 1
  cat > "$BOX/state/after-sleep" <<EOF
#!/usr/bin/env bash
echo 'GHA_RUNNERS="2"' > "$BOX/etc/github-runner/registrations/main"
sed -i 's/^GHA_RUNNERS=.*/GHA_RUNNERS="1"/' "$BOX/etc/github-runner/registrations/second-org.env"
EOF
  chmod 0755 "$BOX/state/after-sleep"

  # when the turn is over
  again 1

  # then it looks again, and is emptied before it registers there
  assert_contains "should have waited for its turn" "$(cat "$BOX/state/slept" 2>/dev/null)" "1"
  assert_contains "should register at the new organisation" "$(api | tail -2)" "POST second-org generate-jitconfig -> 201"
  assert_eq "should be emptied for it first" "1 second-org" "$(cat "$BOX/state/resets.log" 2>/dev/null)"
}
it_registers_where_it_belongs_after_the_turn

it_can_do_without_a_turn() {
  # given a host whose inventory sets no turn
  places_box 1 2 RUNNER_PLACE_TURN=0; all_up; seconds 1; job 1; settle; job_ends 1; seconds 1
  : > "$BOX/state/slept"

  # when the runner that worked starts again
  again 1

  # then it registers at once
  assert_eq "should not wait with runner_place_turn 0" "yes 0" "$(queued 1) $(wc -l < "$BOX/state/slept")"
}
it_can_do_without_a_turn

echo
echo "two places, three organisations"

it_never_has_two_jobs_in_a_place_nor_more_jobs_than_places() {
  # given two places shared by three organisations
  places_box 2 3; all_up; seconds 1
  assert_eq "should have six runners in their queues" "yes yes yes yes yes yes" "$(queues)"

  # when the second organisation gets a job in place 1, and the third in place 2
  job 3; settle; job 6; settle

  # then everybody else is out of the queues
  assert_eq "should give each place to one runner" "3 6" "$(holder 1) $(holder 2)"
  assert_eq "should leave only the two at work" "no no yes no no yes" "$(queues)"

  # when place 1 is done
  job_ends 3; seconds 1; systemd_settles; again 3; seconds 1

  # then only place 1 is in the queues again
  assert_eq "should open one place and not the other" "yes no yes no yes yes" "$(queues)"
}
it_never_has_two_jobs_in_a_place_nor_more_jobs_than_places

it_gives_the_place_to_the_one_that_waited_longest() {
  # given three organisations' jobs in one place, handed over one after another
  places_box 1 3; all_up; seconds 1
  job 2; read -rt 0.05 <> <(:); job 3; read -rt 0.05 <> <(:); job 1
  local order=""

  # when each ends in its turn
  local i h
  for i in 1 2 3; do
    seconds 1; h=$(holder 1); order+="$h "
    job_ends "$h"; seconds 1; over "$h"; unit_state "$(unit "$h")" inactive dead
  done

  # then the place went by the start of the workers
  assert_eq "should go by who has waited longest" "2 3 1 " "$order"
}
it_gives_the_place_to_the_one_that_waited_longest

it_labels_heavy_by_place() {
  # given two places, one of them for heavy jobs, and two organisations
  places_box 2 2

  # when all four register
  all_up

  # then place 1's runner of each organisation takes heavy jobs, so two never meet
  local n got=""
  for n in 1 2 3 4; do got+="$(grep -c heavy "$BOX/state/gh/$(cat "$RUN/$n.id")".*) "; done
  assert_eq "should label the runners of the first place heavy" "1 0 1 0 " "$got"
}
it_labels_heavy_by_place

echo
echo "when something is broken"

it_waits_longer_in_the_hook_when_an_organisation_cannot_be_asked() {
  # given a second organisation whose API is down
  places_box 1 3; all_up; seconds 1; gh_down second-org

  # when the first one works for ten minutes
  job 1; seconds 600; systemd_settles
  local tries; tries=$(count_api 'DELETE second-org')

  # then the third one was taken out as always; the second stays in its queue,
  # was asked for less and less often, and the journal says so once in a while
  assert_eq "should not hold up the other organisations" "no" "$(queued 3)"
  assert_eq "should leave the runner in the queue that cannot be reached" "yes" "$(queued 2)"
  if (( tries >= 8 && tries <= 20 )); then pass "should ask less and less often"; else fail "should ask less and less often" "asked ${tries} times"; fi
  assert_eq "should say so, and not each time" "2" "$(grep -c 'runner 2: its labels could not be changed' "$BOX/state/service.log")"

  # when it is given a job all the same, and comes back
  job 2; seconds 1
  assert_contains "should make its job wait in the hook" "$(hook 2 3)" "WAITS"
}
it_waits_longer_in_the_hook_when_an_organisation_cannot_be_asked

it_gives_the_labels_back_when_github_refuses_or_does_not_answer() {
  # given a runner whose labels are gone, and a GitHub that refuses, or does not
  # answer, just when its place opens
  local how got=""
  for how in gh_refuses gh_down; do
    places_box 1 2; all_up; seconds 1; job 1; settle
    "$how" second-org; job_ends 1; seconds 30
    got+="$(queued 2) "

    # when GitHub answers again
    gh_up second-org; seconds 61
    got+="$(queued 2) $(exists "$BOX/state/restarted")|"
  done

  # then it has them within a minute, without a restart
  assert_eq "should try until it has them" "no yes no|no yes no|" "$got"

  # given a GitHub that did take the labels away, and whose answer was lost
  places_box 1 2; all_up; seconds 1
  gh_down second-org; job 1; seconds 1; sed -i '/^labels=/d' "$BOX/state/gh/102.second-org"
  gh_up second-org

  # when the place opens before the service asks again
  job_ends 1; seconds 6

  # then nobody takes that for labels that are still there
  assert_eq "should give back what may be gone" "yes" "$(queued 2)"
}
it_gives_the_labels_back_when_github_refuses_or_does_not_answer

it_never_tries_another_organisations_token() {
  # given a second organisation whose token is gone
  places_box 1 2; all_up; seconds 1
  rm -f "$BOX/etc/github-runner/registrations/second-org.pat"

  # when the first one works
  job 1; seconds 5; systemd_settles

  # then nothing is asked in its name
  assert_eq "should ask the second organisation nothing" "0" "$(count_api 'DELETE second-org')"
  assert_eq "should send no token to the wrong place" "no" "$(exists "$BOX/state/wrong-token.log")"
}
it_never_tries_another_organisations_token

it_restarts_a_runner_whose_registration_is_gone_unless_it_worked() {
  # given a registration that somebody deleted at GitHub, and one that GitHub
  # dropped because its job, a very short one, is over
  places_box 1 3; all_up; seconds 1
  rm -f "$BOX/state/gh/$(cat "$RUN/2.id").second-org"
  worker 3; job_ends 3

  # when the place is taken
  job 1; settle

  # then the first rests, and the second is left to finish its cleanup
  assert_eq "should restart the runner that waited for nothing" "2" "$(cat "$BOX/state/restarted")"
  # Once each by the service, and twice by gha-jitreap for the one that restarts.
  assert_eq "should ask only once for each" "4" "$(count_api '404')"
}
it_restarts_a_runner_whose_registration_is_gone_unless_it_worked

it_restarts_nothing_that_has_moved_on() {
  # given a runner that gets a job in the moment in which its registration is
  # found to be gone
  local got id; places_box 1 2; all_up; seconds 1
  id=$(cat "$RUN/2.id"); rm -f "$BOX/state/gh/${id}.second-org"
  in_cgroup "$(unit 2)" "/opt/actions-runner/2/bin/Runner.Worker"

  # when the service comes to its unit
  set_labels 2 "$id" self-hosted off "" >/dev/null 2>&1; got="$?"

  # then that job goes on
  assert_eq "should leave a unit with a worker alone" "0 1 no" "${got} $(count_api 'DELETE second-org.*404') $(exists "$BOX/state/restarts")"

  # given a runner whose unit starts again in that moment, with a new registration
  places_box 1 2; all_up; seconds 1
  id=$(cat "$RUN/2.id"); rm -f "$BOX/state/gh/${id}.second-org"; echo 999 > "$RUN/2.id"

  # when the service comes to its unit
  set_labels 2 "$id" self-hosted off "" >/dev/null 2>&1; got="$?"

  # then the new cycle is left alone, and its labels not taken for gone
  assert_eq "should not restart another cycle" "0 no" "${got} $(exists "$BOX/state/restarts")"
  assert_not_contains "should note nothing of the new one" "$(cat "$RUN/2.off")" "999"
}
it_restarts_nothing_that_has_moved_on

it_decides_nothing_that_it_cannot_write_down() {
  # given a /run that is full just as the first runner gets a job
  places_box 1 2; all_up; seconds 1
  eval "$(declare -f write_state | sed '1s/write_state/real_write_state/')"
  write_state() { [[ "$1" != */places/* ]] && real_write_state "$@"; }

  # when the service looks
  job 1; seconds 3; systemd_settles

  # then nobody is sent out of a queue by a door that a registering runner
  # still reads as open
  assert_eq "should take no labels away" "0" "$(count_api DELETE)"
  assert_eq "should tell nobody anything" "free free" "$(cat "$RUN/1.place" "$RUN/2.place" | paste -sd' ')"

  # when there is room again
  eval "$(declare -f real_write_state | sed '1s/real_write_state/write_state/')"
  settle

  # then it does all of it
  assert_eq "should close the door as soon as it can" "1 no" "$(holder 1) $(queued 2)"
}
it_decides_nothing_that_it_cannot_write_down

it_asks_github_for_a_short_time_only() {
  # given a place that is taken
  places_box 1 2; all_up; seconds 1

  # when the service takes the labels of the other runner away
  job 1; seconds 1

  # then a GitHub that hangs holds that runner up for seconds, not minutes
  assert_contains "should limit the request" "$(grep DELETE "$BOX/state/curl.log")" "--max-time 20 "
}
it_asks_github_for_a_short_time_only

it_never_leaves_a_runner_waiting_for_nothing() {
  # given a registration that is gone, and a systemd that cannot say, twice,
  # whether its runner has a job
  gone() { places_box 1 2; all_up; seconds 1; rm -f "$BOX/state/restarted" "$BOX/state/gh/$(cat "$RUN/2.id").second-org"; }
  gone
  eval "$(declare -f runner_busy | sed '1s/runner_busy/real_busy/')"
  runner_busy() {
    echo asked >> "$BOX/state/busy.log"
    (( $(wc -l < "$BOX/state/busy.log") > UNKNOWN )) || return 2
    real_busy "$@"
  }
  local UNKNOWN=2 limit="$RESTART_LIMIT"

  # when the service finds out
  job 1; settle

  # then the runner is restarted as soon as systemd answers
  assert_eq "should restart it then" "2 yes" "$(cat "$BOX/state/restarted") $(rests 2)"

  # given a systemd that says nothing for longer than that
  gone; UNKNOWN=1000 RESTART_LIMIT=2
  job 1; seconds 1
  assert_eq "should not take it for done" "asked" "$(cut -d' ' -f2 "$RUN/2.off")"
  assert_eq "should not restart what may have a job" "no" "$(exists "$BOX/state/restarted")"

  # when it answers again
  UNKNOWN=0; seconds 8; systemd_settles

  # then the runner is tried again, and rests
  assert_eq "should try again" "2 yes" "$(cat "$BOX/state/restarted") $(rests 2)"
  RESTART_LIMIT="$limit"
  eval "$(declare -f real_busy | sed '1s/real_busy/runner_busy/')"
}
it_never_leaves_a_runner_waiting_for_nothing

it_finishes_what_a_restart_of_the_service_cut_off() {
  # given a service that was killed before its request, before it noted the
  # answer, or after it, on the way out and on the way back, and a place that is
  # taken, or free again, when it is back
  local at door got="" want=""
  for at in out-before out-after gone back-before back-after; do
    for door in closed open; do
      places_box 1 2; all_up; seconds 1
      case "$at" in
        out-*) echo "102 asked" > "$RUN/2.off" ;;
        gone|back-*) echo "102 done" > "$RUN/2.off" ;;
      esac
      case "$at" in out-after|gone|back-before) sed -i '/^labels=/d' "$BOX/state/gh/102.second-org" ;; esac
      if [[ "$at" == back-* ]]; then echo "102 asked" > "$RUN/2.off"; fi
      if [[ "$door" == closed ]]; then job 1; fi

      # when it is back
      service_starts; settle

      # then the runner has labels when its place is free, and none otherwise
      got+="$(queued 2) $(registered 2) $(exists "$RUN/2.off") $(exists "$BOX/state/restarted")|"
      if [[ "$door" == closed ]]; then want+="no yes yes no|"; else want+="yes yes no no|"; fi
    done
  done
  assert_eq "should finish it with the place taken and with it free" "$want" "$got"

  # given a note about a registration that the runner no longer has
  places_box 1 2; all_up; seconds 1; echo "99 done" > "$RUN/2.off"

  # when the place is taken
  service_starts; job 1; settle

  # then it is not taken for the one that it has now
  assert_eq "should take the labels of the new one away" "no" "$(queued 2)"
}
it_finishes_what_a_restart_of_the_service_cut_off

it_notes_that_labels_go_before_it_asks_for_it() {
  # given a GitHub that shows what the service has noted when it is asked
  places_box 1 2; all_up; seconds 1
  printf '#!/usr/bin/env bash\ncat "%s" >> "%s"\n' "$RUN/2.off" "$BOX/state/noted" > "$BOX/state/after-labels"; chmod 0755 "$BOX/state/after-labels"

  # when the place is taken, and free again
  job 1; seconds 1; job_ends 1; seconds 1

  # then a service that is killed in either moment knows what it had begun
  assert_eq "should name the registration and the step" "102 asked,102 asked" "$(paste -sd, "$BOX/state/noted")"
  assert_eq "should forget it once the labels are back" "no" "$(exists "$RUN/2.off")"
}
it_notes_that_labels_go_before_it_asks_for_it

it_leaves_nothing_behind_when_a_runner_without_labels_stops() {
  # given a runner whose labels are gone
  places_box 1 2; all_up; seconds 1; job 1; settle

  # when its unit is stopped
  over 2

  # then its registration goes, the answer is in the journal, and no note of it stays
  assert_eq "should delete the registration" "no" "$(exists "$BOX/state/gh/102.second-org")"
  assert_contains "should write GitHub's answer to the journal" "$(cat "$BOX/state/journal.2")" "runner 2: registration deleted, GitHub's answer: 204"
  assert_eq "should leave no note" "no no no" "$(exists "$RUN/2.id") $(exists "$RUN/2.labels") $(exists "$RUN/2.off")"

  # given an idle runner in its queue, and one whose job is over
  places_box 1 2; all_up; seconds 1; job 1; job_ends 1; : > "$BOX/state/api.log"

  # when both stop, as for a converge
  over 2; over 1

  # then the idle one loses its labels first: GitHub would go on giving it jobs
  assert_eq "should take the labels of an idle runner away before its registration" \
    "DELETE second-org 102/labels -> 200,DELETE second-org 102 -> 204,DELETE your-org 101 -> 404" "$(api | paste -sd,)"
}
it_leaves_nothing_behind_when_a_runner_without_labels_stops

it_leaves_its_queue_before_its_listener_stops() {
  # given two idle runners
  places_box 1 2; all_up; seconds 1; : > "$BOX/state/api.log"

  # when systemd is about to stop one
  exec_stop 2

  # then it gets no more jobs while its listener is still there
  assert_eq "should take the labels away, and nothing else" "DELETE second-org 102/labels -> 200" "$(api)"
  assert_eq "should leave the registration to its listener" "yes no" "$(registered 2) $(queued 2)"

  # when its place is taken and free again before it has stopped
  job 1; seconds 2; job_ends 1; seconds 2

  # then nobody gives a runner that stops its labels back
  assert_eq "should not come back into its queue" "no" "$(queued 2)"

  # when it has stopped
  : > "$BOX/state/api.log"; jitreap 2

  # then the labels are not asked for a second time
  assert_eq "should only delete the registration then" "DELETE second-org 102 -> 204" "$(api)"

  # given a GitHub that does not answer in that moment, but a little later
  places_box 1 2; all_up; seconds 1; gh_down second-org; exec_stop 2; gh_up second-org; : > "$BOX/state/api.log"

  # when it has stopped
  jitreap 2

  # then they still go before the registration
  assert_eq "should try again before the deletion" "DELETE second-org 102/labels -> 200,DELETE second-org 102 -> 204" "$(api | paste -sd,)"

  # given a runner whose job is over, one that rests, and one with a job
  places_box 1 3; all_up; seconds 1; job 1; settle; again 2; worker 3; : > "$BOX/state/api.log"

  # when systemd ends their cycles, as it does after every job
  exec_stop 2; exec_stop 3; job_ends 1; exec_stop 1

  # then GitHub is asked nothing
  assert_eq "should ask nothing after a job, in a job or at rest" "yes " "$(rests 2) $(api)"
}
it_leaves_its_queue_before_its_listener_stops

it_never_stops_a_runner_that_was_given_a_job_a_moment_ago() {
  # given four idle runners, and a job that GitHub gives the third one just before
  # its labels go: its worker starts a second after them
  local procs waited out
  spawn_named "/opt/actions-runner/3/bin/Runner.Worker"
  late_job() {
    echo "$SPAWNED" > "$procs"
    touch -d '+1 minute' "$BOX/opt/actions-runner/3/_diag/Worker_late.log"
  }
  places_box 2 2; all_up; seconds 1; : > "$BOX/state/api.log"
  procs="$(unit_cgroup "$(unit 3)")/cgroup.procs"
  at_sleep() { [[ "$(queued 3)" == "yes" ]] || late_job; }

  # when a converge restarts the idle runners
  out=$(admin restart-idle)

  # then each one left its queue before that, by one request, and the job goes on
  assert_eq "should restart those without a job" $'restarted 1\nrestarted 2\nrestarted 4' "$out"
  assert_eq "should take the labels away before it stops a runner" \
    $'try-restart 1: queue no, job no\ntry-restart 2: queue no, job no\ntry-restart 4: queue no, job no' "$(cat "$BOX/state/stops.log")"
  assert_eq "should ask GitHub for nothing else" \
    "DELETE your-org 101/labels -> 200,DELETE your-org 102/labels -> 200,DELETE second-org 103/labels -> 200,DELETE second-org 104/labels -> 200" "$(api | paste -sd,)"
  assert_contains "should say why it left one alone" "$(cat "$BOX/state/admin.log")" "runner 3: running a job"

  # given the same, and a job that ends while a drain waits for it
  places_box 2 2; all_up; seconds 1; waited=0
  at_sleep() {
    [[ "$(queued 3)" == "no" ]] || return 0
    waited=$(( waited + 1 ))
    if (( waited == 1 )); then late_job; elif (( waited == 4 )); then : > "$procs"; fi
  }

  # when the host is drained
  admin drain > "$BOX/state/drain.out"

  # then the drain waited for it
  assert_contains "should wait for a job that came in the last moment" "$(cat "$BOX/state/drain.out" "$BOX/state/admin.log")" "runner 3 is mid-job, waiting"
  assert_eq "should stop no runner that has a job, and none that gets one" \
    $'stop 1: queue no, job no\nstop 2: queue no, job no\nstop 3: queue no, job no\nstop 4: queue no, job no' "$(cat "$BOX/state/stops.log")"

  # given one that works and one that rests, which has no labels to lose
  at_sleep() { :; }
  places_box 1 2; all_up; seconds 1; job 1; settle; again 2; : > "$BOX/state/api.log"

  # when the idle ones are restarted
  out=$(admin restart-idle)

  # then GitHub is asked nothing, and nobody waits
  assert_eq "should restart a runner without labels at once" "restarted 2 no " "$out $(exists "$BOX/state/admin-slept") $(api)"
}
it_never_stops_a_runner_that_was_given_a_job_a_moment_ago

it_does_not_forget_a_runner_whose_labels_it_took_away() {
  # given an idle runner, and a systemd that says nothing for 20 seconds, from the
  # moment in which its labels are gone
  local out
  slept() { wc -l < "$BOX/state/admin-slept" | tr -d ' '; }
  places_box 1 1; all_up; seconds 1
  at_sleep() { if (( $(slept) <= 20 )); then : > "$BOX/state/no-answer"; else rm -f "$BOX/state/no-answer"; fi; }

  # when a converge restarts the idle runners
  out=$(admin restart-idle)

  # then it waits for the answer
  assert_eq "should ask again until systemd answers" "restarted 1 after 21" "$out after $(slept)"

  # given a systemd that says nothing any more
  places_box 1 1; all_up; seconds 1
  at_sleep() { : > "$BOX/state/no-answer"; }

  # when a converge restarts the idle runners
  out=$(admin restart-idle)

  # then it stops asking, and says what the runner needs
  assert_eq "should leave it alone after a minute" " after 60" "$out after $(slept)"
  assert_contains "should say that it gets no more jobs, and what to do" "$(cat "$BOX/state/admin.log")" \
    "it gets no more jobs until this: systemctl restart gha-runner@1.service"
  at_sleep() { :; }
}
it_does_not_forget_a_runner_whose_labels_it_took_away

it_never_gives_a_registration_the_labels_of_another() {
  # given a runner that registers, beside what is left of its last registration,
  # while its place is taken and when it is free again
  places_box 1 2; all_up; seconds 1; echo "99 self-hosted" > "$RUN/2.labels"; : > "$BOX/state/api.log"
  job 1; seconds 2; echo "102 asked" > "$RUN/2.off"; job_ends 1; seconds 2

  # then the service leaves it to gha-jitconfig, which gives the labels last
  assert_eq "should not ask for a registration whose labels it does not know" "" "$(api)"
}
it_never_gives_a_registration_the_labels_of_another

it_leaves_a_runner_that_registered_before_labels_came_later() {
  # given a listener that an older gha-jitconfig registered: GitHub never lets go
  # of its labels
  places_box 1 2; all_up; seconds 1; rm -f "$RUN/2.labels"; : > "$BOX/state/api.log"

  # when its place is taken, and then free
  job 1; settle; seconds 5; job_ends 1; seconds 5

  # then nobody asks for what cannot be, and verify finds nothing wrong with it:
  # the converge restarts it when it is idle
  assert_eq "should ask GitHub nothing" "" "$(api)"
  assert_eq "should not call it a runner without labels" "" "$( . "${GITHUB_FILES}/vendor.sh"; sed -i '/^labels=/d' "$BOX/state/gh/102.second-org"; gh_load second-org; gh_list_runners; gh_unlabelled second-org )"
}
it_leaves_a_runner_that_registered_before_labels_came_later

it_says_when_it_runs_something_older_than_what_is_installed() {
  # given a service that started, and files that were installed before
  local got="" f
  places_box 1 2; mkdir -p "$BOX/systemd"; : > "$BOX/systemd/gha-places.service"; : > "$BOX/gha-places"
  # shellcheck disable=SC2034  # vendor.sh's
  ask() { ( load_vendor() { . "$BOX/lib/vendor.sh"; GH_PLACES="$BOX/gha-places"; }; main outdated ) >/dev/null 2>&1; echo "$?"; }
  started() { read -rt 0.05 <> <(:); systemd_now > "$BOX/state/props/gha-places.service.InactiveExitTimestamp"; read -rt 0.05 <> <(:); }
  started; got="$(ask) "

  # when one of them is replaced, as a rename into place does it
  for f in gha-places host.env systemd/gha-places.service; do
    cat "$BOX/$f" > "$BOX/new"; touch -d '2 days ago' "$BOX/new"; mv "$BOX/new" "$BOX/$f"
    got+="$(ask) "; started; got+="$(ask) "
  done

  # then it says so until the service is started again
  assert_eq "should be outdated until it starts again" "1 0 1 0 1 0 1 " "$got"

  # given a systemd that does not say when that was
  echo n/a > "$BOX/state/props/gha-places.service.InactiveExitTimestamp"
  assert_eq "should not restart it for ever on a systemd without an answer" "1" "$(ask)"

  # when verify looks at one that is outdated
  echo 'Thu 2020-01-02 00:00:00.000000 UTC' > "$BOX/state/props/gha-places.service.InactiveExitTimestamp"
  local out rc=0
  # shellcheck disable=SC2034  # vendor.sh's
  out=$( GH_PLACES="$BOX/gha-places"; gh_verify_places 2>&1 ) || rc=$?
  assert_eq "should fail verify" "1" "$rc"
  assert_contains "should say what to do" "$out" "runs an older version than the installed one: systemctl restart gha-places"
}
it_says_when_it_runs_something_older_than_what_is_installed

it_goes_on_where_it_was_after_a_restart_of_the_service() {
  # given a job at work, one that waits, and a service that is restarted
  places_box 1 2; all_up; seconds 1; job 1; read -rt 0.05 <> <(:); job 2; seconds 2
  local before; before=$(cat "$RUN/places/1")

  # when it is back
  service_starts; seconds 1

  # then nothing has changed for either
  assert_eq "should know the same state" "$before" "$(cat "$RUN/places/1")"
  assert_contains "should keep the second job waiting" "$(hook 2 3)" "WAITS"
  assert_eq "should let the first go on" "" "$(hook 1 3)"

  # when it is restarted with nothing left on /run to remember
  rm -f "$RUN/places/1"; service_starts; seconds 1

  # then the workers alone tell it the same
  assert_eq "should find the older job again from the cgroups" "1" "$(holder 1)"
}
it_goes_on_where_it_was_after_a_restart_of_the_service

it_lets_everybody_work_when_the_service_stays_down() {
  # given a job at work, one that waits and a runner that rests, and a service
  # that has died
  places_box 1 3; all_up; seconds 1; job 1; settle; again 3
  worker 2; seconds 1
  assert_contains "should make the job wait while the service answers" "$(hook 2 3)" "WAITS"

  # when half a minute is over
  advance 31
  local said; said=$(hook 2 3)
  again 3

  # then the job starts and says why, and the runner that rested registers
  assert_not_contains "should not hold a job for a service that is down" "$said" "WAITS"
  assert_contains "should say that nothing answers" "$said" "does not answer. This job starts without waiting."
  assert_eq "should bring a resting runner back" "yes" "$(queued 3)"

  # given a runner whose labels the service took away before it died
  places_box 1 3; all_up; seconds 1; job 1; settle
  assert_eq "should have two runners without labels" "no no" "$(queued 2) $(queued 3)"

  # when the job is over and its runner starts again
  advance 31; job_ends 1; again 1

  # then that start gives them back, each at its own organisation
  assert_eq "should have everybody in the queues" "yes yes yes" "$(queues)"
  assert_eq "should not leave a note that they are gone" "no no" "$(exists "$RUN/2.off") $(exists "$RUN/3.off")"
  assert_eq "should send no token to the wrong place" "no" "$(exists "$BOX/state/wrong-token.log")"

  # given the same, and an organisation whose API does not answer, or refuses,
  # when that start asks
  local how got=""
  for how in gh_down gh_refuses; do
    places_box 1 2; all_up; seconds 1; job 1; settle
    advance 31; job_ends 1; "$how" second-org; again 1
    got+="$(queued 2) $(cat "$RUN/2.off") "

    # when both are back
    gh_up second-org; service_starts; seconds 2
    got+="$(queued 2)|"
  done

  # then the service still knows whose labels are missing
  assert_eq "should not forget labels that GitHub did not give back" "no 102 done yes|no 102 done yes|" "$got"
}
it_lets_everybody_work_when_the_service_stays_down

it_does_not_mind_a_clock_that_jumps() {
  # given a place that is taken, and a clock set back by a day
  places_box 1 2; all_up; seconds 1; job 1; settle; again 2
  cat > "$BOX/bin/date" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "+%s" ]] && { echo 1700000000; exit 0; }
exec /usr/bin/env -i PATH=/usr/bin:/bin date "$@"
EOF
  chmod 0755 "$BOX/bin/date"

  # when the resting runner's unit is started again
  again 2; seconds 1

  # then it still rests
  assert_eq "should not take the service for dead" "yes no" "$(rests 2) $(queued 2)"
}
it_does_not_mind_a_clock_that_jumps

it_ends_a_cycle_that_does_not_end() {
  # given a job that is over, whose unit hangs, with another job waiting
  places_box 1 2; all_up; seconds 1; job 1; read -rt 0.05 <> <(:); job 2; seconds 1; job_ends 1

  # when five minutes are over
  seconds 302
  assert_eq "should ask systemd to end it" "$(unit 1)" "$(cat "$BOX/state/restarts")"
  systemd_settles; seconds 2

  # then the waiting job has its place
  assert_eq "should hand the place on" "2" "$(holder 1)"
}
it_ends_a_cycle_that_does_not_end

echo
echo "what a job can do to it"

it_believes_nothing_a_job_can_write() {
  # given a job that leaves a process under a worker's name in its unit
  places_box 1 2; all_up; seconds 1; job 1; settle
  in_cgroup "$(unit 1)" "/tmp/Runner.Worker"

  # when the job itself is over
  job_ends 1; seconds 1; systemd_settles

  # then the door opens all the same
  assert_eq "should not take a leftover for a job" "yes" "$(queued 2)"

  # given a process under that name outside the unit
  local unseen; places_box 1 2; all_up
  spawn_named "/tmp/Runner.Worker"; seconds 1
  unseen=$(holder 1)
  assert_eq "should look for workers only in the runners' units" "0" "$unseen"
}
it_believes_nothing_a_job_can_write

it_names_no_organisation_on_a_command_line() {
  # given a place of three organisations, on a host that writes down the
  # arguments of every process its scripts start: any job can read those
  local n api args found
  places_box 1 3; record_arguments

  # when runners register, one gets a job, the others are taken out, cycles
  # end, and every tool that asks GitHub something runs
  all_up; seconds 1; job 1; settle
  job_ends 1; again 1; seconds 6; systemd_settles
  for n in 1 2 3; do again "$n"; done
  gh_down second-org   # which the janitor writes to the journal, by name
  bash "${HOST_FILES}/runner-janitor.sh" >/dev/null 2>&1
  gh_up second-org
  (
    # the host's own runners, all offline and old, so that reap has work to do
    . "${GITHUB_FILES}/vendor.sh"
    confirm() { return 0; }
    # shellcheck disable=SC2034  # read by vendor.sh
    gh_list_runners() { GH_RUNNERS_PATH=$(gh_runners_path); GH_RUNNERS='[{"id":7,"name":"build-01-2-1000000000","status":"offline"}]'; }
    vendor_verify; vendor_reap; vendor_janitor; vendor_diagnose; vendor_diagnose 2
  ) >/dev/null 2>&1
  # as every converge does; the runners are younger than any file, so all stay up
  for n in 1 2 3; do echo 'Thu 2099-01-01 00:00:00.000000 UTC' > "$BOX/state/props/$(unit "$n").InactiveExitTimestamp"; done
  ( . "${HOST_FILES}/runner-admin.sh"; require_root() { :; }; main restart-idle --outdated ) >/dev/null 2>&1
  api=$(api); args=$(cat "$BOX/state/args.log")
  # Not what this test itself does with the files of its GitHub.
  found=$(grep -vF "$BOX/state/" <<<"$args" | grep -iE 'your-org|second-org|third-org' | sort -u)

  # then all of them asked GitHub about every organisation, and none is named
  for n in your-org second-org third-org; do
    assert_contains "should have registered at ${n}" "$api" "POST ${n} generate-jitconfig -> 201"
    assert_contains "should have deleted at ${n}" "$api" "DELETE ${n} "
    assert_contains "should have listed at ${n}" "$api" "GET ${n} "
  done
  assert_contains "should have seen curl's arguments" "$args" "curl --config"
  assert_contains "should have seen the logger's" "$args" "logger -t"
  assert_contains "should have seen the look at the registrations' files" "$(grep '^find ' <<<"$args")" "/registrations -type f"
  assert_contains "should have named one in the journal" "$(cat "$BOX/state/journal.log")" "second-org"
  assert_eq "should name no organisation in an argument" "" "$found"
  assert_not_contains "should have no token in one" "$args" "fixture-token"
}
it_names_no_organisation_on_a_command_line

it_tells_an_organisation_nothing_about_another() {
  # given a place of three organisations, one at work
  places_box 1 3; all_up; seconds 1; job 2; worker 3; seconds 2

  # when what a runner or its job can read is put together
  local seen; seen=$(cat "$RUN/1.place" "$RUN/3.place"; hook 3 4; find "$RUN" -maxdepth 1 -name '*.rest' -size +0)

  # then it is only that the place is taken
  assert_eq "should say taken, and nothing else" \
    "$(printf 'taken\ntaken\nThis host is finishing another job. This one starts right after it.\nWAITS')" "$seen"
}
it_tells_an_organisation_nothing_about_another

it_lets_only_the_runner_itself_read_its_place() {
  # given a runner at work and one that rests
  places_box 1 2; all_up; seconds 1; job 1; settle

  # when the files are looked at, as another runner's job would
  # then each belongs to the group of its own runner, and is closed to the rest
  assert_eq "should be closed to everybody else" "640 640" "$(stat -c %a "$RUN/1.place" "$RUN/2.place" | paste -sd' ')"
  assert_eq "should be given to the runner's own group" "gha1 $RUN/1.place.new gha2 $RUN/2.place.new" "$(sort -u "$BOX/state/chgrp.log" | paste -sd' ')"
  assert_eq "should show nobody who has the place" "600" "$(stat -c %a "$RUN/places/1")"
}
it_lets_only_the_runner_itself_read_its_place

it_leaves_no_container_of_a_job_behind() {
  # given a job that ended its wrapper before that could remove its containers
  local n; places_box 1 2; all_up; seconds 1
  if ! command -v perl >/dev/null; then pass "skipped: perl is not installed"; return 0; fi
  for n in 1 2; do
    mkdir -p "$BOX/run/user/7000$n"
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 1) or die' "$BOX/run/user/7000$n/docker.sock"
  done
  job 1; settle; again 2

  # when the runner that rested stops, and then the one that worked
  : > "$BOX/state/docker.log"; over 2
  assert_eq "should ask nothing of a runner that only rested" "" "$(cat "$BOX/state/docker.log")"
  job_ends 1; over 1

  # then they are gone before the place is anybody else's
  assert_contains "should remove what runs there" "$(cat "$BOX/state/docker.log")" "docker rm -f c1 c2"
}
it_leaves_no_container_of_a_job_behind

it_makes_room_for_the_file_that_is_mounted_over_env() {
  # given a job that left a directory, or a link, where the mount needs a file
  local n got=""
  places_box 1 2
  rm -f "$BOX/opt/actions-runner/1/.env" "$BOX/opt/actions-runner/2/.env"
  mkdir -p "$BOX/opt/actions-runner/1/.env/x"
  echo keep > "$BOX/precious"; ln -s "$BOX/precious" "$BOX/opt/actions-runner/2/.env"

  # when the service looks, as whoever runs this
  printf '#!/bin/sh\nwhile [ "$1" != -- ]; do shift; done; shift\nexec "$@"\n' > "$BOX/bin/setpriv"; chmod 0755 "$BOX/bin/setpriv"
  seconds 1
  wait "${ENV_PID[1]:-}" "${ENV_PID[2]:-}"

  # then there is a plain file, and what the link pointed at is as it was
  for n in 1 2; do got+="$(stat -c %F "$BOX/opt/actions-runner/$n/.env"), "; done
  assert_eq "should be a file again" "regular empty file, regular empty file, " "$got"
  assert_eq "should not write through the link" "keep" "$(cat "$BOX/precious")"
}
it_makes_room_for_the_file_that_is_mounted_over_env

echo
echo "starts, stops and the backoff"

it_neither_adds_to_a_backoff_nor_clears_one_by_resting() {
  # given a runner that has earned a backoff, and a place that is taken
  places_box 1 2; up 1; seconds 1
  job 1; settle
  echo 3 > "$RUN/2.fails"
  up 2

  # when it rests, is started again while resting, and rests again
  : > "$BOX/state/slept"
  again 2; again 2

  # then its count is what it was, and it waited for nothing before resting
  assert_eq "should leave the backoff as it was" "3" "$(cat "$RUN/2.fails")"
  assert_eq "should not wait out a backoff only to rest" "0" "$(wc -l < "$BOX/state/slept")"

  # when it registers and its cycle ends without a job
  job_ends 1; over 1; unit_state "$(unit 1)" inactive dead; seconds 1; systemd_settles; over 2

  # then that one counts
  assert_eq "should count a real cycle without a job" "4" "$(cat "$RUN/2.fails")"
}
it_neither_adds_to_a_backoff_nor_clears_one_by_resting

it_comes_back_without_an_old_backoff_when_its_place_is_free_again() {
  # given a runner that registered again after an outage, and had no job since
  places_box 1 2; all_up; seconds 1
  echo 6 > "$RUN/2.fails"

  # when the other organisation's job takes its place, and ends
  job 1; settle
  job_ends 1; seconds 1; systemd_settles; again 1

  # then it is back in its queue at once: it never left its listener
  assert_eq "should be back without the old wait" "yes no" "$(queued 2) $(exists "$BOX/state/restarted")"

  # when it stops because its registration is gone, which is no fault of its own
  rm -f "$BOX/state/gh/$(cat "$RUN/2.id").second-org"; seconds 6; job 1; settle

  # then nothing takes it for a failing one
  assert_eq "should rest, with no count left" "yes no" "$(rests 2) $(exists "$RUN/2.fails")"
}
it_comes_back_without_an_old_backoff_when_its_place_is_free_again

it_serves_a_backoff_once_when_its_place_is_taken_meanwhile() {
  # given a runner that waits out its backoff while the other organisation's
  # runner gets a job: the place is free when the wait begins, taken when it ends
  places_box 1 2; up 1; seconds 1; job 1; seconds 1
  mv "$RUN/places/1" "$BOX/state/taken"; echo "open 0 - 0 0 0 0" > "$RUN/places/1"
  echo 6 > "$RUN/2.fails"; touch -d '+1 minute' "$RUN/2.fails"
  cat > "$BOX/state/after-sleep" <<EOT
#!/usr/bin/env bash
# the wait is over: the count is as old, the place taken, and the service alive
touch -d '301 seconds ago' "$RUN/2.fails"
if [[ -e "$BOX/state/taken" ]]; then mv "$BOX/state/taken" "$RUN/places/1"; fi
cut -d. -f1 "$BOX/state/uptime" > "$RUN/places.alive"
EOT
  chmod 0755 "$BOX/state/after-sleep"
  : > "$BOX/state/slept"
  up 2
  assert_eq "should rest after its wait, its count as it was" "yes 300 6" "$(rests 2) $(paste -sd' ' "$BOX/state/slept") $(cat "$RUN/2.fails")"

  # when that job ends
  : > "$BOX/state/slept"
  job_ends 1; seconds 1; systemd_settles

  # then it registers without waiting a second time
  assert_eq "should register once the place is free" "yes" "$(queued 2)"
  assert_eq "should not serve the same backoff twice" "no" "$(awk '$1 > 60 { long = 1 } END { print long ? "yes" : "no" }' "$BOX/state/slept")"
}
it_serves_a_backoff_once_when_its_place_is_taken_meanwhile

it_takes_a_restart_of_ours_in_exec_start_pre_for_no_failure() {
  # given a runner that rests, whose unit is in ExecStartPre when the place opens
  places_box 1 2; up 1; seconds 1; job 1; settle; up 2
  unit_state "$(unit 2)" activating start-pre

  # when it opens
  job_ends 1; seconds 1; systemd_settles

  # then it is restarted once, registers, and nothing was counted
  assert_eq "should restart it once" "2" "$(cat "$BOX/state/restarted")"
  assert_eq "should register without a failure" "yes no" "$(queued 2) $(exists "$RUN/2.fails")"
}
it_takes_a_restart_of_ours_in_exec_start_pre_for_no_failure

it_never_starts_what_a_person_stopped_or_a_drain_holds() {
  # given a resting runner that a person stops, and one that is being drained
  places_box 1 3; all_up; seconds 1; job 1; settle; again 2; again 3
  over 2; unit_state "$(unit 2)" inactive dead
  mkdir -p "$BOX/systemd/$(unit 3).d"; : > "$BOX/systemd/$(unit 3).d/40-drain.conf"
  : > "$BOX/state/restarted"

  # when the place opens
  job_ends 1; seconds 2; systemd_settles

  # then neither comes back
  assert_eq "should leave both as they are" "" "$(cat "$BOX/state/restarted")"
  assert_not_contains "should never ask for a start" "$(cat "$BOX/state/calls.log")" "systemctl start"
  assert_not_contains "should never ask for a stop" "$(cat "$BOX/state/calls.log")" "systemctl stop"
}
it_never_starts_what_a_person_stopped_or_a_drain_holds

it_never_uses_a_name_twice() {
  # given a runner that registers three times within one second
  places_box 1 1
  cat > "$BOX/bin/date" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "+%s" ]] && { echo 1700000000; exit 0; }
exec /usr/bin/env -i PATH=/usr/bin:/bin date "$@"
EOF
  chmod 0755 "$BOX/bin/date"

  # when it does
  up 1; rm -f "$RUN/1.id"; up 1; rm -f "$RUN/1.id"; up 1
  local names; names=$(paste -sd' ' "$BOX/state/names.log")

  # then each name is another one, and still ends in the time that reap reads
  assert_eq "should make each name another" "build-01-1-1700000000 build-01-1-1700000001 build-01-1-1700000002" "$names"
  assert_eq "should still be read by its age" "3" \
    "$(for n in $names; do jq -r "${GH_MINTED}" <<<"{\"name\":\"$n\"}"; done | grep -c '^170000000[012]$')"
}
it_never_uses_a_name_twice

it_finds_a_job_in_the_users_own_slice() {
  # given a runner whose unit is where its drop-in puts it, in its user's slice
  places_box 1 2; all_up
  local dir
  dir="$BOX/cgroup/user.slice/user-70002.slice/$(unit 2)"
  mkdir -p "$dir"
  spawn_named "/opt/actions-runner/2/bin/Runner.Worker"; echo "$SPAWNED" > "$dir/cgroup.procs"

  # when the service looks
  seconds 1

  # then it sees the job there
  assert_eq "should see a worker in the user's slice" "2" "$(holder 1)"
}
it_finds_a_job_in_the_users_own_slice

it_finds_a_job_in_a_list_that_changes_under_it() {
  # given a unit whose first process ends in the moment it is looked at, which
  # takes its line out of the kernel's list, and moves the others up
  local first got; places_box 1 2; all_up
  in_cgroup "$(unit 1)" "/opt/actions-runner/1/bin/Runner.Worker"; first="$SPAWNED"
  in_cgroup "$(unit 1)" "/opt/actions-runner/1/bin/Runner.Worker"
  local list; list="$(unit_cgroup "$(unit 1)")/cgroup.procs"
  got=$(
    eval "$(declare -f proc_start | sed '1s/proc_start/real_proc_start/')"
    proc_start() {
      [[ "$1" == "$first" ]] || { real_proc_start "$@"; return; }
      printf '%s\n' "$SPAWNED" > "$list"; return 1
    }
    find_worker 1; echo "$? ${W_PID[1]:-none}"
  )

  # when the service looks for a worker
  # then it finds the one that is there
  assert_eq "should miss no process because another one ended" "0 ${SPAWNED}" "$got"
}
it_finds_a_job_in_a_list_that_changes_under_it

it_drops_a_holder_of_another_number_of_places() {
  # given what is left from a time with two places, where runner 4 had place 2
  places_box 2 2; printf 'closed 4 - 5 5 0 0\n' > "$RUN/places/1"

  # when the service starts
  service_starts

  # then that runner has nothing to do with place 1
  assert_eq "should not believe in a holder of another place" "0" "$(holder 1)"
}
it_drops_a_holder_of_another_number_of_places

echo
echo "resting"

it_rests_without_the_disk_guard_doing_anything() {
  # given a runner that starts while its place is taken, on a disk that is full
  places_box 1 2 RUNNER_DISK_SOFT=0; all_up; seconds 1; job 1; seconds 1
  mkdir -p "$BOX/home/gha2" "$BOX/opt/hostedtoolcache-gha2/node/20"
  guard() {
    ( . "${HOST_FILES}/runner-diskguard.sh"
      ensure_root_dir() { mkdir -p "$1"; }; runner_uid() { id -u; }; as_runner() { shift; "$@"; }
      main 2 ) >/dev/null 2>&1
  }

  # when its guard runs
  rm -f "$RUN/2.rest"; guard

  # then the caches are as they were, and this start will not register,
  # whatever the door does before gha-jitconfig runs
  assert_eq "should not empty caches while another one's job works" "yes" "$(exists "$BOX/opt/hostedtoolcache-gha2/node/20")"
  assert_eq "should decide for this start that it rests" "yes" "$(rests 2)"
  printf 'open 0 - 0 0 0 0\n' > "$RUN/places/1"; : > "$BOX/state/api.log"; up 2
  assert_eq "should not register without its guard" "0" "$(count_api POST)"

  # when it starts again with the place open
  rm -f "$RUN/2.rest"; guard

  # then the guard does its work: the moment in which these caches are freed
  assert_eq "should empty the caches when the place is open" "no" "$(exists "$BOX/opt/hostedtoolcache-gha2/node/20")"
}
it_rests_without_the_disk_guard_doing_anything

# a_full_disk <percent> - a job at work, a runner without labels beside it, and
# a disk with the caches of both that is that full
a_full_disk() {
  places_box 1 2; mkdir -p "$BOX"/home/gha{1,2} "$BOX"/opt/hostedtoolcache-gha{1,2}
  all_up; seconds 1; job 1; settle; echo "$1" > "$BOX/state/disk"
}
restarted() { grep -c . "$BOX/state/restarted" 2>/dev/null || true; }
looks()     { cat "$BOX/state/df.log" 2>/dev/null | wc -l; }

it_restarts_a_runner_when_its_place_opens_on_a_full_disk() {
  # given a disk just below the threshold of the disk guard
  a_full_disk 74; seconds 30
  assert_eq "should not measure the disk while a job works" "0" "$(looks)"

  # when the place opens
  job_ends 1; settle; seconds 30

  # then the runner has its labels back, and keeps its registration
  assert_eq "should give the labels back below the threshold" "yes 102 no" "$(queued 2) $(cat "$RUN/2.id") $(exists "$BOX/state/restarted")"
  assert_eq "should measure once: its home and its tool cache" "$BOX/home/gha2 $BOX/opt/hostedtoolcache-gha2" "$(xargs < "$BOX/state/df.log")"

  # given a disk at the threshold
  a_full_disk 75; : > "$BOX/state/api.log"

  # when the place opens
  job_ends 1; seconds 1
  assert_eq "should not have it in its queue before the restart" "no" "$(queued 2)"
  systemd_settles; seconds 1

  # then its unit starts again, so its guard frees its caches before it registers
  assert_eq "should restart it instead" "yes 103 2" "$(queued 2) $(cat "$RUN/2.id") $(cat "$BOX/state/restarted")"
  assert_eq "should not give the old registration its labels back" "0" "$(count_api 'PUT second-org 102/labels')"
  assert_contains "should say why" "$(cat "$BOX/state/service.log")" "runner 2: the disk of its caches is 75% full - restarted its unit"

  # when the disk stays full, and nobody works
  seconds 200; systemd_settles
  assert_eq "should not restart it again" "1 2 yes" "$(restarted) $(looks) $(queued 2)"

  # when a job later the place opens once more
  again 1; seconds 6; systemd_settles; job 1; settle; job_ends 1; settle
  assert_eq "should restart it once for each time that the place opens" "2 yes" "$(restarted) $(queued 2)"
}
it_restarts_a_runner_when_its_place_opens_on_a_full_disk

it_gives_the_labels_back_when_it_cannot_restart() {
  # given a full disk, and a runner that is given a job in this very moment, one
  # that systemd says nothing about, or one that is being drained
  local rc got
  for rc in 0 2 drain; do
    a_full_disk 99

    # when the place opens
    job_ends 1
    got=$(
      if [[ "$rc" == drain ]]; then mkdir -p "$BOX/systemd/$(unit 2).d"; : > "$BOX/systemd/$(unit 2).d/40-drain.conf"
      else runner_busy() { return "$rc"; }; fi
      settle; echo "$(queued 2) $(cat "$RUN/2.id") $(exists "$BOX/state/restarted")" )

    # then nobody restarts it
    assert_eq "should leave its unit alone (${rc})" "yes 102 no" "$got"
  done

  # given a systemd that refuses, and one that does not get to it
  a_full_disk 99
  mv "$BOX/bin/systemctl" "$BOX/bin/systemctl.asked"
  # shellcheck disable=SC2016  # the stand-in's own
  printf '#!/usr/bin/env bash\n[[ "$1" != try-restart ]] || exit 1\nexec "%s" "$@"\n' "$BOX/bin/systemctl.harness" > "$BOX/bin/systemctl"
  chmod 0755 "$BOX/bin/systemctl"
  job_ends 1; seconds 1
  assert_eq "should give them back at once when systemd refuses" "yes 102" "$(queued 2) $(cat "$RUN/2.id")"
  a_full_disk 99
  job_ends 1; seconds 30
  assert_eq "should ask for one restart" "no 1" "$(queued 2) $(grep -c . "$BOX/state/restarts")"
  seconds 40
  assert_eq "should give them back after a minute without it" "yes 102 1" "$(queued 2) $(cat "$RUN/2.id") $(grep -c . "$BOX/state/restarts")"
}
it_gives_the_labels_back_when_it_cannot_restart

it_sits_out_until_the_place_is_free_or_the_service_is_gone() {
  # given a runner that rests
  places_box 1 2; all_up; seconds 1; job 1; settle; again 2
  sit() { # <what each look finds, one word a look>
    ( LOOK=("$@"); I=0
      . "${GITHUB_FILES}/gha-run-ephemeral.sh"
      sleep() { case "${LOOK[$I]:-end}" in
                  taken) echo taken > "$RUN/2.place" ;; free) echo free > "$RUN/2.place" ;;
                  dead) advance 40 ;; end) echo "still there"; exit 0 ;; esac; I=$(( I + 1 )); }
      main 2; ) 2>&1; echo "looks=$?"
  }

  # when the place stays taken, opens, or nothing answers any more
  local stays opens dead
  stays=$(sit taken taken); opens=$(sit taken free); dead=$(sit taken dead)

  # then it stays only as long as the place is taken, never starts the runner,
  # and ends well, so that systemd starts it again
  assert_eq "should stay while the place is taken" "still there" "$(head -1 <<<"$stays")"
  assert_eq "should end when the place is free" "looks=0" "$opens"
  assert_eq "should end when nothing answers" "looks=0" "$dead"
}
it_sits_out_until_the_place_is_free_or_the_service_is_gone

it_rests_when_its_own_last_job_never_seems_to_end() {
  # given a runner whose cycle is over, and a service that answers but cannot see it
  places_box 1 2; all_up; seconds 1; job 1; seconds 1; over 1

  # when it starts again
  : > "$BOX/state/slept"
  BLIND=1 up 1

  # then it gives up after a minute, long before the start's own limit, and
  # rests: what it waited for may be another organisation's job
  assert_eq "should wait a minute at most" "$(bash -c '. "$1"; echo "$OWN_LIMIT"' _ "${GITHUB_FILES}/gha-jitconfig.sh")" "$(wc -l < "$BOX/state/slept")"
  assert_eq "should rest, registered nowhere" "0 yes no" "${START_STATUS} $(rests 1) $(queued 1)"
}
it_rests_when_its_own_last_job_never_seems_to_end

it_lets_a_job_start_that_the_service_never_saw() {
  # given a service that answers and never sees this job
  places_box 1 2; all_up; seconds 1

  # when the hook has looked for half a minute
  local out; out=$(hook 2 60)

  # then the job starts, and its log says why
  assert_contains "should not wait for ever" "$out" "did not see this one. This job starts without waiting."
}
it_lets_a_job_start_that_the_service_never_saw

it_does_not_take_the_last_jobs_place_for_its_own() {
  # given a place file that still says "mine" from the runner's last cycle
  places_box 1 2; all_up; seconds 1
  printf 'mine %032x\n' 999 > "$RUN/2.place"

  # when the next job's hook reads it
  # then it does not start on the strength of that
  assert_contains "should wait to be seen itself" "$(hook 2 5)" "WAITS"
}
it_does_not_take_the_last_jobs_place_for_its_own

echo
echo "the tools"

it_verifies_a_resting_runner_only_while_its_place_is_taken() {
  # given a host at work: one runner with a job, one that rests
  places_box 1 2; all_up; seconds 1; job 1; settle; again 2
  probe() { ( . "${GITHUB_FILES}/vendor.sh"; sleep() { :; }; load_host_env; eval "$1" ) 2>&1; echo "rc=$?"; }
  local good bad down

  # when it is checked; and again when the runner rests although the job is
  # over; and again when the service is dead
  good=$(probe gh_verify_places)
  over 1; bad=$(probe gh_verify_places)
  advance 60; down=$(probe gh_verify_places)

  # then only the first is well
  assert_contains "should call a runner that rests for a reason healthy" "$good" "rests while runner 1 has a job in place 1"
  assert_contains "should pass" "$good" "rc=0"
  assert_contains "should fail for a runner that rests for no reason" "$bad" "rests although no job is in place 1"
  assert_contains "should fail" "$bad" "rc=1"
  assert_contains "should fail when the service does not answer" "$down" "does not answer"
}
it_verifies_a_resting_runner_only_while_its_place_is_taken

it_counts_no_resting_runner_as_missing_at_github() {
  # given a host at work, whose second organisation rests in one place of two
  places_box 2 2; all_up; seconds 1; job 1; settle; again 3

  # when that organisation's registration is checked
  local out
  out=$( ( id() { echo 0; }; stat() { echo "600 root"; }; gh_verify_one second-org; echo "rc=$?" ) 2>&1 )

  # then one runner is all it should have there
  assert_contains "should expect only the runner that does not rest" "$out" "rc=0"
  assert_not_contains "should not call it a restart loop" "$out" "restart loop"
}
it_counts_no_resting_runner_as_missing_at_github

it_sees_a_runner_without_labels_whose_place_is_free() {
  # given a host at work: one runner with a job, one without labels
  places_box 1 2; all_up; seconds 1; job 1; settle
  look_for() { # <what happens while it waits>
    ( . "${GITHUB_FILES}/vendor.sh"; load_host_env; sleep() { eval "$MEANWHILE"; }; MEANWHILE="$1"
      id() { echo 0; }; stat() { echo "600 root"; }; log() { echo "janitor: $*"; }; hostname() { echo build-01; }
      gh_verify_one second-org; echo "rc=$?"; gh_janitor_one second-org ) 2>&1
  }
  local fine opens left; fine=$(look_for :)

  # when its place has just opened, and gets its labels back in time; and when
  # nobody gives them back
  job_ends 1; over 1
  left=$(look_for :)
  opens=$(look_for 'seconds 1')

  # then only the last is a fault, and both verify and the janitor see it
  assert_contains "should call a runner without labels healthy while its place is taken" "$fine" "rc=0"
  assert_not_contains "should say nothing about it in the journal" "$fine" "janitor:"
  assert_contains "should fail verify for one whose place is free" "$left" "gha-runner@2: has no labels at GitHub although its place is free"
  assert_contains "should fail" "$left" "rc=1"
  assert_contains "should say so in the journal" "$left" "janitor: RUNNER 2 HAS NO LABELS AT GITHUB"
  assert_contains "should give a place that has just opened its time" "$opens" "rc=0"
}
it_sees_a_runner_without_labels_whose_place_is_free

it_shows_who_has_a_place_and_since_when() {
  # given a job at work for a minute, one that waits, a runner that rests, and
  # one without labels
  places_box 1 4; all_up; seconds 1; job 1; settle; again 3; worker 2; seconds 60

  # when each runner is looked at
  local out; out=$(gh_diagnose_place 1; gh_diagnose_place 2; gh_diagnose_place 3; gh_diagnose_place 4)

  # then it says who has the place, since when, and who waits for it
  assert_contains "should name the runner at work" "$(sed -n 1p <<<"$out")" "1, its own for 6"
  assert_contains "should say that a job waits, and for whom" "$(sed -n 2p <<<"$out")" "runner 1's for 6"
  assert_contains "should make a waiting job stand out" "$(sed -n 2p <<<"$out")" "THIS RUNNER HAS A JOB THAT WAITS FOR IT"
  assert_contains "should say that a runner rests" "$(sed -n 3p <<<"$out")" "it rests, registered nowhere"
  assert_contains "should say that a runner has no labels" "$(sed -n 4p <<<"$out")" "it has no labels at GitHub, so it gets no new job"
}
it_shows_who_has_a_place_and_since_when

echo
echo "a host without places"

it_changes_nothing_without_places() {
  # given a host as 1.2.0 leaves it: further registrations, no places
  places_box 1 2; sed -i '/^RUNNER_PLACE/d' "$BOX/host.env"; load_host_env
  rm -rf "$RUN/places" "$RUN"/*.place "$RUN/places.alive"

  # when both runners start, although a place file claims the opposite
  mkdir -p "$RUN/places"; echo 'closed 1 - 1 1 0 0' > "$RUN/places/1"; echo 001000 > "$RUN/places.alive"
  up 1; up 2

  # then both register, and the hook and the service have nothing to do
  assert_eq "should register every runner" "yes no yes no" "$(registered 1) $(rests 1) $(registered 2) $(rests 2)"
  assert_eq "should give it all its labels at once, as before" 'fixed=["self-hosted"]' "$(grep -hv '^name=' "$BOX/state/gh/102.second-org")"
  assert_eq "should ask GitHub for nothing else" "2 POST" "$(api | cut -d' ' -f1 | uniq -c | xargs)"
  assert_eq "should let a job start at once" "" "$(hook 2 3)"
  exec_stop 2
  assert_eq "should not ask for labels when a runner stops" "2 POST" "$(api | cut -d' ' -f1 | uniq -c | xargs)"
  assert_contains "should refuse to run the service" "$( ( setup ) 2>&1 )" "this host has no places"
}
it_changes_nothing_without_places

finish
