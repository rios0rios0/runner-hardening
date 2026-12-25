#!/usr/bin/env bash
#
# gha-run-ephemeral <n> - the unit's ExecStart, as runner <n>'s user. One job
# per registration: systemd restarts us, and ExecStartPre mints a new JIT
# config each time, so no credential and no workspace ever survives a job.
#
# Installed 0755 root by the runner_github role at
# /usr/local/libexec/runner-hardening/gha-run-ephemeral, from
# roles/runner_github/files/gha-run-ephemeral.sh: outside every tree a job can
# write, so a job can no longer edit the wrapper the next job runs in.
#
# The unit's drop-in sets everything a job sees (DOCKER_HOST, XDG_RUNTIME_DIR,
# CODEQL_RAM, and AGENT_TOOLSDIRECTORY when trust=internal); this sets nothing.
set -euo pipefail

# shellcheck source=../../runner_host/files/lib.sh
. "${RUNNER_LIB_DIR:-/usr/local/lib/runner-hardening}/lib.sh"

# What every job leaves behind goes, whatever the trust level: its containers
# and its volumes. trust=internal keeps the layer cache warm and only drops
# dangling images; anything else wipes Docker state whole. The disk guard's
# reset before the next job is what an untrusted runner really relies on: this
# runs as the job's own user, and a job can kill it before it fires.
cleanup() {
  # The registration is spent: nothing after the job needs it in its environment.
  unset ACTIONS_RUNNER_INPUT_JITCONFIG
  # Bounded: a Docker daemon that hangs would otherwise keep this unit, and on
  # a host with places everybody else of its place, waiting for ever.
  timeout 120 docker ps -aq       2>/dev/null | timeout 120 xargs -r docker rm -f          >/dev/null 2>&1 || true
  timeout 120 docker volume ls -q 2>/dev/null | timeout 120 xargs -r docker volume rm -f   >/dev/null 2>&1 || true
  if runner_trusted; then
    timeout 120 docker image prune -f                                          >/dev/null 2>&1 || true
  else
    timeout 600 docker system prune -af --volumes                              >/dev/null 2>&1 || true
  fi
  rm -rf "${RUNNER_DIR}/_work"
}

# sit_out <n> - this start registered nowhere because the runner's place is
# taken (PLACES in lib.sh). The unit stays up, so a runner that is stopped is
# one that a person stopped, and nothing has to remember to start this one
# again. The places service restarts it the moment the place opens; ending here
# is for when that service is down, or missed it.
sit_out() {
  while :; do
    sleep 5
    places_alive || return 0
    read_own_place "$1"
    [[ "$OWN_PLACE" == "taken" ]] || return 0
  done
}

main() {
  local n="${1:-}" jit rc=0
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || die "usage: ${0##*/} <runner-number>"
  load_host_env || die "cannot read ${RUNNER_HOST_ENV:-/etc/runner-hardening/host.env}"
  # A global: cleanup runs from the EXIT trap, after main has returned.
  if runner_rests "$n"; then sit_out "$n"; exit 0; fi
  RUNNER_DIR=$(runner_dir "$n")
  cd "$RUNNER_DIR"
  jit="$(< "$(run_dir)/${n}.jit")"

  rm -rf ./_work
  install -d -m 0700 ./_work

  trap cleanup EXIT

  # The registration is a credential, and an argument is not private: every
  # process on the box can read /proc/<pid>/cmdline, and ProtectProc=invisible
  # hides it only inside the runner units, not from another runner's user
  # services. A process's environment is its owner's alone. Runner.Listener
  # takes any ACTIONS_RUNNER_INPUT_<name> as the argument --<name>, masks it in
  # its logs when it is a secret, and removes it from its own environment before
  # the worker and the job start (actions/runner, CommandSettings.cs).
  export ACTIONS_RUNNER_INPUT_JITCONFIG="$jit"

  # Deliberately NOT exec: exec replaces this shell, which discards the EXIT
  # trap and silently skips every post-job cleanup above. Run it as a child,
  # forward SIGTERM so the runner drains its job, then let the trap fire.
  ./run.sh &
  RUNNER_PID=$!
  trap 'kill -TERM "$RUNNER_PID" 2>/dev/null || true' TERM INT
  wait "$RUNNER_PID" || rc=$?
  # A trapped signal ends that wait at once, with the runner still winding its
  # job down; wait for it, so the cleanup runs after it and the status is its own.
  while kill -0 "$RUNNER_PID" 2>/dev/null; do
    rc=0
    wait "$RUNNER_PID" || rc=$?
  done
  exit "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
