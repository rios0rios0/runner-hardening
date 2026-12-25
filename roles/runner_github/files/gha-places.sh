#!/usr/bin/env bash
#
# gha-places - the root service of a host with runner_places: it decides whose
# job works in each place (PLACES in lib.sh). Installed 0700 root by the
# runner_github role from roles/runner_github/files/gha-places.sh, and run by
# gha-places.service, only on a host that has places.
#
# Once a second it looks for a job's worker in the cgroup of every runner. That
# is the truth; what it writes down under /run is only what the others read.
# So it can be restarted at any moment: it finds the same workers again, and
# the one thing it had begun, in <n>.gone.
#
#   a worker appears    the door of its place closes. Then, and only then, the
#                       registrations of the others are deleted, each with its
#                       own organisation's PAT, and their units restarted, so
#                       they rest. One that had already been given a job is
#                       refused by GitHub (422): that job waits in its hook.
#   the worker is gone  the door opens and the others may register again, while
#                       the unit still cleans up after the job.
#   its cycle is over   the place goes to the job that has waited longest, if
#                       one was handed over meanwhile.
#
# It never starts a unit and never stops one. try-restart is all it asks of
# systemd: a unit that a person or a drain stopped stays down.
#
# Nothing here waits: whatever talks to GitHub runs in the background, one
# request at a time for each runner, so an organisation whose token expired or
# whose API is slow holds up nobody else. The loop itself reads /proc and the
# cgroups with the shell alone, and starts a process only when something changes.
set -uo pipefail
export LC_ALL=C
umask 022

# shellcheck source=../../runner_host/files/lib.sh
. "${RUNNER_LIB_DIR:-/usr/local/lib/runner-hardening}/lib.sh" || exit 1

# A cycle that is not over this long after its worker went is one that hangs,
# or that a job holds up. Restarting its unit ends it for certain.
CLEANUP_LIMIT=300
# Seconds before a registration that could not be deleted is tried again: at
# first, and at most. A job that was just handed over shows its worker within
# seconds, so a refusal (422) needs no hurry.
RETRY_FIRST=5
RETRY_MOST=60
RETRY_BUSY=15
# Seconds a runner whose registration is gone may take to be restarted, while
# systemd does not say whether it has a job, or refuses.
RESTART_LIMIT=60
# One line for a failure that lasts, this often.
SAY_AGAIN=300

# run_dir, asked once: a $(...) is a process, and this would be several a second.
RUN_DIR=""
NOTE_ID=""; NOTE_INV=""; NOTE_STEP=""

declare -A UIDS=() W_PID=() W_START=() W_INV=() TOLD=() WRITTEN=()
declare -A DOOR=() HOLDER=() INV=() START=() SINCE=() LAST=() TURN_END=() GONE=()
declare -A DROP_PID=() DROP_AT=() DROP_WAIT=() DROP_SAID=() ENV_PID=()

# proc_start <pid> -> PROC_START, when the process started, in ticks since the
# boot; 1 when there is no such process any more
proc_start() {
  local line
  local -a f=()
  { IFS= read -r line < "/proc/${1}/stat"; } 2>/dev/null || return 1
  # The name in the second field may hold spaces and parentheses.
  read -ra f <<<"${line##*) }"
  [[ "${f[0]:-Z}" != "Z" && "${f[0]}" != "X" && "${f[19]:-}" =~ ^[0-9]+$ ]] || return 1
  PROC_START="${f[19]}"
}

# find_worker <n> -> 0 when runner n's unit has a job's worker, which is then
# in W_PID, W_START and W_INV. The first one of the cycle, by its start: a
# job's own process may carry the same words in its command line.
find_worker() {
  local n="$1" unit dir pid best="" best_start=0
  local -a pids=() cmd=()
  if [[ -n "${W_PID[$n]:-}" ]]; then
    if proc_start "${W_PID[$n]}" && [[ "$PROC_START" == "${W_START[$n]}" ]]; then return 0; fi
    unset "W_PID[$n]" "W_START[$n]" "W_INV[$n]"
  fi
  if [[ -z "${UIDS[$n]:-}" ]]; then
    # Not there yet, on a host that is being converged: asked again, not each second.
    if [[ -v "UIDS[$n]" ]] && (( UPTIME % 15 != 0 )); then return 1; fi
    UIDS[$n]=$(runner_uid "$n") || UIDS[$n]=""
    [[ -n "${UIDS[$n]}" ]] || return 1
  fi
  unit="${RUNNER_UNIT}@${n}.service"
  # Its user's slice, or the slice of a unit installed before Slice= named that.
  for dir in "${RUNNER_CGROUP_ROOT}/user.slice/user-${UIDS[$n]}.slice/${unit}" \
             "${RUNNER_CGROUP_ROOT}/${RUNNER_SLICE}/${unit}"; do
    [[ -r "${dir}/cgroup.procs" ]] || continue
    # Whole, and then line by line: the kernel's list changes under a read loop.
    { mapfile -t pids < "${dir}/cgroup.procs"; } 2>/dev/null || continue
    for pid in ${pids[@]+"${pids[@]}"}; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      cmd=()
      { mapfile -d '' -t cmd < "/proc/${pid}/cmdline"; } 2>/dev/null || continue
      [[ "${cmd[*]:-}" =~ $RUNNER_WORKER_PATTERN ]] || continue
      proc_start "$pid" || continue
      if [[ -z "$best" ]] || (( PROC_START < best_start )); then best="$pid"; best_start="$PROC_START"; fi
    done
  done
  [[ -n "$best" ]] || return 1
  W_PID[$n]="$best"; W_START[$n]="$best_start"
  W_INV[$n]=$(invocation_of "$n")
}

# invocation_of <n> -> the unit's InvocationID, "-" when systemd has no answer
invocation_of() {
  local v; v=$(unit_prop "$1" InvocationID)
  [[ "$v" =~ ^[0-9a-f]+$ ]] || v="-"
  printf '%s\n' "$v"
}

# cycle_over <n> <invocation> - is the unit past the cycle that ran the job?
# Only what systemd says: another invocation, or a state between two cycles.
cycle_over() {
  local now
  now=$(invocation_of "$1")
  if [[ "$2" != "-" && "$now" != "-" && "$now" != "$2" ]]; then return 0; fi
  case "$(unit_prop "$1" SubState)" in
    dead|failed|auto-restart*|dead-before-auto-restart|failed-before-auto-restart|start-pre) return 0 ;;
  esac
  return 1
}

# drained <n> - <sbin>-admin drain is taking the runner out: it is not started again
drained() { [[ -e "$(dropin_dir "$1")/40-drain.conf" ]]; }

# others_let_in <p> <n> - is there anybody a turn could be for? Not where the
# others of the place are stopped, disabled or drained.
others_let_in() {
  local m
  for (( m = $1; m <= RUNNER_COUNT; m += RUNNER_PLACES )); do
    (( m != $2 )) || continue
    drained "$m" && continue
    case "$(unit_prop "$m" ActiveState)" in active|activating|deactivating|reloading) return 0 ;; esac
  done
  return 1
}

# write_state <file> <text> [<group>] - whole or not at all: others read it at
# any moment. Root's, and with <group> readable by that group alone.
write_state() {
  local tmp="${1}.new"
  (umask 077; printf '%s\n' "$2" > "$tmp") || return 1
  if [[ -n "${3:-}" ]]; then chgrp "$3" "$tmp" && chmod 0640 "$tmp" || return 1; fi
  mv -f "$tmp" "$1"
}

# tell <n> <text> - what runner n may know of its place, when that changed
tell() {
  [[ "${TOLD[$1]:-}" != "$2" ]] || return 0
  if write_state "${RUN_DIR}/${1}.place" "$2" "$(runner_user "$1")" 2>/dev/null; then TOLD[$1]="$2"; fi
}

# restore_place <p> - what the service knew before it was restarted. A holder
# that is not of this place any more (another number of places) is dropped.
restore_place() {
  local p="$1"
  read_place "$p"
  if (( PL_HOLDER != 0 )) && { (( PL_HOLDER > RUNNER_COUNT )) || [[ "$(place_of "$PL_HOLDER")" != "$p" ]]; }; then
    PL_HOLDER=0; PL_DOOR="open"
  fi
  DOOR[$p]="$PL_DOOR"; HOLDER[$p]="$PL_HOLDER"; INV[$p]="$PL_INV"; START[$p]="$PL_START"
  SINCE[$p]="$PL_SINCE"; LAST[$p]="$PL_LAST"; TURN_END[$p]="$PL_UNTIL"; GONE[$p]=""
}

# restart_deaf <n> <id> <invocation> - runner n's registration <id> is gone, so
# the listener of that invocation waits for work that cannot come: restarts its
# unit. Again each second while systemd cannot say whether a job is there. 1 when
# it is still as it was at the end; the note in <n>.gone then has it tried again.
restart_deaf() {
  local n="$1" id="$2" inv="$3" now i rc
  for (( i = 0; i < RESTART_LIMIT; i++ )); do
    # Another cycle by now: its registration is not the one that is gone.
    now=""
    { read -r now < "${RUN_DIR}/${n}.id"; } 2>/dev/null || true
    [[ "$now" == "$id" ]] || return 0
    now=$(invocation_of "$n")
    if [[ "$inv" != "-" && "$now" != "-" && "$now" != "$inv" ]]; then return 0; fi
    if runner_rests "$n"; then return 0; fi
    rc=0; runner_busy "$n" || rc=$?
    if (( rc == 0 )); then return 0; fi
    if (( rc == 1 )) && timeout 10 systemctl try-restart --no-block "$(unit_of "$n")"; then return 0; fi
    sleep 1
  done
  return 1
}

# read_note <n> -> NOTE_ID, NOTE_INV and NOTE_STEP, from <n>.gone. No process.
read_note() {
  NOTE_ID=""; NOTE_INV=""; NOTE_STEP=""
  { read -r NOTE_ID NOTE_INV NOTE_STEP < "${RUN_DIR}/${1}.gone"; } 2>/dev/null || true
}

# drop_registration <n> <id> - in the background: takes runner n out of its
# organisation's queue, and restarts its unit, which then rests. Each step is
# noted before the next, so that a service which is restarted in between, by a
# converge or by a crash, goes on where this one was: nobody else would ever look
# at a listener whose registration is gone.
# 0 done, 22 GitHub says it has a job, 1 anything else.
drop_registration() {
  local n="$1" id="$2" reg="" inv gone="${RUN_DIR}/${1}.gone"
  read_note "$n"
  if [[ "$NOTE_ID" == "$id" ]]; then inv="${NOTE_INV:--}"; else inv=$(invocation_of "$n"); NOTE_STEP="asked"; fi
  if [[ "$NOTE_STEP" == "asked" ]]; then
    if [[ -s "${RUN_DIR}/${n}.reg" ]]; then reg="$(< "${RUN_DIR}/${n}.reg")"; fi
    # Read for each request, never kept: a rotation replaces the PAT under us.
    if ! gh_load "$reg" || [[ -z "$GHA_PAT" ]]; then return 1; fi
    write_state "$gone" "$id $inv asked" || return 1
    # shellcheck disable=SC2034  # gh_api's, in vendor.sh
    GH_TIMEOUT=20
    gh_api DELETE "$(gh_runners_path)/${id}"
    case "$GH_CODE" in
      # GitHub deletes a runner only while it has no job, so nothing is lost now.
      204) ;;
      # Gone already. After a job that is how it should be, and the unit is
      # cleaning up; otherwise its listener waits for work that cannot come.
      404) if cycle_ran_a_job "$(runner_dir "$n")" "${RUN_DIR}/${n}.jit"; then write_state "$gone" "$id $inv done"; return 0; fi ;;
      # GitHub said no, so it is still there, and its listener hears of a job.
      [1-9]*) rm -f "$gone"; if [[ "$GH_CODE" == 422 ]]; then return 22; fi; return 1 ;;
      # No answer: it may be gone. Asked again, also once the door is open.
      *) return 1 ;;
    esac
    write_state "$gone" "$id $inv gone"
  fi
  restart_deaf "$n" "$id" "$inv" || return 1
  write_state "$gone" "$id $inv done"
}

# close_out <n> <door> - runner n is not the one that works, and has no job: sees
# to it that its registration goes. Called each second. While the door is open it
# only finishes what it had begun.
close_out() {
  local n="$1" door="$2" id="" rc=0
  if [[ -n "${DROP_PID[$n]:-}" ]]; then
    if kill -0 "${DROP_PID[$n]}" 2>/dev/null; then return 0; fi
    wait "${DROP_PID[$n]}" 2>/dev/null || rc=$?
    unset "DROP_PID[$n]"
    case "$rc" in
      0)  DROP_WAIT[$n]="$RETRY_FIRST"; DROP_AT[$n]=0 ;;
      22) DROP_AT[$n]=$(( UPTIME + RETRY_BUSY )) ;;
      *)  DROP_AT[$n]=$(( UPTIME + ${DROP_WAIT[$n]:-$RETRY_FIRST} ))
          DROP_WAIT[$n]=$(( ${DROP_WAIT[$n]:-$RETRY_FIRST} * 2 ))
          if (( DROP_WAIT[$n] > RETRY_MOST )); then DROP_WAIT[$n]="$RETRY_MOST"; fi
          if [[ -z "${DROP_SAID[$n]:-}" ]] || (( UPTIME - DROP_SAID[$n] >= SAY_AGAIN )); then
            echo "runner ${n}: its registration could not be deleted (see: ${RUNNER_SBIN_PREFIX}-admin verify). A job it is given now waits for its place"
            DROP_SAID[$n]="$UPTIME"
          fi ;;
    esac
  fi
  (( UPTIME >= ${DROP_AT[$n]:-0} )) || return 0
  { read -r id < "${RUN_DIR}/${n}.id"; } 2>/dev/null || true
  [[ "$id" =~ ^[0-9]+$ ]] || return 0
  read_note "$n"
  if [[ "$NOTE_ID" == "$id" ]]; then
    [[ "$NOTE_STEP" != "done" ]] || return 0
  else
    [[ "$door" == "closed" ]] || return 0
  fi
  drop_registration "$n" "$id" &
  DROP_PID[$n]=$!
}

# wake <p> - the door has opened: every runner of the place that rests starts
# again, and registers. One that this misses sees it for itself (gha-run-ephemeral).
wake() {
  local n
  for (( n = $1; n <= RUNNER_COUNT; n += RUNNER_PLACES )); do
    DROP_AT[$n]=0
    runner_rests "$n" || continue
    drained "$n" && continue
    timeout 10 systemctl try-restart --no-block "$(unit_of "$n")" || true
  done
}

# keep_env_a_file <n> - systemd mounts a file of root's over the tree's .env
# (instance.conf.j2), for every command of the unit. It cannot where a job left a
# directory, so the unit would fail before its first command, from then on, and
# only somebody outside of it can put that right. As the runner's user, and in
# the background: the job chose how much there is to delete.
keep_env_a_file() {
  local n="$1" env="${RUNNER_BASE}/${1}/.env"
  [[ -L "$env" ]] || { [[ -e "$env" && ! -f "$env" ]]; } || return 0
  if [[ -n "${ENV_PID[$n]:-}" ]] && kill -0 "${ENV_PID[$n]}" 2>/dev/null; then return 0; fi
  # shellcheck disable=SC2016  # the inner sh expands its own argument
  as_runner "$n" timeout -s KILL 60 sh -c 'rm -rf -- "$1" && : > "$1"' _ "$env" &
  ENV_PID[$n]=$!
}

# look_at <p> - one place, once a second
look_at() {
  local p="$1" n first="" h="${HOLDER[$1]}" state was="${DOOR[$1]}"

  if (( h != 0 )) && ! { find_worker "$h" && [[ "${W_START[$h]}" == "${START[$p]}" ]]; }; then
    if [[ -z "${GONE[$p]}" ]]; then
      GONE[$p]="$UPTIME"; LAST[$p]="$h"; TURN_END[$p]=0
      if (( RUNNER_PLACE_TURN > 0 )) && others_let_in "$p" "$h"; then TURN_END[$p]=$(( UPTIME + RUNNER_PLACE_TURN )); fi
    fi
    if cycle_over "$h" "${INV[$p]}"; then
      echo "place ${p}: runner ${h} is done"
      h=0; HOLDER[$p]=0; GONE[$p]=""
    elif (( UPTIME - GONE[$p] >= CLEANUP_LIMIT )); then
      echo "place ${p}: runner ${h} has not ended ${CLEANUP_LIMIT}s after its job - restarting its unit"
      GONE[$p]="$UPTIME"
      timeout 10 systemctl try-restart --no-block "$(unit_of "$h")" || true
    fi
  fi

  # Who else has a job here. Not the holder: whatever is left in its unit
  # under a worker's name is of the job that is over.
  for (( n = p; n <= RUNNER_COUNT; n += RUNNER_PLACES )); do
    (( n != h )) || continue
    find_worker "$n" || continue
    if [[ -z "$first" ]] || (( W_START[$n] < W_START[$first] )); then first="$n"; fi
  done
  if (( h == 0 )) && [[ -n "$first" ]]; then
    h="$first"
    HOLDER[$p]="$h"; INV[$p]="${W_INV[$h]}"; START[$p]="${W_START[$h]}"; SINCE[$p]="$UPTIME"
    echo "place ${p}: runner ${h} has a job"
  fi
  if [[ -n "$first" ]] || { (( h != 0 )) && [[ -z "${GONE[$p]}" ]]; }; then DOOR[$p]="closed"; else DOOR[$p]="open"; fi

  # The order everything rests on: the closed door is written before any
  # registration is read, and gha-jitconfig does the opposite.
  state="${DOOR[$p]} ${HOLDER[$p]} ${INV[$p]} ${START[$p]} ${SINCE[$p]} ${LAST[$p]} ${TURN_END[$p]}"
  if [[ "${WRITTEN[$p]:-}" != "$state" ]]; then
    # Not written is not decided: the next look tries again, and until then
    # nobody is told anything and nothing is deleted.
    write_state "${RUN_DIR}/places/${p}" "$state" || return 0
    WRITTEN[$p]="$state"
  fi
  for (( n = p; n <= RUNNER_COUNT; n += RUNNER_PLACES )); do
    if (( n == h )); then
      tell "$n" "mine ${INV[$p]}"
    elif [[ "${DOOR[$p]}" == "closed" ]]; then
      tell "$n" "taken"
    else
      tell "$n" "free"
    fi
    if (( n != h )) && [[ -z "${W_PID[$n]:-}" ]]; then
      close_out "$n" "${DOOR[$p]}"
      keep_env_a_file "$n"
    fi
  done
  if [[ "$was" == "closed" && "${DOOR[$p]}" == "open" ]]; then wake "$p"; fi
}

# look - every place, and then the sign of life. Last, so that it never covers
# for a look that hangs.
look() {
  local p
  read_uptime || return 0
  for (( p = 1; p <= RUNNER_PLACES; p++ )); do look_at "$p"; done
  # Written over the old one, never emptied first: whoever reads an empty file
  # would take the service for dead.
  printf '%012d\n' "$UPTIME" 1<> "${RUN_DIR}/places.alive"
}

setup() {
  local p
  load_host_env || die "cannot read ${RUNNER_HOST_ENV:-/etc/runner-hardening/host.env}"
  load_vendor
  has_hook gh_load || die "no GitHub hooks beside lib.sh (vendor.sh)"
  places_on || die "this host has no places (runner_places)"
  [[ -n "${RUNNER_WORKER_PATTERN:-}" ]] || die "host.env names no RUNNER_WORKER_PATTERN"
  ensure_run_dir
  RUN_DIR="$(run_dir)"
  ensure_root_dir "${RUN_DIR}/places" 0700
  for (( p = 1; p <= RUNNER_PLACES; p++ )); do restore_place "$p"; done
}

main() {
  local tick
  # gha-places outdated: 0 when the service that runs is older than what is
  # installed. For the converge, which then restarts it.
  if [[ "${1:-}" == "outdated" ]]; then
    load_host_env || die "cannot read ${RUNNER_HOST_ENV:-/etc/runner-hardening/host.env}"
    load_vendor
    places_outdated
    return
  fi
  setup
  echo "${RUNNER_PLACES} place(s) for ${RUNNER_COUNT} runner(s)"
  # A pipe nobody writes to: reading it with a timeout is a sleep that starts
  # no process.
  exec {tick}<> <(:)
  while :; do
    look
    read -rt 1 -u "$tick" || true
  done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
