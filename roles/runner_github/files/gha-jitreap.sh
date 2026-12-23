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

main() {
  local n="${1:-}" rid rpath idf regf reg=""
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || exit 0
  load_host_env || exit 0
  load_vendor || exit 0
  has_hook gh_load || exit 0

  # Count the cycles in a row that ran no job, for gha-jitconfig's backoff
  # (record_cycle in lib.sh). The .jit file was written when this cycle's
  # registration was minted, which makes it the cycle's marker; it is removed
  # below, so this has to come first.
  ensure_run_dir
  record_cycle "$(unit_of "$n")" "$(runner_dir "$n")" "$(run_dir)/${n}.jit" "$(run_dir)/${n}.fails"

  idf="$(run_dir)/${n}.id"
  regf="$(run_dir)/${n}.reg"
  # The registration the id was minted at, as gha-jitconfig recorded it, not
  # the one the runner is given now: a converge may have moved it since. An id
  # with no record was minted before further registrations existed, so at the
  # main one. A registration since removed has no PAT left to delete with, and
  # the main PAT is never tried in its place.
  if [[ -s "$regf" ]]; then reg="$(< "$regf")"; fi
  if [[ -s "$idf" ]] && gh_load "$reg" && [[ -n "$GHA_PAT" ]]; then
    rid="$(< "$idf")"
    # Keeps the PAT out of argv; see gh_api in vendor.sh. A global, because the
    # EXIT trap fires after main has returned.
    AUTH=$(mktemp)
    trap 'rm -f "$AUTH"' EXIT
    printf 'Authorization: Bearer %s\n' "$GHA_PAT" > "$AUTH"
    if [[ "$GHA_SCOPE" == "org" ]]; then
      rpath="/orgs/${GHA_ORG}/actions/runners"
    else
      rpath="/repos/${GHA_ORG}/${GHA_REPO}/actions/runners"
    fi
    [[ "$rid" =~ ^[0-9]+$ ]] && curl -fsS -X DELETE \
      -H @"$AUTH" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com${rpath}/${rid}" >/dev/null 2>&1 || true
  fi
  rm -f "$(run_dir)/${n}.jit" "$idf" "$regf"
  exit 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
