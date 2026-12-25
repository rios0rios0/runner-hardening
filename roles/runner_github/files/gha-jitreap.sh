#!/usr/bin/env bash
#
# gha-jitreap <n> - runs as root via ExecStopPost=+. Deletes the registration
# this unit minted. If the runner finished a job normally GitHub already
# retired it and this 404s harmlessly; if it crashed on start, this is what
# stops the leak. Installed 0700 root by the runner_github role from
# roles/runner_github/files/gha-jitreap.sh.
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

main() {
  local n="${1:-}" rid idf regf reg="" gone="" step=""
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || exit 0
  load_host_env || exit 0
  load_vendor || exit 0
  has_hook gh_load || exit 0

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

  idf="$(run_dir)/${n}.id"
  regf="$(run_dir)/${n}.reg"
  # The registration the id was minted at, as gha-jitconfig recorded it, not
  # the one the runner is given now: a converge may have moved it since. An id
  # with no record was minted before further registrations existed, so at the
  # main one. A registration since removed has no PAT left to delete with, and
  # the main PAT is never tried in its place.
  if [[ -s "$regf" ]]; then reg="$(< "$regf")"; fi
  # The places service may have deleted it already, when it closed the door. One
  # that it was only about to delete ("asked") may still be there.
  { read -r gone _ step < "$(run_dir)/${n}.gone"; } 2>/dev/null || true
  if [[ "$step" == "asked" ]]; then gone=""; fi
  if [[ -s "$idf" && "$(< "$idf")" != "$gone" ]] && gh_load "$reg" && [[ -n "$GHA_PAT" ]]; then
    rid="$(< "$idf")"
    # Keeps the PAT and the organisation out of argv; see gh_api and gh_address
    # in vendor.sh. Globals, because the EXIT trap fires after main has returned.
    AUTH=$(mktemp); ADDRESS=$(mktemp)
    trap 'rm -f "$AUTH" "$ADDRESS"' EXIT
    printf 'Authorization: Bearer %s\n' "$GHA_PAT" > "$AUTH"
    if [[ "$rid" =~ ^[0-9]+$ ]] && gh_address "$ADDRESS" "$(gh_runners_path)/${rid}"; then
      curl --config "$ADDRESS" -fsS --max-time 20 -X DELETE \
        -H @"$AUTH" \
        -H "Accept: application/vnd.github+json" >/dev/null 2>&1 || true
    else
      echo "${0##*/}: no address to delete the registration of runner ${n} at - the janitor removes it" >&2
    fi
  fi
  rm -f "$(run_dir)/${n}.jit" "$idf" "$regf" "$(run_dir)/${n}.gone" "$(run_dir)/${n}.rest"
  exit 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
