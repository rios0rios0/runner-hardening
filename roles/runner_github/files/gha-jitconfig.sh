#!/usr/bin/env bash
#
# gha-jitconfig <n> - runs as root via systemd ExecStartPre=+, after the disk
# guard. Mints a single-use JIT runner config and drops it where exactly one
# runner user can read it. The PAT never leaves this process. Installed 0700
# root by the runner_github role from roles/runner_github/files/gha-jitconfig.sh.
#
# Reads ${RUNNER_CONFIG_DIR}/env and /pat (/etc/github-runner, in the
# installer's exact format) for what to register, or, for a runner given to a
# further registration, that registration's own env and PAT (REGISTRATIONS in
# vendor.sh, which defines the lookup); host.env for where.
set -euo pipefail

# shellcheck source=../../runner_host/files/lib.sh
. "${RUNNER_LIB_DIR:-/usr/local/lib/runner-hardening}/lib.sh"

# ===========================================================================
# HEAVY JOBS
#
# The resource policy caps what all the runners on a box use together, not how
# the jobs inside that cap are mixed, and one kind of job does not mix. A CodeQL
# analysis sizes itself from the whole machine and, on a mid-sized codebase,
# fills its runner's entire memory ceiling and swaps on top. Two on one box
# overrun gha.slice, swap fills, and the kernel kills one of them. A runner
# cannot refuse such a job: it only learns what it was given once it has it.
#
# Where the job is sent can prevent the overlap. The first GHA_HEAVY_RUNNERS
# runners on a box also register with the label `heavy`, so a workflow that
# sends its analysis to `[self-hosted, heavy]` never has more than that many
# of them on one box - a second one queues instead of stacking. Every other job
# still runs on every runner, the heavy ones included.
#
# Defined here, behind the main guard, so the test suite sources this file and
# checks the labels a runner registers with.
# ===========================================================================

# runner_labels <runner number> <labels> <heavy runner count> -> this runner's labels
runner_labels() {
  local n="$1" list="$2" heavy="$3"
  [[ "$heavy" =~ ^[0-9]+$ ]] || heavy=0
  if [[ "$n" =~ ^[1-9][0-9]*$ ]] && (( n <= 10#$heavy )) \
     && [[ ",${list}," != *",heavy,"* ]]; then
    list="${list},heavy"
  fi
  printf '%s\n' "$list"
}

# ===========================================================================
# PLACES (lib.sh) - on a host with runner_places, a runner whose place is taken
# registers nowhere. Its unit still comes up and rests in ExecStart
# (gha-run-ephemeral): a job may take hours, and ExecStartPre has 15 minutes.
#
# It registers with one label that no job asks for, and gets its own afterwards:
# only those can be taken away again (GH_FIXED_LABEL in vendor.sh), which is how
# the places service takes a runner out of its queue.
#
# No lock is needed between this and the service, only an order. This registers,
# reads the door again, gives the labels, and then writes <n>.labels. The service
# writes that the door is closed, and then takes the labels away wherever it
# finds that file, now or at a later look. So it never comes before the labels.
# ===========================================================================

# rest <n> - ends this start without a registration
rest() {
  mark_resting "$1"
  rm -f "$(run_dir)/${1}.jit"
  echo "${0##*/}: place $(place_of "$1") is not free - runner ${1} rests until it is free"
  exit 0
}

# The most a start waits for the service to see that this runner's own last job
# is over. The service asks systemd each second, and a unit in this step is past
# that job, so more than this means that systemd does not answer it.
OWN_LIMIT=60

# await_turn <n> -> 0 when runner n may register, 1 when it must rest: its
# place is taken, or still its own last job's after OWN_LIMIT. Resting is safe
# there: it registers nowhere, and gha-run-ephemeral ends it within seconds,
# which is one more end of a cycle for the service to see.
# Waits for as long as the service has yet to see that n's own last job is
# over, a second or two, and then for the turn: the runner that has just worked
# lets the others of its place register first, or it would be back in its queue
# at nearly the same moment and one of the two jobs would sit in the hook.
await_turn() {
  local n="$1" p waited=0
  places_on || return 0
  p=$(place_of "$n")
  while places_alive; do
    read_place "$p"
    if [[ "$PL_DOOR" == "closed" ]]; then
      [[ "$PL_HOLDER" == "$n" ]] && (( waited < OWN_LIMIT )) || return 1
      waited=$(( waited + 1 ))
    elif [[ "$PL_LAST" != "$n" ]] || (( UPTIME >= PL_UNTIL )); then
      return 0
    fi
    sleep 1
  done
  return 0
}

# labels_back <n> - nobody answers for the places, and runner n's own job is over:
# gives the others of its place the labels back that the service took away and
# cannot give back now. One that this misses, verify and the janitor see.
labels_back() {
  local n="$1" m id labels reg dir
  dir="$(run_dir)"
  for (( m = $(place_of "$n"); m <= RUNNER_COUNT; m += RUNNER_PLACES )); do
    (( m != n )) && [[ -e "${dir}/${m}.off" ]] || continue
    id=""; labels=""; reg=""
    { read -r id labels < "${dir}/${m}.labels"; read -r reg < "${dir}/${m}.reg"; } 2>/dev/null || true
    [[ "$id" =~ ^[0-9]+$ && -n "$labels" ]] || continue
    if ! gh_load "$reg" || [[ -z "$GHA_PAT" ]]; then continue; fi
    # shellcheck disable=SC2034  # gh_api's, in vendor.sh
    GH_TIMEOUT=20
    gh_labels "$id" "$labels"
    echo "${0##*/}: runner ${m}: labels given back, GitHub's answer: $(gh_answer)"
    if [[ "$GH_CODE" == 200 ]]; then rm -f "${dir}/${m}.off"; fi
  done
}

# unique_epoch <n> -> EPOCH, the seconds since 1970 this registration's name
# ends in, never the one of the runner's last: GitHub refuses a name that
# exists, and a place can close and open within a second. Still an epoch, so
# everything that reads the age of a registration from its name still can. A
# last one that is minutes ahead only says that the clock was set back.
unique_epoch() {
  local f last=0
  f="$(run_dir)/${1}.minted"
  EPOCH=$(date +%s)
  if [[ -s "$f" ]]; then last="$(< "$f")"; fi
  if [[ "$last" =~ ^[0-9]{9,}$ ]] && (( last >= EPOCH && last < EPOCH + 60 )); then EPOCH=$(( last + 1 )); fi
  (umask 077; printf '%s\n' "$EPOCH" > "$f")
}

# load_registration <n> -> REG, the further registration runner n is given to
# ("" for the main one), and that registration's GHA_* answers and PAT
load_registration() {
  local n="$1"
  REG=$(gh_registration_of "$n") \
    || die "runner ${n} is given to no registration: neither $(gh_registrations_dir)/main nor any .env there names it. Converge this host"
  if [[ -n "$REG" ]]; then
    gh_load "$REG" || die "runner ${n} is given to the registration ${REG}, which has no complete configuration at $(gh_registrations_dir)/${REG}.env"
    # Never the main PAT instead: it is another organisation's.
    [[ -n "$GHA_PAT" ]] || die "no admin PAT for the registration ${GHA_WHERE} (runner ${n}): ${GHA_PAT_FILE} is missing or empty"
  else
    gh_load || die "cannot read ${RUNNER_CONFIG_DIR}/env"
    [[ -n "$GHA_PAT" ]] || die "no admin PAT at ${GHA_PAT_FILE}"
  fi
}

# run_reset <n> - empties runner n for the registration it is given to, which
# gha-reset looks up for itself: an argument would show it to every job on the
# host (gh_address in vendor.sh). Its output is the unit's journal.
# In the host's mounts, not in the unit's: a "+" in front of a command takes the
# sandbox away, but not ReadWritePaths= and BindReadOnlyPaths=, so here the home,
# the tool cache and the tree are mounts of their own, which nothing can rename.
run_reset() { nsenter --target 1 --mount -- /usr/local/sbin/gha-reset "$1"; }

main() {
  local n="${1:-}" u labels fixed body resp jit f key place id
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || die "usage: ${0##*/} <runner-number>"
  load_host_env || die "cannot read ${RUNNER_HOST_ENV:-/etc/runner-hardening/host.env}"
  load_vendor
  has_hook gh_load || die "no GitHub hooks beside lib.sh (vendor.sh)"

  ensure_run_dir
  # Asked before the backoff: a runner that rests has nothing to wait for. And
  # one whose disk guard already found the place taken rests whatever the place
  # is by now, because the guard did nothing for this start.
  if runner_rests "$n" || place_taken "$n"; then rest "$n"; fi

  # Wait before minting only if the last cycles ran no job; see RESTART BACKOFF
  # in lib.sh. Waiting here, before any registration exists, also means a
  # `systemctl stop` cuts the wait short instead of sitting it out.
  wait_out_backoff "$(run_dir)/${n}.fails"

  # Looked up only now: the wait can last minutes, and a converge or a rotation
  # meanwhile may have moved this runner or replaced its PAT. Again after a
  # reset and a turn, which take their time too.
  while :; do
    load_registration "$n"
    # Whatever the last registration's jobs left on this runner - package
    # caches, images, a credential in a home - must not reach another one's.
    # Without a record nobody knows whose it is, so that empties it as well.
    key=$(gh_registration_key)
    if [[ "$(gh_worked_for "$n")" != "$key" ]]; then
      echo "${0##*/}: runner ${n} last worked for another registration - emptying it before it registers at ${GHA_WHERE}"
      run_reset "$n" \
        || die "runner ${n} could not be emptied, so it does not register. Whatever is missing for it, a converge puts back"
      continue
    fi
    await_turn "$n" || rest "$n"
    if places_on && ! places_alive; then labels_back "$n"; fi
    load_registration "$n"
    if [[ "$(gh_registration_key)" == "$key" ]]; then break; fi
  done

  u=$(runner_user "$n")

  # A PAT passed as `-H "Authorization: ..."` is readable by every local user
  # through /proc/<pid>/cmdline, and this runs on every runner start, with the
  # unprivileged runner users already on the box. `-H @file` reads it from a
  # file mktemp creates 0600; see gh_api in vendor.sh for why not `-K -`.
  # The address and the body, which name the organisation or may, stay off the
  # command line too: see gh_address.
  # Globals, not locals: the EXIT trap fires after main has returned.
  AUTH=$(mktemp); ADDRESS=$(mktemp)
  trap 'rm -f "$AUTH" "$ADDRESS"' EXIT
  printf 'Authorization: Bearer %s\n' "$GHA_PAT" > "$AUTH"
  gh_address "$ADDRESS" "$(gh_runners_path)/generate-jitconfig" \
    || die "no address to register runner ${n} at: check the scope, organisation and repository in ${RUNNER_CONFIG_DIR}"

  # An env file written before heavy runners existed has no GHA_HEAVY_RUNNERS;
  # the installer's default for it is 1, so that is what an absent value means.
  # With places it counts places, so that no two heavy jobs share the host,
  # whichever organisations sent them.
  place="$n"
  if places_on; then place=$(place_of "$n"); fi
  labels=$(runner_labels "$place" "$GHA_LABELS" "${GHA_HEAVY_RUNNERS:-1}")
  fixed="$labels"
  if places_on; then fixed="$GH_FIXED_LABEL"; fi

  unique_epoch "$n"
  body=$(jq -Rc \
    --arg n "${RUNNER_NAME_PREFIX}-${n}-${EPOCH}" \
    --argjson g "$GHA_GROUP_ID" \
    '{name:$n, runner_group_id:$g, labels:split(","), work_folder:"_work"}' <<<"$fixed")

  resp=$(curl --config "$ADDRESS" -fsS --max-time 60 -X POST \
    -H @"$AUTH" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -d @- <<<"$body") || { echo "${0##*/}: API request failed" >&2; exit 1; }

  jit=$(jq -er '.encoded_jit_config' <<<"$resp") || {
    echo "${0##*/}: $(jq -r '.message // "no jit config returned"' <<<"$resp")" >&2; exit 1; }

  f="$(run_dir)/${n}.jit"
  (umask 077; printf '%s' "$jit" > "$f")
  chown "root:${u}" "$f"
  chmod 0040 "$f"   # group-read only: this runner's user, and no other

  # Record the registration id so ExecStopPost can delete it. Without this, a
  # runner that never comes online leaves an offline registration behind on
  # every single start attempt. And where it was minted: by the time the unit
  # stops, a converge may have given this runner to another registration, and
  # the id means nothing, or another runner, there. The place goes first, and
  # without it no id is kept, so an id never stands beside the wrong place.
  rm -f "$(run_dir)/${n}.id"
  if (umask 077; printf '%s\n' "$REG" > "$(run_dir)/${n}.reg") 2>/dev/null; then
    jq -er '.runner.id' <<<"$resp" > "$(run_dir)/${n}.id" 2>/dev/null || true
    chmod 0600 "$(run_dir)/${n}.id" 2>/dev/null || true
  fi

  places_on || return 0
  # shellcheck disable=SC2034  # gh_api's, in vendor.sh
  GH_TIMEOUT=20
  id="$(cat "$(run_dir)/${n}.id" 2>/dev/null || true)"
  [[ "$id" =~ ^[0-9]+$ ]] || die "the id of runner ${n}'s registration could not be kept, so it gets no labels"
  # Somebody else of this place may have been given a job while GitHub answered.
  # No listener will ever use this registration, and GitHub never gave it a job:
  # it has no label yet that one asks for. If it cannot be deleted here,
  # gha-jitreap does it when this unit stops.
  if place_taken "$n"; then
    gh_api DELETE "$(gh_runners_path)/${id}"
    echo "${0##*/}: runner ${n}: registration deleted before it had labels, GitHub's answer: $(gh_answer)"
    if [[ "$GH_CODE" == 204 ]]; then rm -f "$(run_dir)/${n}.id"; fi
    rest "$n"
  fi
  gh_labels "$id" "$labels"
  echo "${0##*/}: runner ${n}: labels given, GitHub's answer: $(gh_answer)"
  [[ "$GH_CODE" == 200 ]] || die "runner ${n} got no labels, so it would get no job"
  # Whole or not at all: the service reads it at any moment.
  (umask 077; printf '%s %s\n' "$id" "$labels" > "$(run_dir)/${n}.labels.new")
  mv -f "$(run_dir)/${n}.labels.new" "$(run_dir)/${n}.labels"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
