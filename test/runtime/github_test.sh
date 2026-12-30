#!/usr/bin/env bash
#
# github_test.sh - the GitHub flavour's runtime: gha-jitconfig, gha-jitreap,
# the one-job wrapper and vendor.sh, each driven as shipped against a scratch
# box (see harness.sh for what may be substituted, and why).
#
# Run from anywhere:  bash test/runtime/github_test.sh   (or: make test)

# shellcheck source=harness.sh
. "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/harness.sh"

TOKEN="fixture-token-placeholder"

# The box's /etc/github-runner, in the installer's exact format. Its
# RUNNER_BASE is a real box's, not this box's: host.env is where the helpers
# must take their paths from, and a helper that took this one instead would
# look for its runner's tree in the wrong place.
github_config() {
  cat > "$BOX/etc/github-runner/env" <<'EOF'
GHA_SCOPE="org"
GHA_ORG="your-org"
GHA_REPO=""
GHA_GROUP_ID="1"
GHA_LABELS="self-hosted,linux,x64,internal"
GHA_COUNT="3"
GHA_TRUST="internal"
GHA_OLD_USER="none"
GHA_HEAVY_RUNNERS="1"
GHA_CODEQL_RAM="auto"
GHA_SLICE_CEILING="none"
WIPE_DOCKER_AFTER_JOB="false"
SHARE_TOOLCACHE="true"
RUNNER_NAME_PREFIX="build-01"
USER_PREFIX="gha"
RUNNER_BASE="/opt/actions-runner"
EOF
  printf '%s' "$TOKEN" > "$BOX/etc/github-runner/pat"
  chmod 0600 "$BOX/etc/github-runner/env" "$BOX/etc/github-runner/pat"
}

new_box

echo "JIT helpers"

it_ships_helpers_that_parse() {
  # given the JIT helpers, the wrapper and the hooks exactly as the role installs them
  # when each is parsed
  local f bad=""
  for f in gha-jitconfig.sh gha-jitreap.sh gha-run-ephemeral.sh vendor.sh \
           gha-reset.sh gha-places.sh gha-job-started.sh; do
    bash -n "${GITHUB_FILES}/${f}" 2>/dev/null || bad+="${f} "
  done

  # then every one is a valid script - the unit would otherwise fail its first start
  assert_eq "should ship JIT helpers, wrapper and hooks that parse" "" "$bad"
}
it_ships_helpers_that_parse

it_carries_the_tested_backoff_from_lib_rather_than_a_copy() {
  # given gha-jitconfig and gha-jitreap as the role installs them
  # when each is loaded the way it loads on a box, sourcing lib.sh
  local wait jc_def lib_def jr_has copies
  wait=$( ( . "${GITHUB_FILES}/gha-jitconfig.sh"; restart_backoff_delay 3 ) 2>&1 )
  jc_def=$( ( . "${GITHUB_FILES}/gha-jitconfig.sh"; declare -f restart_backoff_delay ) 2>&1 )
  lib_def=$( ( . "${HOST_FILES}/lib.sh"; declare -f restart_backoff_delay ) 2>&1 )
  jr_has=$( ( . "${GITHUB_FILES}/gha-jitreap.sh"; declare -F cycle_ran_a_job record_cycle | tr '\n' ' ' ) 2>&1 )
  copies=$(cat "${GITHUB_FILES}"/gha-jit*.sh | grep -cE '^(restart_backoff_delay|cycle_ran_a_job|record_cycle|wait_out_backoff)\(\)')

  # then each carries the one definition the host suite tests, rather than a
  # copy that could drift from it
  assert_eq "should carry the tested backoff into gha-jitconfig" "40" "$wait"
  assert_eq "should take the backoff from lib.sh, not a definition of its own" "$lib_def" "$jc_def"
  assert_eq "should carry the tested job check into gha-jitreap" "cycle_ran_a_job record_cycle " "$jr_has"
  assert_eq "should define no copy of a lib.sh function in either helper" "0" "$copies"
}
it_carries_the_tested_backoff_from_lib_rather_than_a_copy

it_labels_only_the_first_heavy_runners_as_heavy() {
  # given a box whose first runner is set aside for heavy jobs
  # when each runner's labels are worked out
  local got
  got=$( ( . "${GITHUB_FILES}/gha-jitconfig.sh"
           printf "%s|" "$(runner_labels 1 self-hosted,x64 1)" "$(runner_labels 2 self-hosted,x64 1)" \
                        "$(runner_labels 1 self-hosted,x64 0)" "$(runner_labels 1 self-hosted,heavy 1)" \
                        "$(runner_labels 1 self-hosted,x64 junk)" ) 2>&1 )

  # then only runner 1 carries `heavy`, a count of 0 labels nobody, a label set
  # that already has it is not given a second, and a count that is not a
  # number is taken as none rather than as all
  assert_eq "should label runner 1 heavy when one runner is set aside" \
    "self-hosted,x64,heavy" "$(cut -d'|' -f1 <<<"$got")"
  assert_eq "should leave runner 2 as it is when only one runner is set aside" \
    "self-hosted,x64" "$(cut -d'|' -f2 <<<"$got")"
  assert_eq "should label nobody heavy when no runner is set aside" \
    "self-hosted,x64" "$(cut -d'|' -f3 <<<"$got")"
  assert_eq "should not add heavy twice" \
    "self-hosted,heavy" "$(cut -d'|' -f4 <<<"$got")"
  assert_eq "should treat a count that is not a number as none" \
    "self-hosted,x64" "$(cut -d'|' -f5 <<<"$got")"
}
it_labels_only_the_first_heavy_runners_as_heavy

it_ships_a_jit_helper_that_registers_with_the_tested_labels() {
  # given gha-jitconfig exactly as the role installs it
  local jc labels
  jc=$(cat "${GITHUB_FILES}/gha-jitconfig.sh")

  # when the label function it defines is run
  labels=$( ( . "${GITHUB_FILES}/gha-jitconfig.sh"; runner_labels 1 self-hosted 1 ) 2>&1 )

  # then it is the one this suite tests, and what it works out - not the
  # host-wide GHA_LABELS - is what the registration is sent with
  assert_eq "should define the tested label function in gha-jitconfig" "self-hosted,heavy" "$labels"
  assert_contains "should work out this runner's labels with runner_labels" \
    "$jc" 'labels=$(runner_labels "$place" "$GHA_LABELS"'
  assert_contains "should register with the labels it worked out, on a host without places" \
    "$jc" $'fixed="$labels"\n  if places_on; then fixed="$GH_FIXED_LABEL"; fi'
  assert_contains "should send them with the registration" \
    "$jc" "labels:split(\",\"), work_folder:\"_work\"}' <<<\"\$fixed\")"
}
it_ships_a_jit_helper_that_registers_with_the_tested_labels

# reset_double <n> - stands for gha-reset in a mint, beside gha-jitconfig's own
# functions: records the registration, as a reset that went well does
reset_double() {
  mkdir -p "$BOX/var/lib/runner-hardening/registered"
  gh_registration_key > "$BOX/var/lib/runner-hardening/registered/gha$1"
}

# mint_probe <n> -> gha-jitconfig's own main for runner <n>, against the box.
# It reaches the network only through the stand-in curl, which fails, so it
# stops before anything root-only (the chown of the registration) is reached.
mint_probe() {
  (
    . "${GITHUB_FILES}/gha-jitconfig.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    run_reset() { reset_double "$@"; }
    main "$1"
  )
}

it_mints_with_the_token_in_a_file_and_the_runners_own_labels() {
  # given a box whose answers and admin token are stored
  if ! command -v jq >/dev/null; then
    printf 'skip  minting through the real helper: jq is not installed\n'; return
  fi
  new_box; github_config

  # when runners 1 and 2 ask to register, and the API cannot be reached
  local out1 rc1 out2 calls
  out1=$(mint_probe 1 2>&1); rc1=$?
  out2=$(mint_probe 2 2>&1)
  calls=$(cat "$BOX/state/curl.log" 2>/dev/null)

  # then the request names the token only as a file, each runner asks for its
  # own labels, and a failed request fails the start loudly
  assert_contains "should pass the token to curl as a header file" "$calls" "-H @"
  assert_not_contains "should never put the token on curl's command line" "$calls" "$TOKEN"
  assert_contains "should ask GitHub for an org-scoped JIT config" "$calls" "/orgs/your-org/actions/runners/generate-jitconfig"
  assert_contains "should register runner 1 with the heavy label" "$(head -1 <<<"$calls")" '"internal","heavy"]'
  assert_not_contains "should register runner 2 without it" "$(sed -n 2p <<<"$calls")" '"heavy"'
  assert_contains "should name the runner after the box, its number and the time" "$calls" '"name":"build-01-1-'
  assert_eq "should fail the start when the API cannot be reached" "1" "$rc1"
  assert_contains "should say why the start failed" "$out1" "API request failed"
  assert_eq "should leave no registration behind for a failed start" "no" "$(exists "$BOX/run/gha-runner/1.jit")"
  assert_not_contains "should not wait out a backoff with no job-less cycle counted" "$out2" "waiting"
}
it_mints_with_the_token_in_a_file_and_the_runners_own_labels

# reap_probe -> gha-jitreap's own main for runner 1, as root would run it; the
# run directory is not chowned to root, the one root-only step
reap_probe() {
  (
    # shellcheck source=../../roles/runner_github/files/gha-jitreap.sh
    . "${GITHUB_FILES}/gha-jitreap.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    main 1
  )
}

it_counts_a_cycle_that_ran_no_job_and_cleans_up_its_registration() {
  # given runner 1 at the end of a cycle that ran no job, whose registration
  # id was recorded
  new_box; github_config
  mkdir -p "$BOX/opt/actions-runner/1/_diag"
  touch -d '10 minutes ago' "$BOX/run/gha-runner/1.jit"
  printf '123' > "$BOX/run/gha-runner/1.id"

  # when its ExecStopPost runs
  local rc=0; reap_probe >/dev/null 2>&1 || rc=$?
  local calls; calls=$(cat "$BOX/state/curl.log" 2>/dev/null)

  # then the cycle is counted for the backoff, the registration is deleted with
  # the token in a file, the markers are gone, and the stop never fails
  assert_eq "should count the job-less cycle" "1" "$(cat "$BOX/run/gha-runner/1.fails" 2>/dev/null)"
  assert_contains "should delete the registration it minted" "$calls" "-X DELETE"
  assert_contains "should delete it at the configured scope" "$calls" "/orgs/your-org/actions/runners/123"
  assert_contains "should pass the token as a header file" "$calls" "-H @"
  assert_not_contains "should never put the token on curl's command line" "$calls" "$TOKEN"
  assert_eq "should remove the cycle's markers" "no no" \
    "$(exists "$BOX/run/gha-runner/1.jit") $(exists "$BOX/run/gha-runner/1.id")"
  assert_eq "should exit 0 even when the API cannot be reached" "0" "$rc"
}
it_counts_a_cycle_that_ran_no_job_and_cleans_up_its_registration

it_counts_a_registration_that_was_refused() {
  # given runner 1 whose gha-jitconfig failed: nothing minted, and the unit's
  # own start job still in flight
  new_box; github_config
  mkdir -p "$BOX/opt/actions-runner/1/_diag"
  echo '17 gha-runner@1.service start running' > "$BOX/state/jobs/gha-runner@1.service"

  # when its ExecStopPost runs
  reap_probe >/dev/null 2>&1

  # then the refused start is counted for the backoff
  assert_eq "should count a start GitHub refused" "1" "$(cat "$BOX/run/gha-runner/1.fails" 2>/dev/null)"
}
it_counts_a_registration_that_was_refused

it_clears_the_count_after_a_job_judged_in_host_envs_tree() {
  # given runner 1 backing off, whose latest cycle ran a job in the tree
  # host.env names - not in the RUNNER_BASE the env file still carries
  new_box; github_config
  mkdir -p "$BOX/opt/actions-runner/1/_diag"
  echo 3 > "$BOX/run/gha-runner/1.fails"
  touch -d '10 minutes ago' "$BOX/run/gha-runner/1.jit"
  touch -d '5 minutes ago' "$BOX/opt/actions-runner/1/_diag/Worker_20261112-000000-utc.log"

  # when its ExecStopPost runs
  reap_probe >/dev/null 2>&1

  # then the count is cleared, and with no registration recorded there was
  # nothing to delete
  assert_eq "should clear the count after a cycle that ran a job" "no" "$(exists "$BOX/run/gha-runner/1.fails")"
  assert_eq "should make no API call with no registration recorded" "no" "$(exists "$BOX/state/curl.log")"
}
it_clears_the_count_after_a_job_judged_in_host_envs_tree

it_never_puts_the_token_on_a_command_line() {
  # given every runtime script, comments dropped and continuation lines joined
  # so that one curl call reads as one line
  local f joined line bad="" writes_a_file names_a_token
  writes_a_file=$(cat <<'RE'
^[[:space:]]*printf 'Authorization: Bearer %s\\n' "[^"]+" > "\$[A-Za-z_]+"$
RE
)
  names_a_token='\$\{?(GHA_)?(PAT|pat)([^A-Za-z0-9_]|$)'

  # when every curl call, and every line that spells the header, is read
  for f in "${HOST_FILES}"/*.sh "${GITHUB_FILES}"/*.sh; do
    joined=$(sed -e ':a' -e '/\\$/N' -e 's/\\\n//' -e 'ta' "$f" | grep -v '^[[:space:]]*#')
    while IFS= read -r line; do
      if [[ "$line" == *curl* ]] && [[ "$line" == *Authorization* || "$line" =~ $names_a_token ]]; then
        bad+="${f##*/}: ${line}"$'\n'
      fi
      if [[ "$line" == *Bearer* ]] && ! [[ "$line" =~ $writes_a_file ]]; then
        bad+="${f##*/}: ${line}"$'\n'
      fi
    done <<<"$joined"
  done

  # then the token is only ever written to a file, which curl reads with
  # -H @file: /proc/<pid>/cmdline is readable by every runner user on the box
  assert_eq "should write the token only to a file, never into a curl argument" "" "$bad"
}
it_never_puts_the_token_on_a_command_line

echo
echo "the one-job wrapper"

# A runner tree whose run.sh stands in for the runner's own: it records what it
# was handed and from where, leaves something in _work the way a job does, and
# with RUNSH_SLEEP set waits until it is told to stop. Told to stop, it winds
# its job down for a moment, the way the runner does, notes whether anything
# was cleaned up under it in the meantime, and exits 7.
wrapper_tree() {
  local r="$BOX/opt/actions-runner/1"
  mkdir -p "$r"
  cat > "$r/run.sh" <<'EOF'
#!/usr/bin/env bash
log="${STANDIN_STATE:?}/run.log"
{
  printf 'args=%s\n' "$*"
  printf 'jitenv=%s\n' "${ACTIONS_RUNNER_INPUT_JITCONFIG-unset}"
  printf 'ppid=%s\n' "$PPID"
  printf 'work-entries=%s\n' "$(find _work -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
  printf 'toolsdir=%s\n' "${AGENT_TOOLSDIRECTORY-unset}"
} >> "$log"
mkdir -p _work/left-by-this-job && : > _work/left-by-this-job/out
winddown() {
  echo "got=TERM" >> "$log"
  kill "$sleeper" 2>/dev/null
  sleep 0.3
  printf 'work-at-exit=%s\n' "$( [[ -d _work ]] && echo yes || echo no )" >> "$log"
  printf 'cleaned-before-exit=%s\n' "$( [[ -e "${STANDIN_STATE}/docker.log" ]] && echo yes || echo no )" >> "$log"
  exit 7
}
if [[ -n "${RUNSH_SLEEP:-}" ]]; then
  trap winddown TERM
  sleep "$RUNSH_SLEEP" & sleeper=$!
  echo "ready" >> "$log"
  wait "$sleeper"
fi
exit "${RUNSH_EXIT:-0}"
EOF
  chmod 0755 "$r/run.sh"
  printf 'fixture-jit-placeholder' > "$BOX/run/gha-runner/1.jit"
  put "$r/_work/left-by-the-last-job"
}

# run_wrapper [KEY=VALUE...] -> the real wrapper for runner 1, started in the
# background with those in its environment; WRAPPER_PID is its pid
run_wrapper() {
  env -u AGENT_TOOLSDIRECTORY "$@" bash "${GITHUB_FILES}/gha-run-ephemeral.sh" 1 \
    > "$BOX/state/wrapper.out" 2>&1 &
  WRAPPER_PID=$!
}

it_runs_exactly_one_job_in_a_fresh_workspace_and_cleans_up_after_it() {
  # given runner 1 with a registration minted and the last job's workspace still there
  new_box; wrapper_tree

  # when the wrapper runs a job that ends with status 3
  local rc=0 log docker
  run_wrapper RUNSH_EXIT=3
  wait "$WRAPPER_PID" || rc=$?
  log=$(cat "$BOX/state/run.log" 2>/dev/null); docker=$(cat "$BOX/state/docker.log" 2>/dev/null)

  # then the runner was started once, on that registration, in an empty
  # workspace, as a child rather than exec'd; the job's status is the
  # wrapper's; and after it nothing of the job is left
  assert_eq "should start the runner exactly once" "1" "$(grep -c '^args=' <<<"$log")"
  assert_contains "should hand the runner this cycle's single-use registration in its environment" \
    "$log" "jitenv=fixture-jit-placeholder"
  assert_eq "should never put the registration on the runner's command line" "args=" "$(grep '^args=' <<<"$log")"
  assert_contains "should start the job in an emptied workspace" "$log" "work-entries=0"
  assert_contains "should run the runner as its child, never exec it" "$log" "ppid=${WRAPPER_PID}"
  assert_eq "should exit with the job's own status" "3" "$rc"
  assert_eq "should remove the workspace after the job" "no" "$(exists "$BOX/opt/actions-runner/1/_work")"
  assert_contains "should remove every container the job left" "$docker" "docker rm -f c1 c2"
  assert_contains "should remove every volume the job left" "$docker" "docker volume rm -f v1"
  assert_contains "should keep a trusted runner's layer cache, dropping only dangling images" "$docker" "docker image prune -f"
  assert_not_contains "should not wipe a trusted runner's whole Docker state" "$docker" "system prune"
  assert_contains "should set nothing a job sees itself: the unit's drop-in does" "$log" "toolsdir=unset"
}
it_runs_exactly_one_job_in_a_fresh_workspace_and_cleans_up_after_it

it_wipes_docker_whole_after_an_untrusted_runners_job() {
  # given an untrusted runner with a registration minted
  new_box github RUNNER_TRUST=untrusted; wrapper_tree

  # when the wrapper runs a job
  run_wrapper
  wait "$WRAPPER_PID"
  local docker; docker=$(cat "$BOX/state/docker.log" 2>/dev/null)

  # then Docker state goes whole, layer cache included
  assert_contains "should wipe an untrusted runner's whole Docker state" "$docker" "docker system prune -af --volumes"
  assert_not_contains "should not settle for dangling images" "$docker" "image prune"
}
it_wipes_docker_whole_after_an_untrusted_runners_job

it_forwards_a_stop_to_the_runner_and_cleans_up_only_after_it() {
  # given a runner in the middle of a job
  new_box; wrapper_tree
  run_wrapper RUNSH_SLEEP=5
  local _ rc=0 log
  for _ in $(seq 1 100); do grep -qx ready "$BOX/state/run.log" 2>/dev/null && break; sleep 0.05; done

  # when systemd stops the unit, and the runner takes a moment to wind down
  kill -TERM "$WRAPPER_PID"
  wait "$WRAPPER_PID" || rc=$?
  log=$(cat "$BOX/state/run.log" 2>/dev/null)

  # then the runner hears the stop itself; nothing is cleaned up from under it
  # while it winds its job down; the cleanup still runs once it has exited;
  # and the status is the runner's own, not the signal's
  assert_contains "should forward the stop to the runner" "$log" "got=TERM"
  assert_contains "should leave the workspace in place until the runner has exited" "$log" "work-at-exit=yes"
  assert_contains "should not clean up Docker until the runner has exited" "$log" "cleaned-before-exit=no"
  assert_eq "should exit with the runner's own status" "7" "$rc"
  assert_eq "should still remove the workspace" "no" "$(exists "$BOX/opt/actions-runner/1/_work")"
  assert_contains "should still remove the job's containers" "$(cat "$BOX/state/docker.log" 2>/dev/null)" "docker rm -f c1 c2"
}
it_forwards_a_stop_to_the_runner_and_cleans_up_only_after_it

echo
echo "vendor hooks"

# vendor_probe <commands> -> <commands> with lib.sh, host.env and this
# flavour's vendor.sh loaded, the way <sbin>-admin loads them: from the box's
# lib directory, where vendor.sh sits beside lib.sh
vendor_probe() {
  (
    # shellcheck source=../../roles/runner_host/files/lib.sh
    . "${RUNNER_LIB_DIR}/lib.sh"
    load_host_env || { echo "load_host_env failed"; exit 1; }
    load_vendor
    # The privilege drop, root-only: run as whoever runs the suite, recorded.
    as_runner() { printf '%s\n' "$*" >> "$BOX/state/as_runner.log"; shift; "$@"; }
    eval "$1"
  )
}

it_defines_every_hook_and_always_counts_a_runner_as_registered() {
  # given a GitHub box
  new_box

  # when its hooks are looked up the way <sbin>-admin looks them up
  local hooks registered
  hooks=$(vendor_probe 'for h in vendor_verify vendor_diagnose vendor_reap vendor_janitor vendor_registered; do has_hook "$h" && printf "%s " "$h"; done')
  registered=$(vendor_probe 'vendor_registered 1 && echo yes || echo no')

  # then every hook is there, and a runner that registers itself at every
  # start is never "not registered yet"
  assert_eq "should define every hook" \
    "vendor_verify vendor_diagnose vendor_reap vendor_janitor vendor_registered " "$hooks"
  assert_eq "should count every runner as registered" "yes" "$registered"
}
it_defines_every_hook_and_always_counts_a_runner_as_registered

it_checks_the_token_file_and_asks_github_with_the_token_in_a_file() {
  # given a stored token that is not root's (as every file here is), and an
  # API the box cannot reach
  new_box; github_config

  # when verify runs the flavour's checks
  local out rc=0
  out=$(vendor_probe 'vendor_verify' 2>&1) || rc=$?
  local calls; calls=$(cat "$BOX/state/curl.log" 2>/dev/null)

  # then the wrong ownership fails verify, GitHub is still asked, and the
  # token never reaches curl's command line
  assert_contains "should fail a token file that is not 0600 root:root" "$out" "PAT file permissions are wrong"
  assert_eq "should return non-zero for it" "1" "$rc"
  assert_contains "should still ask GitHub, and say when it cannot" "$out" "could not list runners at your-org (HTTP 000)"
  assert_contains "should pass the token as a header file" "$calls" "-H @"
  assert_not_contains "should never put the token on curl's command line" "$calls" "$TOKEN"
}
it_checks_the_token_file_and_asks_github_with_the_token_in_a_file

it_sends_no_request_without_an_address() {
  # given an organisation and a repository, and parts that are missing or that
  # would change the meaning of the file curl reads
  new_box; github_config
  local f="$BOX/state/address" p good="" bad="" said
  for p in /orgs/your-org/actions/runners '/orgs/Your.Org_1/actions/runners?per_page=100&page=2' \
           /repos/your-org/your.repo/actions/runners/generate-jitconfig /orgs/your-org/actions/runners/12 \
           /orgs/your-org/actions/runners/12/labels; do
    good+="$(vendor_probe "gh_address '$f' '$p' && cat '$f'")"$'\n'
  done

  # when an address is made of each
  for p in '' /orgs//actions/runners /repos/your-org//actions/runners '/orgs/a"b/actions/runners' \
           $'/orgs/a\nb/actions/runners' /orgs/your-org /orgs/a/b/actions/runners /orgs/your-org/actions/runners/12/labels/x; do
    vendor_probe "gh_address '$f' '$p'" && bad+="accepted [$p] "
    [[ ! -s "$f" ]] || bad+="left something for [$p] "
  done
  said=$(vendor_probe 'gh_load; GHA_ORG=""; gh_api GET "$(gh_runners_path)"; echo "code ${GH_CODE}"' 2>&1)

  # then only whole ones are, and a request without one is an error, not a
  # request: nothing is asked of GitHub
  assert_eq "should write whole addresses" "$(printf 'url = "https://api.github.com%s"\n' \
    /orgs/your-org/actions/runners '/orgs/Your.Org_1/actions/runners?per_page=100&page=2' \
    /repos/your-org/your.repo/actions/runners/generate-jitconfig /orgs/your-org/actions/runners/12 \
    /orgs/your-org/actions/runners/12/labels)" "${good%$'\n'}"
  assert_eq "should write nothing else" "" "$bad"
  assert_contains "should say that there is none" "$said" "no address for a request to GitHub"
  assert_contains "should count as no answer" "$said" "code 000"
  assert_eq "should not start a request" "no" "$(exists "$BOX/state/curl.log")"
}
it_sends_no_request_without_an_address

it_shows_how_to_start_a_runner_by_hand_without_sudo_inside() {
  # given a GitHub box
  new_box

  # when diagnose asks the flavour for its own lines
  local inst host
  inst=$(vendor_probe 'vendor_diagnose 1')
  host=$(vendor_probe 'vendor_diagnose')

  # then each runner's wrapper is the root-owned one outside its tree, and the
  # hand-run line reads the registration as the runner user, who has no sudo
  assert_contains "should show the wrapper installed outside the runner tree" "$inst" "wrapper : MISSING"
  assert_contains "should show the runner's registration file" "$inst" "jit file:"
  assert_contains "should read the registration as the runner user" "$host" "\"\$(cat $BOX/run/gha-runner/1.jit)\""
  assert_not_contains "should not ask the runner user for sudo it does not have" "$host" "sudo cat"
}
it_shows_how_to_start_a_runner_by_hand_without_sudo_inside

it_names_the_likely_cause_only_when_a_runner_is_down() {
  # given a GitHub box with no token stored
  new_box
  # when the janitor hands over, once with runner 2 down and once with none
  local down none
  down=$(vendor_probe 'log() { echo "$*"; }; vendor_janitor 2')
  none=$(vendor_probe 'log() { echo "$*"; }; vendor_janitor')

  # then the PAT is named as the likely cause only when something is down, and
  # with no token stored nothing is asked of GitHub
  assert_contains "should name the admin PAT as the likely cause of a down runner" "$down" "Most common cause"
  assert_eq "should say nothing when every runner is up" "" "$none"
  assert_eq "should not reach the network with no token stored" "no" "$(exists "$BOX/state/curl.log")"
}
it_names_the_likely_cause_only_when_a_runner_is_down

it_never_prints_a_file_through_a_link_planted_as_the_runner_version() {
  # given runner 1's tree, where a job replaced bin/runnerversion with a link
  # to a file only root may read
  new_box
  printf '%s\n' "fixture-secret-placeholder" > "$BOX/secret"; chmod 0600 "$BOX/secret"
  mkdir -p "$BOX/opt/actions-runner/1/bin"
  ln -s "$BOX/secret" "$BOX/opt/actions-runner/1/bin/runnerversion"

  # when diagnose shows the runner binary, and then once the file is real
  local planted real
  planted=$(vendor_probe 'vendor_diagnose' 2>&1)
  rm -f "$BOX/opt/actions-runner/1/bin/runnerversion"
  printf '2.338.2\n' > "$BOX/opt/actions-runner/1/bin/runnerversion"
  real=$(vendor_probe 'vendor_diagnose' 2>&1)

  # then the link is never followed, and the real file is read as the runner's user
  assert_not_contains "should never print what a planted link points at" "$planted" "fixture-secret-placeholder"
  assert_contains "should show the version a real file holds" "$real" "2.338.2"
  assert_contains "should read it as the runner's user" "$(cat "$BOX/state/as_runner.log" 2>/dev/null)" \
    "1 dd if=$BOX/opt/actions-runner/1/bin/runnerversion iflag=nofollow"
}
it_never_prints_a_file_through_a_link_planted_as_the_runner_version

echo
echo "which registrations are this host's"

# host_runners -> GitHub's runner list as a box named build-1 sees it, beside
# a box named build-10: GH_RUNNERS for vendor_probe
host_runners() {
  local now old young
  now=$(date +%s); old=$(( now - 3600 )); young=$(( now - 30 ))
  cat <<EOF
[{"id":1,"name":"build-1-1-${old}","status":"offline"},
 {"id":2,"name":"build-1-2-${young}","status":"offline"},
 {"id":3,"name":"build-10-2-${old}","status":"offline"},
 {"id":4,"name":"build-10-1-${young}","status":"offline"},
 {"id":5,"name":"build-1","status":"offline"},
 {"id":6,"name":"build-1-3-${old}","status":"online"},
 {"id":7,"name":"other-build-1-1-${old}","status":"offline"}]
EOF
}

it_reaps_only_this_hosts_own_leaked_registrations() {
  # given GitHub's list seen from build-1: its own runners, offline and online,
  # minted an hour ago and seconds ago, beside build-10's and another host's
  # whose name holds build-1
  if ! command -v jq >/dev/null; then
    printf 'skip  reaping by host name: jq is not installed\n'; return
  fi
  new_box
  local runners doomed orphans
  runners=$(host_runners)

  # when reap and the janitor each pick what to delete
  doomed=$(vendor_probe "GH_RUNNERS='${runners}'; gh_doomed build-1 \$(date +%s) | cut -f1 | tr '\n' ' '")
  orphans=$(vendor_probe "GH_RUNNERS='${runners}'; gh_orphans build-1 \$(date +%s) | tr '\n' ' '")

  # then each takes only build-1's own: never build-10's, which merely starts
  # the same way, never one minted in the last five minutes - still
  # connecting - and never an online one; the janitor, asking nobody, takes no
  # old static registration
  assert_eq "should reap only this host's offline registrations older than five minutes" "1 5 " "$doomed"
  assert_eq "should let the janitor reap only this host's old JIT registrations" "1 " "$orphans"
}
it_reaps_only_this_hosts_own_leaked_registrations

it_counts_only_this_hosts_runners_in_verify() {
  # given the same list, seen from build-1
  if ! command -v jq >/dev/null; then
    printf 'skip  counting by host name: jq is not installed\n'; return
  fi
  new_box
  local runners all online
  runners=$(host_runners)

  # when verify counts this host's runners, and those online
  all=$(vendor_probe "GH_RUNNERS='${runners}'; gh_count build-1")
  online=$(vendor_probe "GH_RUNNERS='${runners}'; gh_count build-1 online")

  # then build-10's and the other host's are not counted as build-1's
  assert_eq "should count only this host's registrations" "4" "$all"
  assert_eq "should count only this host's online runners" "1" "$online"
}
it_counts_only_this_hosts_runners_in_verify

echo
echo "further registrations"

SECOND_TOKEN="fixture-token-placeholder-second"

# second_registration [<runners>] - runner_github_more_registrations as the role
# writes it on the box: runner 2 (or <runners>) given to second-org, with its
# own labels and its own PAT, in the root-only directory beside env and pat,
# and the box's other runners kept by the main registration
second_registration() {
  local d="$BOX/etc/github-runner/registrations"
  mkdir -p "$d"
  cat > "$d/second-org.env" <<EOF
GHA_SCOPE="org"
GHA_ORG="second-org"
GHA_REPO=""
GHA_GROUP_ID="4"
GHA_LABELS="self-hosted,linux,x64,second"
GHA_RUNNERS="${1:-2}"
EOF
  printf '%s' "$SECOND_TOKEN" > "$d/second-org.pat"
  local n kept=""
  for n in 1 2 3; do [[ "${1:-2}" == "$n" ]] || kept+="${n} "; done
  printf 'GHA_RUNNERS="%s"\n' "${kept% }" > "$d/main"
  chmod 0700 "$d"; chmod 0600 "$d/main" "$d/second-org.env" "$d/second-org.pat"
}

# api_that_mints - a stand-in curl that also records the token each request
# carried (read from its -H @file, the way curl reads it), and answers a JIT
# request the way GitHub does: a single-use config and the registration's id
api_that_mints() {
  cat > "$BOX/bin/curl" <<'EOF'
#!/usr/bin/env bash
state="${STANDIN_STATE:?}"
. "${state}/curl-request"
prev=""
for a in "$@"; do
  if [[ "$prev" == "-H" && "$a" == @* ]]; then
    sed -n 's/^Authorization: Bearer //p' "${a#@}" >> "${state}/tokens.log"
  fi
  prev="$a"
done
if [[ "$address" == *generate-jitconfig* ]]; then
  printf '{"encoded_jit_config":"fixture-jit-placeholder","runner":{"id":42}}'
  exit 0
fi
exit 7
EOF
  chmod 0755 "$BOX/bin/curl"
}

# mint_as_root <n> -> gha-jitconfig's own main for runner <n>, with the one
# root-only step, handing the registration to the runner's group, skipped
mint_as_root() {
  (
    . "${GITHUB_FILES}/gha-jitconfig.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    run_reset() { reset_double "$@"; }
    chown() { :; }
    main "$1"
  )
}

it_mints_each_runner_at_its_own_registration_with_its_own_token() {
  # given a box whose runner 2 is given to second-org, and an API that answers
  if ! command -v jq >/dev/null; then
    printf 'skip  minting at a further registration: jq is not installed\n'; return
  fi
  new_box; github_config; second_registration; api_that_mints

  # when runners 1 and 2 start
  local rc1=0 rc2=0 calls tokens
  mint_as_root 1 >/dev/null 2>&1 || rc1=$?
  mint_as_root 2 >/dev/null 2>&1 || rc2=$?
  calls=$(cat "$BOX/state/curl.log" 2>/dev/null); tokens=$(cat "$BOX/state/tokens.log" 2>/dev/null)

  # then runner 1 registers at the main organisation with the main token, and
  # runner 2 at second-org, in its group, with its labels and its own token;
  # each records where it was minted, for its stop to delete it there
  assert_eq "should start both runners" "0 0" "${rc1} ${rc2}"
  assert_contains "should register runner 1 at the main organisation" "$(sed -n 1p <<<"$calls")" "/orgs/your-org/actions/runners/generate-jitconfig"
  assert_contains "should register runner 2 at its further registration" "$(sed -n 2p <<<"$calls")" "/orgs/second-org/actions/runners/generate-jitconfig"
  assert_eq "should send each organisation only its own token" "${TOKEN}|${SECOND_TOKEN}" "$(paste -sd'|' <<<"$tokens")"
  assert_contains "should register runner 2 in its own runner group" "$(sed -n 2p <<<"$calls")" '"runner_group_id":4'
  assert_contains "should register runner 2 with its own labels" "$(sed -n 2p <<<"$calls")" '"labels":["self-hosted","linux","x64","second"]'
  assert_contains "should name runner 2 after the host, as any other" "$(sed -n 2p <<<"$calls")" '"name":"build-01-2-'
  assert_eq "should record where each registration was minted" "|second-org" \
    "$(cat "$BOX/run/gha-runner/1.reg" 2>/dev/null)|$(cat "$BOX/run/gha-runner/2.reg" 2>/dev/null)"
  assert_not_contains "should never put a token on curl's command line" "$calls" "fixture-token-placeholder"
}
it_mints_each_runner_at_its_own_registration_with_its_own_token

it_keeps_heavy_on_runner_1_whatever_its_registration() {
  # given runner 1, the heavy one, given to second-org
  if ! command -v jq >/dev/null; then
    printf 'skip  heavy at a further registration: jq is not installed\n'; return
  fi
  new_box; github_config; second_registration 1; api_that_mints

  # when runners 1 and 2 start
  mint_as_root 1 >/dev/null 2>&1; mint_as_root 2 >/dev/null 2>&1
  local calls; calls=$(cat "$BOX/state/curl.log" 2>/dev/null)

  # then the heavy label follows runner 1 to second-org, and runner 2 at the
  # main organisation does not take it
  assert_contains "should register runner 1 at second-org with the heavy label" "$(sed -n 1p <<<"$calls")" '"second","heavy"]'
  assert_contains "should register runner 2 at the main organisation" "$(sed -n 2p <<<"$calls")" "/orgs/your-org/"
  assert_not_contains "should not label runner 2 heavy" "$(sed -n 2p <<<"$calls")" '"heavy"'
}
it_keeps_heavy_on_runner_1_whatever_its_registration

it_refuses_a_further_registration_without_its_own_token() {
  # given runner 2 given to second-org, whose PAT file is missing
  new_box; github_config; second_registration; api_that_mints
  rm -f "$BOX/etc/github-runner/registrations/second-org.pat"

  # when runner 2 starts
  local out rc=0
  out=$(mint_as_root 2 2>&1) || rc=$?

  # then it fails, naming the registration, and asks GitHub nothing: the main
  # token is another organisation's and is never sent in its place
  assert_eq "should fail the start" "1" "$rc"
  assert_contains "should name the registration that has no token" "$out" "no admin PAT for the registration second-org (runner 2)"
  assert_eq "should not reach GitHub with any token" "no" "$(exists "$BOX/state/curl.log")"
  assert_eq "should leave no registration behind" "no" "$(exists "$BOX/run/gha-runner/2.jit")"
}
it_refuses_a_further_registration_without_its_own_token

it_never_falls_back_to_the_main_registration_when_files_are_missing_or_partial() {
  # given runner 2 given to second-org, on a box where a converge stopped half
  # way: once its env file is gone, once it lacks the organisation, and once
  # two registrations are exchanging runners and neither names it yet
  local d out rc calls="" gone partial between
  new_box; github_config; second_registration; api_that_mints
  d="$BOX/etc/github-runner/registrations"

  # when runner 2 starts in each state
  rm -f "$d/second-org.env"
  rc=0; out=$(mint_as_root 2 2>&1) || rc=$?; gone="${rc} ${out}"
  second_registration; sed -i '/^GHA_ORG=/d' "$d/second-org.env"
  rc=0; out=$(mint_as_root 2 2>&1) || rc=$?; partial="${rc} ${out}"
  second_registration; sed -i 's/^GHA_RUNNERS=.*/GHA_RUNNERS="3"/' "$d/second-org.env"
  rc=0; out=$(mint_as_root 2 2>&1) || rc=$?; between="${rc} ${out}"
  calls=$(cat "$BOX/state/curl.log" 2>/dev/null)

  # then it fails each time, saying which files to look at, and no organisation
  # is asked for anything: not the main one, and not with either token
  assert_contains "should refuse a runner whose env file is gone" "$gone" "1 "
  assert_contains "should say no registration names it" "$gone" "runner 2 is given to no registration"
  assert_contains "should refuse an env file without its organisation, by name" "$partial" "given to the registration second-org, which has no complete configuration"
  assert_contains "should refuse a runner between two registrations" "$between" "runner 2 is given to no registration"
  assert_eq "should ask GitHub nothing" "" "$calls"
}
it_never_falls_back_to_the_main_registration_when_files_are_missing_or_partial

it_registers_with_what_is_stored_after_the_backoff_not_before() {
  # given runner 2 at second-org, waiting out a backoff while a converge moves
  # it to the main registration and a rotation replaces the main PAT
  if ! command -v jq >/dev/null; then
    printf 'skip  registering after the backoff: jq is not installed\n'; return
  fi
  new_box; github_config; second_registration; api_that_mints

  # when its wait ends
  (
    . "${GITHUB_FILES}/gha-jitconfig.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    run_reset() { reset_double "$@"; }
    chown() { :; }
    wait_out_backoff() { second_registration 3; printf '%s-rotated' "$TOKEN" > "$BOX/etc/github-runner/pat"; }
    main 2
  ) >/dev/null 2>&1

  # then it registers where it belongs now, with the token stored now
  assert_contains "should register at the main organisation" "$(cat "$BOX/state/curl.log" 2>/dev/null)" "/orgs/your-org/"
  assert_eq "should use the rotated token" "${TOKEN}-rotated" "$(cat "$BOX/state/tokens.log" 2>/dev/null)"
}
it_registers_with_what_is_stored_after_the_backoff_not_before

it_keeps_no_id_it_cannot_place() {
  # given runner 2 at second-org, and a run directory where the record of the
  # place cannot be written
  if ! command -v jq >/dev/null; then
    printf 'skip  an id without its place: jq is not installed\n'; return
  fi
  new_box; github_config; second_registration; api_that_mints
  mkdir -p "$BOX/run/gha-runner/2.reg"

  # when runner 2 registers
  mint_as_root 2 >/dev/null 2>&1

  # then no id is kept: its stop would take it for the main organisation's
  assert_eq "should keep no id without its place" "no" "$(exists "$BOX/run/gha-runner/2.id")"
}
it_keeps_no_id_it_cannot_place

# reap_as_root <n> -> gha-jitreap's own main for runner <n>
reap_as_root() {
  (
    . "${GITHUB_FILES}/gha-jitreap.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    main "$1"
  )
}

it_deletes_a_registration_where_it_was_minted() {
  # given runner 2 at the end of a cycle minted at second-org, runner 3 at the
  # end of one minted before further registrations existed (no record), and
  # runner 1 at the end of one minted at a registration since removed
  new_box; github_config; second_registration 3; api_that_mints
  local r="$BOX/run/gha-runner"
  printf '201' > "$r/2.id"; printf 'second-org\n' > "$r/2.reg"
  printf '301' > "$r/3.id"
  printf '101' > "$r/1.id"; printf 'gone-org\n' > "$r/1.reg"

  # when each one's ExecStopPost runs, after a converge moved runner 2 back to
  # the main registration and gave runner 3 to second-org
  reap_as_root 2 >/dev/null 2>&1; reap_as_root 3 >/dev/null 2>&1; reap_as_root 1 >/dev/null 2>&1
  local calls tokens
  calls=$(cat "$BOX/state/curl.log" 2>/dev/null); tokens=$(cat "$BOX/state/tokens.log" 2>/dev/null)

  # then each registration is deleted where it was minted, with that place's
  # token; one whose registration is gone is left, never tried with the main
  # token; and every marker goes
  assert_contains "should delete runner 2's at second-org, where it was minted" "$(sed -n 1p <<<"$calls")" "/orgs/second-org/actions/runners/201"
  assert_contains "should delete runner 3's unrecorded one at the main organisation" "$(sed -n 2p <<<"$calls")" "/orgs/your-org/actions/runners/301"
  assert_eq "should send each place only its own token" "${SECOND_TOKEN}|${TOKEN}" "$(paste -sd'|' <<<"$tokens")"
  assert_not_contains "should not try a removed registration's with another token" "$calls" "/101"
  assert_eq "should remove every marker" "no no no" "$(exists "$r/1.reg") $(exists "$r/2.reg") $(exists "$r/1.id")"
}
it_deletes_a_registration_where_it_was_minted

it_gives_every_runner_no_entry_names_to_the_main_registration() {
  # given a box with no further registration, and one whose runner 2 is given away
  new_box; github_config
  local none given of2 of3
  none=$(vendor_probe 'gh_runners_of ""; gh_registrations; echo end')
  second_registration
  given=$(vendor_probe 'gh_runners_of ""; gh_runners_of second-org')
  of2=$(vendor_probe 'gh_registration_of 2'); of3=$(vendor_probe 'gh_registration_of 3')

  # then with none, every runner is the main registration's, as before; with
  # one, runner 2 is second-org's and the others stay where they were
  assert_eq "should give every runner to the main registration without further ones" $'1 2 3\nend' "$none"
  assert_eq "should take runner 2 from the main registration only" $'1 3\n2' "$given"
  assert_eq "should look runner 2 up at second-org, and runner 3 nowhere else" "second-org|" "${of2}|${of3}"
}
it_gives_every_runner_no_entry_names_to_the_main_registration

it_checks_every_registration_in_verify_and_the_janitor() {
  # given runner 2 given to second-org, and an API the box cannot reach
  new_box; github_config; second_registration; api_that_mints

  # when verify and the janitor run, then verify once more with second-org's PAT gone
  local out jan rc=0 gone grc=0 pairs wrong
  out=$(vendor_probe 'vendor_verify' 2>&1) || rc=$?
  jan=$(vendor_probe 'log() { echo "$*"; }; vendor_janitor' 2>&1)
  # Each request beside the token it carried: one line in each log per request.
  pairs=$(paste -d' ' <(grep -o '/orgs/[a-z-]*/' "$BOX/state/curl.log") "$BOX/state/tokens.log")
  wrong=$(grep -vxE "/orgs/your-org/ ${TOKEN}|/orgs/second-org/ ${SECOND_TOKEN}" <<<"$pairs")
  rm -f "$BOX/etc/github-runner/registrations/second-org.pat"
  gone=$(vendor_probe 'vendor_verify' 2>&1) || grc=$?

  # then each registration is asked about with its own token, each check names
  # where it looked, and a further registration without its PAT fails verify
  # by name
  assert_contains "should ask about the main registration" "$out" "could not list runners at your-org (HTTP 000)"
  assert_contains "should ask about the further registration" "$out" "could not list runners at second-org (HTTP 000)"
  assert_contains "should check the main PAT in the janitor" "$jan" "check the admin PAT for your-org"
  assert_contains "should check the further PAT in the janitor" "$jan" "check the admin PAT for second-org"
  assert_eq "should send each place only its own token" "" "$wrong"
  assert_contains "should have asked the main organisation" "$pairs" "/orgs/your-org/ ${TOKEN}"
  assert_contains "should have asked second-org" "$pairs" "/orgs/second-org/ ${SECOND_TOKEN}"
  assert_contains "should fail a further registration with no PAT, by name" "$gone" "no admin PAT for the registration second-org"
  assert_eq "should return non-zero for it" "1" "$grc"
}
it_checks_every_registration_in_verify_and_the_janitor

it_reaps_at_every_registration() {
  # given runner 2 given to second-org, and an API the box cannot reach
  new_box; github_config; second_registration; api_that_mints

  # when reap runs
  local out; out=$(vendor_probe 'head1() { echo "$*"; }; vendor_reap' 2>&1)

  # then it looks for leaked registrations at both places
  assert_contains "should look at the main organisation" "$out" "could not list runners at your-org"
  assert_contains "should look at the further registration" "$out" "could not list runners at second-org"
}
it_reaps_at_every_registration

it_asks_before_it_reaps_at_every_registration() {
  # given one leaked registration at each organisation, and somebody at the
  # terminal who refuses both deletions
  if ! command -v jq >/dev/null; then
    printf 'skip  asking before a reap: jq is not installed\n'; return
  fi
  new_box; github_config; second_registration
  cat > "$BOX/bin/curl" <<'EOF'
#!/usr/bin/env bash
. "${STANDIN_STATE:?}/curl-request"
while (( $# )); do [[ "$1" == "-o" ]] && out="$2"; shift; done
printf '{"runners":[{"id":7,"name":"build-01-2-1000000000","status":"offline"}]}' > "$out"
printf 200
EOF
  chmod 0755 "$BOX/bin/curl"

  # when reap asks, its answers read from stdin as confirm reads a terminal's
  local out
  out=$(printf 'first\nsecond\n' | vendor_probe 'head1() { :; }
    confirm() { local a; read -r a; echo "answered: ${a}"; return 1; }; vendor_reap' 2>&1)

  # then each question reaches the person, and nothing is deleted
  assert_contains "should ask about the main registration" "$out" "answered: first"
  assert_contains "should ask about the further one, not answer for itself" "$out" "answered: second"
  assert_not_contains "should delete nothing that was refused" "$(cat "$BOX/state/curl.log")" "DELETE"
}
it_asks_before_it_reaps_at_every_registration

it_warns_about_a_runner_still_registered_where_it_was() {
  # given runners 1 and 2 registered at the main organisation before a converge
  # that gave runner 2 to second-org and failed before it restarted anything
  new_box; github_config; second_registration
  local r="$BOX/run/gha-runner" out
  printf '101' > "$r/1.id"; printf '\n' > "$r/1.reg"
  printf '201' > "$r/2.id"; printf '\n' > "$r/2.reg"

  # when verify looks at them
  out=$(vendor_probe 'gh_verify_moved' 2>&1)

  # then it names runner 2 only, and how to move it now
  assert_contains "should name the runner that has not moved" "$out" "runner 2 is still registered at the main registration, not second-org"
  assert_contains "should say how to move it" "$out" "restart-idle"
  assert_not_contains "should leave runner 1 alone" "$out" "runner 1"
}
it_warns_about_a_runner_still_registered_where_it_was

it_shows_where_each_runner_registers_in_diagnose() {
  # given runner 2 given to second-org
  new_box; github_config; second_registration

  # when diagnose shows runners 1 and 2, and the host
  local one two host
  one=$(vendor_probe 'vendor_diagnose 1'); two=$(vendor_probe 'vendor_diagnose 2'); host=$(vendor_probe 'vendor_diagnose')

  # then each names its registration and its PAT file, and the host lists both
  assert_contains "should show runner 1 at the main organisation" "$one" "registers at: your-org"
  assert_contains "should show runner 2 at second-org" "$two" "registers at: second-org (registration second-org)"
  assert_contains "should show runner 2's own PAT file" "$two" "its PAT : 600"
  assert_contains "should list the main registration's runners" "$host" "runners: 1 3"
  assert_contains "should list the further registration's runners" "$host" "runners: 2"
}
it_shows_where_each_runner_registers_in_diagnose

finish
