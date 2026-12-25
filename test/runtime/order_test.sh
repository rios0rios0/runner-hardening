#!/usr/bin/env bash
#
# order_test.sh - the order in which a converge installs what the runners run.
#
# A converge works on a host whose runners go on: one may end its job and start
# again between any two tasks, and a task may fail and leave the host as it is
# until somebody converges again. So whatever a script calls or relies on is
# there before the script. This reads the tasks of the GitHub flavour in the
# order in which Ansible runs them, and fails when a step has moved.
#
# Run from anywhere:  bash test/runtime/order_test.sh   (or: make test)

# shellcheck source=harness.sh
. "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/harness.sh"

# flatten <role> <tasks file> - its lines, with each file it imports or
# includes in the place where it does. What another role is asked for is
# always runner_host's (tasks_from).
flatten() {
  local role="$1" file="$2" line
  local import="(import|include)_tasks: '([a-z_]+)\.yaml'" other="tasks_from: '([a-z_]+)'"
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    printf '%s\n' "$line"
    if [[ "$line" =~ $import ]]; then flatten "$role" "${BASH_REMATCH[2]}"
    elif [[ "$line" =~ $other ]]; then flatten runner_host "${BASH_REMATCH[1]}"
    fi
  done < "${ROOT}/roles/${role}/tasks/${file}.yaml"
}

# In this order. Each is a line of the tasks: a file that is copied, or the
# name of a task.
STEPS=(
  "src: 'lib.sh'"                     # every other script sources it
  "src: 'runner-diskguard.sh'"        # gha-reset deletes with its functions
  "name: 'Write the host configuration, but for a change of the places'"
  "name: 'Prove the release is a whole archive'"   # gha-reset unpacks it
  "name: 'Record whom the runners work for'"       # or gha-jitconfig empties every runner
  "src: 'vendor.sh'"                  # the four below look a registration up with it
  "src: 'gha-reset.sh'"               # gha-jitconfig calls it
  "src: 'gha-places.sh'"
  "src: 'gha-job-started.sh'"         # what the environment file names
  "src: 'gha-run-ephemeral.sh'"       # rests when gha-jitconfig says so
  "- 'gha-jitreap'"                   # deletes what gha-jitconfig registers
  "- 'gha-jitconfig'"
  "name: 'Install the runner trees'"
  "name: 'Remove the older runner releases'"       # until then gha-reset has one, whatever arrived
  "name: 'Retire the runners that fewer places leave over'"      # nobody counts their jobs after it
  "name: 'Write the environment of each runner, with the hook'"  # the drop-in mounts it
  "name: 'Write the places service'"
  "name: 'Write the number of the places'"         # the service reads it once
  "name: 'Ask whether the places service runs what is installed'"
  "name: 'Run the places service'"                 # answers before a unit relies on it
  "name: 'Write the host configuration in full'"
  "name: 'Write the runner unit template'"
  "name: 'Write each runner own drop-in'"
  "name: 'Apply the new definitions'"
  "name: 'Restart the idle runners that started before what is installed'"
  "name: 'Start every runner that is down'"
)

it_installs_what_a_script_needs_before_the_script() {
  # given the tasks of a converge, in the order in which they run
  local tasks step at last=0 before="the start"
  tasks=$(flatten runner_github main)

  for step in "${STEPS[@]}"; do
    # when a step is looked up
    at=$(grep -nF -- "$step" <<<"$tasks" | cut -d: -f1 | paste -sd' ')

    # then it is there once, and after the one before it
    if [[ ! "$at" =~ ^[0-9]+$ ]]; then
      fail "should run once: ${step}" "found at line(s) [${at}] of the tasks"
      continue
    fi
    if (( at > last )); then pass "should come after ${before}: ${step}"
    else fail "should come after ${before}: ${step}" "it runs before it"; fi
    last="$at"; before="$step"
  done
}
it_installs_what_a_script_needs_before_the_script

it_gives_a_new_tree_away_last() {
  # given the tasks that fill a staging directory and make a tree of it
  local at file dir open rest
  for at in 'runner_github/tasks/tree_extract.yaml _runner_github_staging Open the tree to its runner user' \
            'runner_azure_devops/tasks/unpack_agent.yaml _runner_azp_staging Open the unpacked agent to its user'; do
    read -r file dir open <<<"$at"

    # when root is done in there and gives the directory to its user
    rest=$(grep -v '^ *#' "${ROOT}/roles/${file}" | sed -n "/name: .${open}/,\$p")

    # then root only renames it after that, and nothing walks it from its top
    assert_eq "should only rename it afterwards: ${file}" "path: argv: ['mv', '-T', '--'," \
      "$(grep -F "{{ ${dir} }}" <<<"$rest" | grep -vE '(removes|creates):' | sed -E 's/^ *//; s/ "\{\{.*//' | paste -sd' ')"
    assert_eq "should never use recurse, which gives the top away first: ${file}" "" "$(grep -E '^ *recurse:' "${ROOT}/roles/${file}")"
  done
}
it_gives_a_new_tree_away_last

finish
