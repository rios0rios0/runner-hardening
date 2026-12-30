#!/usr/bin/env bash
#
# gha-jitreap <n> - runs as root via ExecStopPost=+. Deletes the registration
# this unit minted. If the runner finished a job normally GitHub already
# retired it and this 404s harmlessly; if it crashed on start, this is what
# stops the leak. Installed 0700 root by the runner_github role from
# roles/runner_github/files/gha-jitreap.sh.
#
# gha-jitreap labels <n> - with runner_places, as root via ExecStop=-+, which
# systemd runs before it tells the listener to stop: only takes the labels of an
# idle runner away. ExecStop runs after a job too, and there this ends at once.
# The word comes first, so that an older gha-jitreap, in the middle of a converge,
# takes it for no runner and does nothing.
#
# Never fails: an ExecStopPost that fails marks the unit's result failed, and a
# runner that just finished a job cleanly would then read as a broken one.
set -uo pipefail

# shellcheck source=../../runner_host/files/lib.sh
. "${RUNNER_LIB_DIR:-/usr/local/lib/runner-hardening}/lib.sh" || exit 0

# drop_leftover_containers <n> - the wrapper removes a job's containers, but it
# runs as the job's own user, so a job can kill it first, and containers live
# under the user manager, outside this unit. The place goes to somebody else as
# soon as this unit's cycle is over, so they must be gone before that. As the
# runner's user, and bounded: its Docker daemon must not hold the place.
drop_leftover_containers() {
  local uid
  uid=$(runner_uid "$1") || return 0
  [[ -S "${RUNNER_RUN_ROOT}/user/${uid}/docker.sock" ]] || return 0
  as_runner "$1" timeout 60 sh -c 'docker ps -aq | xargs -r docker rm -f' >/dev/null 2>&1 || true
}

# load_minted <n> -> RID, the id of the registration that runner n's unit
# minted, and that registration's PAT and address; 1 without them. As
# gha-jitconfig recorded it, not the one the runner is given now: a converge may
# have moved it since. An id with no record was minted before further
# registrations existed, so at the main one. A registration since removed has no
# PAT left to delete with, and the main PAT is never tried in its place.
load_minted() {
  local reg="" dir; dir="$(run_dir)"
  if [[ -s "${dir}/${1}.reg" ]]; then reg="$(< "${dir}/${1}.reg")"; fi
  [[ -s "${dir}/${1}.id" ]] && gh_load "$reg" && [[ -n "$GHA_PAT" ]] || return 1
  RID="$(< "${dir}/${1}.id")"
}

# labels_away <n> - GitHub goes on giving jobs to a deleted runner for about a
# minute, unless its labels went first. After a job there is nobody left to give
# one to, and a runner that rests has no labels. Once they are gone <n>.labels
# goes too: then nobody asks a second time, and gha-places cannot give them back
# to a listener that stops.
labels_away() {
  local n="$1" file; file="$(run_dir)/${1}.labels"
  [[ "$RID" =~ ^[0-9]+$ && -e "$file" ]] || return 0
  if cycle_ran_a_job "$(runner_dir "$n")" "$(run_dir)/${n}.jit"; then return 0; fi
  # shellcheck disable=SC2034  # gh_api's, in vendor.sh
  GH_TIMEOUT=10
  gh_labels "$RID" ""
  echo "${0##*/}: runner ${n}: labels taken away, GitHub's answer: $(gh_answer)"
  case "$GH_CODE" in 200|404) rm -f "$file" ;; esac
}

main() {
  local mode="stopped" n code
  if [[ "${1:-}" == "labels" ]]; then mode="labels"; shift; fi
  n="${1:-}"
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || exit 0
  load_host_env || exit 0
  load_vendor || exit 0
  has_hook gh_load || exit 0

  if [[ "$mode" == "labels" ]]; then
    if places_on && load_minted "$n"; then labels_away "$n"; fi
    exit 0
  fi

  # Count the cycles in a row that ran no job, for gha-jitconfig's backoff
  # (record_cycle in lib.sh). The .jit file was written when this cycle's
  # registration was minted, which makes it the cycle's marker; it is removed
  # below, so this has to come first.
  # A cycle that only rested says nothing about the runner: it neither adds to a
  # backoff nor clears one that was earned.
  ensure_run_dir
  if ! runner_rests "$n"; then
    record_cycle "$(unit_of "$n")" "$(runner_dir "$n")" "$(run_dir)/${n}.jit" "$(run_dir)/${n}.fails"
    if places_on; then drop_leftover_containers "$n"; fi
  fi

  if load_minted "$n"; then
    # Asks only when ExecStop could not, or did not run: no answer from GitHub, or
    # a listener that ended by itself.
    if places_on; then labels_away "$n"; fi
    # Keeps the PAT and the organisation out of argv; see gh_api and gh_address
    # in vendor.sh. Globals, because the EXIT trap fires after main has returned.
    AUTH=$(mktemp); ADDRESS=$(mktemp)
    trap 'rm -f "$AUTH" "$ADDRESS"' EXIT
    printf 'Authorization: Bearer %s\n' "$GHA_PAT" > "$AUTH"
    if [[ "$RID" =~ ^[0-9]+$ ]] && gh_address "$ADDRESS" "$(gh_runners_path)/${RID}"; then
      code=$(curl --config "$ADDRESS" -fsS --max-time 20 -o /dev/null -w '%{http_code}' -X DELETE \
        -H @"$AUTH" \
        -H "Accept: application/vnd.github+json" 2>/dev/null) || true
      # 404 after a job: GitHub had retired it already.
      if places_on; then
        [[ "$code" == [1-9]* ]] || code="none"
        echo "${0##*/}: runner ${n}: registration deleted, GitHub's answer: ${code}"
      fi
    else
      echo "${0##*/}: no address to delete the registration of runner ${n} at - the janitor removes it" >&2
    fi
  fi
  # <n>.gone is a note that an older places service wrote.
  rm -f "$(run_dir)/${n}.jit" "$(run_dir)/${n}.id" "$(run_dir)/${n}.reg" "$(run_dir)/${n}.labels" "$(run_dir)/${n}.off" "$(run_dir)/${n}.gone" "$(run_dir)/${n}.rest"
  exit 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
