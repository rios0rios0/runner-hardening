#!/usr/bin/env bash
#
# run_test.sh - run.sh itself: what it makes of a test file that hangs.
#
# Run from anywhere:  bash test/runtime/run_test.sh   (or: make test)

# shellcheck source=harness.sh
. "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/harness.sh"

it_fails_a_file_that_never_ends_and_runs_the_next() {
  # given a story that waits for ever, beside one that passes
  local out rc=0
  mkdir -p "$WORK/suite"
  cat "$ROOT/test/runtime/run.sh" > "$WORK/suite/run.sh"
  printf 'echo "  ok  a first case"\nwhile :; do sleep 0.1; done\n' > "$WORK/suite/a_test.sh"
  printf 'echo "  ok  another file"\n' > "$WORK/suite/b_test.sh"

  # when the suite runs
  out=$(RUNTIME_TEST_LIMIT=1 bash "$WORK/suite/run.sh" 2>&1) || rc=$?

  # then it ends, names the file, and has run the other one
  assert_contains "should name the file that hung" "$out" "FAIL  a_test.sh: did not end within 1 seconds"
  assert_contains "should count what ran, in both files" "$out" "runtime: 2 passed, 1 failed, in 2 file(s)"
  assert_eq "should fail" "1" "$rc"
}
it_fails_a_file_that_never_ends_and_runs_the_next

finish
