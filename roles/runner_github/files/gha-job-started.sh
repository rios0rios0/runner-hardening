#!/usr/bin/env bash
#
# gha-job-started.sh - the runner's ACTIONS_RUNNER_HOOK_JOB_STARTED, on a host
# with runner_places: a job that was handed over while its runner's place was
# taken waits here, before its first step. Runs as the runner's user, inside
# the job, so everything it prints is in the log of the job.
#
# Installed 0755 root at /usr/local/libexec/runner-hardening/gha-job-started.sh
# from roles/runner_github/files/gha-job-started.sh. It keeps its .sh, unlike
# the other scripts: the runner picks the interpreter by the suffix. The runner
# sets no time limit for it, and any other status than 0 fails the job, so
# every way out of here is 0.
#
# It never says whose job is in the way, not even which runner's: whoever reads
# this log may belong to another organisation.
set -uo pipefail

# shellcheck source=../../runner_host/files/lib.sh
. "${RUNNER_LIB_DIR:-/usr/local/lib/runner-hardening}/lib.sh" 2>/dev/null || exit 0

# The service sees a new worker within a second or two. When it answers but
# has not seen this one after this many looks, it never will, and a job must
# not wait for it.
UNSEEN_LIMIT=30

main() {
  local n told=0 unseen=0
  load_host_env || exit 0
  places_on || exit 0
  n=$(id -un)
  n="${n#"$RUNNER_USER_PREFIX"}"
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || exit 0

  while :; do
    if ! places_alive; then
      echo "What shares this host between jobs does not answer. This job starts without waiting."
      exit 0
    fi
    read_own_place "$n"
    case "$OWN_PLACE" in
      mine)
        # Not what is left from this runner's last job: the service writes the
        # unit's invocation beside it, which systemd gives to this one as well.
        if [[ -z "${INVOCATION_ID:-}" || "$OWN_INVOCATION" == "-" || "$OWN_INVOCATION" == "$INVOCATION_ID" ]]; then
          (( told == 0 )) || echo "The host is free. This job starts now."
          exit 0
        fi
        unseen=$(( unseen + 1 )) ;;
      taken)
        unseen=0
        if (( told == 0 )); then
          echo "This host is finishing another job. This one starts right after it."
          told=1
        fi ;;
      *) unseen=$(( unseen + 1 )) ;;
    esac
    if (( unseen >= UNSEEN_LIMIT )); then
      echo "What shares this host between jobs did not see this one. This job starts without waiting."
      exit 0
    fi
    sleep 1
  done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
