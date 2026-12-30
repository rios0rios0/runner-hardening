#!/usr/bin/env bash
#
# reset_test.sh - gha-reset: a runner that changes its registration is emptied
# before it registers there, and gha-jitconfig's part in that.
#
# gha-reset deletes and kills as root. Here it does so as whoever runs the
# suite, so in_reset takes away everything that could reach past the scratch
# box: its runner has a uid nobody has, the processes and mounts it sees are
# files of the box, kill is a stand-in, and it stops at once when one of the
# runner's directories is not the box's. What real ids do is in
# test/converge/reset.sh.
#
# Run from anywhere:  bash test/runtime/reset_test.sh   (or: make test)

# shellcheck source=harness.sh
. "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/harness.sh"

[[ -d "${WORK:-}" && "${BOX:-}" == "${WORK}/box" ]] || { fail "reset_test.sh" "there is no scratch box"; exit 1; }
readonly WORK BOX
NOBODY=70001

HOME1="${BOX}/home/gha1"
TOOLS1="${BOX}/opt/hostedtoolcache-gha1"
TREE1="${BOX}/opt/actions-runner/1"
RECORD1="${BOX}/var/lib/runner-hardening/registered/gha1"
readonly HOME1 TOOLS1 TREE1 RECORD1

# registrations <runners of the main one> <runners of second-org>
registrations() {
  local d="$BOX/etc/github-runner/registrations"
  mkdir -p "$d"
  printf 'GHA_SCOPE="org"\nGHA_ORG="Your-Org"\nGHA_REPO=""\nGHA_GROUP_ID="1"\nGHA_LABELS="a"\nRUNNER_NAME_PREFIX="build-01"\n' > "$BOX/etc/github-runner/env"
  printf 'fixture-token-placeholder' > "$BOX/etc/github-runner/pat"
  printf 'GHA_RUNNERS="%s"\n' "$1" > "$d/main"
  printf 'GHA_SCOPE="org"\nGHA_ORG="Second-Org"\nGHA_REPO=""\nGHA_GROUP_ID="1"\nGHA_LABELS="a"\nGHA_RUNNERS="%s"\n' "$2" > "$d/second-org.env"
  printf 'fixture-token-placeholder-second' > "$d/second-org.pat"
}

# used_box - a box whose runner 1 has worked for your-org, left things everywhere,
# and is given to second-org now
used_box() {
  new_box
  mkdir -p "$BOX"/{tmp,shm,spool/crontabs,mail,cores,ipc,journal/m,cache,release/bin} "${RECORD1%/*}" "$BOX/var/lib/runner-hardening/rootless"
  echo your-org > "$RECORD1"
  registrations "2 3" "1"
  put "$HOME1/.npmrc"; put "$HOME1/.docker/config.json"; put "$HOME1/.cache/go-build/a"
  put "$HOME1/.config/systemd/user/theirs.service"
  put "$HOME1/.config/systemd/user/docker.service.d/10-theirs.conf"
  put "$HOME1/.local/share/docker/overlay2/layer"
  put "$HOME1/.config/systemd/user/docker.service"
  printf 'the unit as installed\n' > "$BOX/var/lib/runner-hardening/rootless/gha1.docker.service"
  put "$TOOLS1/node/20/x64.complete"
  put "$TREE1/_diag/Worker_1.log"; put "$TREE1/run.sh"; put "$TREE1/bin/theirs"
  put "$BOX/spool/crontabs/gha1"; put "$BOX/mail/gha1"; put "$BOX/mail/gha2"
  : > "$BOX/subuid"
  put "$BOX/journal/m/user-${NOBODY}.journal"; put "$BOX/journal/m/system.journal"
  printf 'the release\n' > "$BOX/release/run.sh"
  tar -czf "$BOX/cache/actions-runner-2.338.2.tar.gz" -C "$BOX/release" .
  chmod 1777 "$BOX/tmp" "$BOX/shm"
  # Changes nothing, because only root may; at the runner's files it notes who
  # could enter then: the modes of the staging directory and of the tree.
  cat > "$BOX/bin/chown" <<'EOP'
#!/usr/bin/env bash
b="${STANDIN_STATE%/state}/opt/actions-runner"
[[ "$*" != *"$b"* ]] || echo "$* | $(stat -c %a "$b/.1.staging" "$b/1" 2>/dev/null | paste -sd' ')" >> "${STANDIN_STATE}/owners.log"
EOP
  chmod 0755 "$BOX/bin/chown"
  mkdir -p "$BOX/proc"; echo '1 0 0:1 / / rw - ext4 /dev/root rw' > "$BOX/mountinfo"
  cat > "$BOX/bin/umount" <<'EOP'
#!/usr/bin/env bash
printf 'umount %s\n' "$*" >> "${STANDIN_STATE:?}/calls.log"
# The last one on that directory, as the kernel does.
f="${STANDIN_STATE%/state}/mountinfo"
rows=$(tac "$f" | awk -v d="$3" '!gone && $5 == d { gone = 1; next } { print }' | tac); printf '%s\n' "$rows" > "$f"
EOP
  printf '#!/usr/bin/env bash\nprintf "fusermount3 %%s\\n" "$*" >> "${STANDIN_STATE:?}/calls.log"\n' > "$BOX/bin/fusermount3"
  chmod 0755 "$BOX/bin/umount" "$BOX/bin/fusermount3"
  # Notes whether the runner's journal was still there.
  cat > "$BOX/bin/journalctl" <<'EOP'
#!/usr/bin/env bash
echo "journalctl $* $(find "${STANDIN_STATE%/state}/journal" -name 'user-*' | wc -l)" >> "${STANDIN_STATE:?}/calls.log"
EOP
  chmod 0755 "$BOX/bin/journalctl"
  cat > "$BOX/bin/ipcrm" <<'EOP'
#!/usr/bin/env bash
printf 'ipcrm %s\n' "$*" >> "${STANDIN_STATE:?}/ipc.log"
# As the kernel does: the row goes from the very file that is being read, and
# all after it move up. A segment that a process still holds stays, marked.
case "$1" in -m) f=shm ;; -q) f=msg ;; -s) f=sem ;; esac
f="${STANDIN_STATE%/state}/ipc/${f}"
rows=$(awk -v id="$2" -v shm="$1" 'NR > 1 && $2 == id { if (shm != "-m" || $7 == 0) next; $3 = 1600 } { print }' "$f")
printf '%s\n' "$rows" > "$f"
EOP
  chmod 0755 "$BOX/bin/ipcrm"
}

# process <pid> <state> <real> <effective> <saved> <file system's id>
process() { mkdir -p "$BOX/proc/$1"; printf 'Name:\tx\nState:\t%s\nUid:\t%s\t%s\t%s\t%s\nGid:\t0\n' "${@:2}" > "$BOX/proc/$1/status"; }
# mounted <directory, as the kernel writes it> <type> [<options>]
mounted() { printf '2 1 0:2 / %s rw - %s source rw%s\n' "$1" "$2" "${3:+,$3}" >> "$BOX/mountinfo"; }

# in_reset <commands> - runs them with gha-reset sourced, confined to the box
# shellcheck disable=SC2034  # gha-reset's own settings
in_reset() {
  (
    export RUNNER_GUARD="${HOST_FILES}/runner-diskguard.sh"
    # Without it `main` is still the caller's: gha-jitconfig's, which comes here.
    . "${GITHUB_FILES}/gha-reset.sh" || exit
    SHARED_DIRS=("$BOX/tmp" "$BOX/shm" "$BOX/not-there"); COREDUMPS="$BOX/cores"; SPOOL="$BOX/spool"
    MAIL="$BOX/mail"; SYSVIPC="$BOX/ipc"; JOURNALS=("$BOX/journal"); SUBUID="$BOX/subuid"; RELEASES="$BOX/cache"
    DOCKER_WAIT=2
    runner_uid() { echo "$NOBODY"; }
    ensure_root_dir() { mkdir -p "$1"; }
    as_runner() { shift; "$@"; }
    chown() { command chown "$@"; }
    sync() { echo sync >> "$BOX/state/calls.log"; }
    sleep() { :; }
    PROC="$BOX/proc"; MOUNTINFO="$BOX/mountinfo"
    eval "$(declare -f as_owner is_roots seed_path load_host_env | sed -E 's/^(as_owner|is_roots|seed_path|load_host_env) /real_&/')"
    as_owner() { echo "$*" >> "$BOX/state/owner.log"; shift; "$@"; }
    is_roots() { :; }
    setfacl() { echo "setfacl $*" >> "$BOX/state/calls.log"; }
    seed_path() { mkdir -p "$(dirname "$2")"; cat "$1" > "$2"; }
    kill() { echo "kill $*" >> "$BOX/state/calls.log"; local p; for p in "${@:2}"; do command rm -rf "${BOX:?}/proc/$p"; done; }
    load_host_env() {
      real_load_host_env || return 1
      local p; for p in "$(runner_home 1)" "$(runner_toolcache 1)" "$(runner_dir 1)"; do [[ "$p" == "${BOX:?}"/* ]] || { echo "OUTSIDE THE BOX: $p"; exit 99; }; done
    }
    eval "$1"
  )
}
reset_probe() { in_reset "main 1"; }
# known - what main works out before it begins, for a case that calls one step
known='load_host_env; load_vendor; N=1; RUID=$(runner_uid 1); H=$(runner_home 1); TC=$(runner_toolcache 1); R=$(runner_dir 1); STAGING="${RUNNER_BASE}/.1.staging"; load_ids;'
aside() { find "$BOX" -path '*.emptied*' -mindepth 1 ! -name '*.emptied' | wc -l; }

echo "emptying a runner"

it_leaves_nothing_of_the_last_organisation() {
  # given a runner that worked for one organisation
  used_box; process 12 'S (sleeping)' "$NOBODY" "$NOBODY" "$NOBODY" "$NOBODY"
  chmod 0777 "$HOME1" "$TOOLS1" "$TREE1"

  # when it is reset for another
  local out rc=0 home; out=$(reset_probe 2>&1) || rc=$?
  home=$(cd "$HOME1" && find . -type f -o -type l | sort | paste -sd' ')

  # then its home, tool cache, tree, crontab and journal are gone, and what is
  # there is what a converge would have installed
  assert_eq "should succeed" "0" "$rc"
  assert_eq "should leave only the Docker unit in the home" \
    "./.config/systemd/user/default.target.wants/docker.service ./.config/systemd/user/docker.service" "$home"
  assert_eq "should put that unit back as it was installed" "the unit as installed" "$(cat "$HOME1/.config/systemd/user/docker.service")"
  assert_eq "should remove Docker's data as files" "no" "$(exists "$HOME1/.local/share/docker")"
  assert_eq "should empty the tool cache" "" "$(ls -A "$TOOLS1")"
  assert_eq "should install a new tree" "the release" "$(cat "$TREE1/run.sh")"
  assert_eq "should leave no log and no file of the old tree" "no no" "$(exists "$TREE1/_diag") $(exists "$TREE1/bin/theirs")"
  assert_eq "should name the release it unpacked" "2.338.2" "$(cat "$TREE1/.runner-version")"
  assert_contains "should point the new tree at its own Docker" "$(cat "$TREE1/.env")" "DOCKER_HOST=unix:///run/user/${NOBODY}/docker.sock"
  assert_eq "should remove its crontab" "no" "$(exists "$BOX/spool/crontabs/gha1")"
  assert_eq "should remove its mail and nobody else's" "no yes" "$(exists "$BOX/mail/gha1") $(exists "$BOX/mail/gha2")"
  assert_eq "should remove its journal and nobody else's" "no yes" \
    "$(exists "$BOX/journal/m/user-${NOBODY}.journal") $(exists "$BOX/journal/m/system.journal")"
  assert_eq "should have journald open a new one once it is gone" "journalctl --rotate 0" "$(grep '^journalctl' "$BOX/state/calls.log")"
  assert_eq "should record whom it works for now" "second-org" "$(cat "$RECORD1")"
  assert_eq "should make them as a converge does, whatever a job had opened" "750 700 750" "$(stat -c %a "$HOME1" "$TOOLS1" "$TREE1" | paste -sd' ')"
  assert_eq "should have deleted what it put aside" "0" "$(aside)"
  assert_not_contains "should reach nothing outside" "$out" "OUTSIDE"
  assert_not_contains "should not say of a new home that a job changed it" "$out" "a job had changed it"
}
it_leaves_nothing_of_the_last_organisation

it_stops_everything_before_it_deletes_and_records_last() {
  # given a runner with processes left behind
  used_box; process 12 'S (sleeping)' "$NOBODY" "$NOBODY" "$NOBODY" "$NOBODY"

  # when it is reset
  reset_probe >/dev/null 2>&1

  # then the user manager stops first, the rest is killed, it starts again
  # after the deletion, and the disk is written before the record
  local calls; calls=$(grep -vE 'daemon-reload' "$BOX/state/calls.log" | sort -u -k1,2 | wc -l)
  assert_contains "should stop the user manager first" "$(head -1 "$BOX/state/calls.log")" "stop user@${NOBODY}.service"
  assert_contains "should stop its runtime directory, which jobs write to as well" "$(head -1 "$BOX/state/calls.log")" "user-runtime-dir@${NOBODY}.service"
  assert_contains "should kill what is left" "$(cat "$BOX/state/calls.log")" "kill -KILL 12"
  assert_contains "should start the user manager again" "$(tail -2 "$BOX/state/calls.log" | head -1)" "start user@${NOBODY}.service"
  assert_eq "should sync before it records" "sync" "$(tail -1 "$BOX/state/calls.log")"
  if (( calls > 0 )); then pass "should have recorded its calls"; else fail "should have recorded its calls" "none"; fi
}
it_stops_everything_before_it_deletes_and_records_last

it_starts_over_after_an_interruption() {
  # given a reset that stops at each of its steps, as a reboot or the start
  # timeout would stop it
  local step got="" after="" want="" again=""
  for step in stop_everything end_own_mounts put_aside put_tree_aside forget_journal forget_crashes forget_ipc empty_shared close_aside \
              end_processes delete_aside new_dir seed_home new_tree start_again sync; do
    used_box
    in_reset "${step}() { exit 143; }; main 1" >/dev/null 2>&1
    got+="$(cat "$RECORD1") "

    # when the runner is reset again
    reset_probe >/dev/null 2>&1
    after+="$(cat "$RECORD1" 2>/dev/null):$(exists "$HOME1/.npmrc"):$(exists "$TREE1/_diag"):$(aside) "
    want+="- "; again+="second-org:no:no:0 "
  done

  # then no interruption left a record, not even the old one, and the second
  # run did everything, also with what the first had put aside
  assert_eq "should leave a runner that nobody has worked for" "$want" "$got"
  assert_eq "should do all of it the second time" "$again" "$after"
}
it_starts_over_after_an_interruption

it_empties_nothing_for_a_runner_that_is_given_to_nobody() {
  # given a used runner that no registration names, and one whose registration
  # a converge has only half written
  used_box; registrations "2 3" ""
  local got="" rc=0
  reset_probe >/dev/null 2>&1 || rc=$?
  got="${rc} $(exists "$HOME1/.npmrc") $(cat "$RECORD1")|"
  used_box; sed -i '/^GHA_GROUP_ID=/d' "$BOX/etc/github-runner/registrations/second-org.env"

  # when it is reset
  rc=0; reset_probe >/dev/null 2>&1 || rc=$?
  got+="${rc} $(exists "$HOME1/.npmrc") $(cat "$RECORD1")"

  # then it stays as it was, record included, for the start that follows a converge
  assert_eq "should not empty a runner without knowing for whom" "1 yes your-org|1 yes your-org" "$got"
}
it_empties_nothing_for_a_runner_that_is_given_to_nobody

it_refuses_when_a_step_does_not_do_its_work() {
  # given processes that do not die, and a Docker that does not come back
  local got="" out
  used_box; process 12 'D (disk sleep)' "$NOBODY" "$NOBODY" "$NOBODY" "$NOBODY"

  # when each is reset
  out=$(in_reset 'kill() { :; }; main 1' 2>&1) && got+="ok "; got+="$(cat "$RECORD1") "
  assert_contains "should say that processes do not end" "$out" "do not end"
  assert_eq "should make no new home for them" "no" "$(exists "$HOME1")"
  used_box; printf '#!/usr/bin/env bash\nexit 1\n' > "$BOX/bin/docker"
  out=$(reset_probe 2>&1) && got+="ok "; got+="$(cat "$RECORD1") "
  assert_contains "should say that Docker did not come back" "$out" "did not come back"

  # then it fails each time, and the runner belongs to nobody
  assert_eq "should record nothing that did not happen" "- - " "$got"
}
it_refuses_when_a_step_does_not_do_its_work

it_is_not_kept_waiting_by_what_does_not_go() {
  # given an old home that nothing deletes: rm fails at it, or never ends
  local rm got="" out rc start=$SECONDS
  for rm in 'exit 1' 'exec sleep 40'; do
    used_box
    printf '#!/usr/bin/env bash\nif [[ "$*" == *--one-file-system* ]]; then %s; fi\nexec /usr/bin/rm "$@"\n' "$rm" > "$BOX/bin/rm"; chmod 0755 "$BOX/bin/rm"

    # when the runner is reset
    rc=0; out=$(in_reset 'DELETE_LIMIT=1; main 1' 2>&1) || rc=$?
    got+="${rc} $(cat "$RECORD1") $(exists "$HOME1/.npmrc") $(stat -c %a "$BOX/home/.gha1.emptied")|"
    assert_contains "should name what is left, and its size" "$(grep -E 'home/.gha1.emptied/[^ ]+ \([0-9.]+[KMG]?\)' <<<"$out")" "not deleted yet"
  done

  # then it works for the next one, whose jobs cannot come near it
  assert_eq "should go on without it" "0 second-org no 700|0 second-org no 700|" "$got"
  assert_eq "should not wait for longer than its limit" "yes" "$( (( SECONDS - start < 30 )) && echo yes)"

  # when the janitor comes by, and rm works again
  command rm "$BOX/bin/rm"; hash -r; put "$HOME1/of-the-next"
  rc=0; in_reset 'main 1 leftovers' >/dev/null 2>&1 || rc=$?
  assert_eq "should delete the rest, and nothing of the runner's" "0 0 yes second-org" "${rc} $(aside) $(exists "$HOME1/of-the-next") $(cat "$RECORD1")"
}
it_is_not_kept_waiting_by_what_does_not_go

it_has_the_janitor_come_back_for_it() {
  # given three runners: emptied, in the middle of a reset, and without a record
  used_box; mkdir -p "${RECORD1%/*}"; echo - > "${RECORD1%/*}/gha2"
  sed -i 's/^RUNNER_COUNT=.*//' "$BOX/host.env"; echo 'RUNNER_COUNT="2"' >> "$BOX/host.env"
  printf '#!/usr/bin/env bash\necho "called $*"\n' > "$BOX/reset"; chmod 0755 "$BOX/reset"

  # when the daily janitor runs
  local out
  # shellcheck disable=SC2034  # vendor.sh's
  out=$( . "$BOX/lib/lib.sh"; load_host_env; load_vendor; GH_RESET="$BOX/reset"; gh_janitor_one() { :; }; vendor_janitor 2>&1 )

  # then it asks for what is left, but not beside a reset
  assert_contains "should ask for the runner that has been emptied" "$out" "called 1 leftovers"
  assert_not_contains "should leave a runner alone that a reset is at" "$out" "called 2"
}
it_has_the_janitor_come_back_for_it

it_touches_nothing_when_something_is_missing() {
  # given a host that lacks one of the things a reset needs, or has something
  # that it cannot put aside
  local got="" want="" rc out break say
  while IFS='|' read -r break say; do
    used_box

    # when a runner is reset there
    rc=0; out=$(in_reset "${break}; main 1" 2>&1) || rc=$?

    # then it says so, and has not begun
    assert_contains "should say: ${say}" "$out" "$say"
    got+="${rc} $(exists "$HOME1/.npmrc") $(cat "$RECORD1") $(grep -c stop "$BOX/state/calls.log")|"; want+="1 yes your-org 0|"
  done <<'CASES'
unset -f put_unit_back|the disk guard is older
unset -f seed_path|the shared library is older
printf half > "$BOX/cache/actions-runner-2.338.2.tar.gz"|no whole runner release
: > "$BOX/var/lib/runner-hardening/rootless/gha1.docker.service"|no copy of the rootless Docker unit
is_roots() { OPEN="$1"; [[ "$1" != */opt ]]; }|/opt can be changed by others than root
mounted "$HOME1" ext4|gha1 is a file system of its own
mounted "$TOOLS1" fuse.x user_id=0|hostedtoolcache-gha1 is a file system of its own
mounted "$TREE1/_work" xfs|/1/_work is a file system of its own
CASES
  assert_eq "should not begin what it cannot finish" "$want" "$got"
}
it_touches_nothing_when_something_is_missing

it_looks_at_every_directory_above() {
  # given the owners and modes on the way to a home
  local got="" modes
  used_box
  for modes in '0 755 0 755' '0 755 1000 755' '0 1777 0 755' '0 755 0 775'; do

    # when root asks whether a name there can be exchanged
    got+="$(MODES="$modes" in_reset 'read -r u1 m1 u2 m2 <<<"$MODES"; realpath() { echo /home; }
      stat() { if [[ "$4" == / ]]; then set -- "$2" "$u1" "$m1"; else set -- "$2" "$u2" "$m2"; fi; if [[ "$1" == %u ]]; then echo "$2"; else echo "$3"; fi; }
      real_is_roots /home && echo yes || echo "$OPEN,"') "
  done

  # then only the one that is root's all the way is safe
  assert_eq "should trust only what is root's up to the top, and say what is not" \
    "yes /home (owner 1000, mode 755), / (owner 0, mode 1777), /home (owner 0, mode 775), " "$got"
}
it_looks_at_every_directory_above

it_ends_a_process_by_any_of_its_ids() {
  # given processes that have the runner's id as one of their four, one of a
  # container, one that is over, and those of others
  used_box; printf 'gha1:231072:65536\n' > "$BOX/subuid"
  process 11 'S (sleeping)' "$NOBODY" 5 5 5; process 12 'S (sleeping)' 5 "$NOBODY" 5 5
  process 13 'S (sleeping)' 5 5 "$NOBODY" 5; process 14 'S (sleeping)' 5 5 5 "$NOBODY"
  process 15 'R (running)' 231080 231080 231080 231080; process 16 'Z (zombie)' "$NOBODY" "$NOBODY" "$NOBODY" "$NOBODY"
  process 17 'S (sleeping)' 5 5 5 5; process 18 'S (sleeping)' 296608 296608 296608 296608

  # when they are ended
  local rc=0; in_reset "$known end_processes" >/dev/null 2>&1 || rc=$?

  # then the five go, and nobody waits for the one that is over
  assert_eq "should end these and no others" "0 kill -KILL 11 12 13 14 15" "${rc} $(paste -sd' ' "$BOX/state/calls.log")"
}
it_ends_a_process_by_any_of_its_ids

it_ends_the_mounts_of_the_runner() {
  # given FUSE mounts of the runner, one with a blank in its name inside of
  # another, one of a neighbour, and one of the host
  used_box
  mounted "$BOX/tmp/a" fuse.x "user_id=${NOBODY},group_id=1"; mounted "$BOX/tmp/a/b\\040c" fuse "user_id=${NOBODY}"
  mounted "$BOX/tmp/d" fuse.x "user_id=${NOBODY}1"; mounted "$BOX/tmp/e" ext4

  # when they are ended
  in_reset "$known end_own_mounts" >/dev/null 2>&1

  # then its own go, as the runner, the inner one first
  assert_eq "should end its own" "fusermount3 -u -z -- $BOX/tmp/a/b c|fusermount3 -u -z -- $BOX/tmp/a" "$(paste -sd'|' "$BOX/state/calls.log")"
  assert_eq "should do it with the runner's id" "2" "$(grep -c "^${NOBODY} fusermount3" "$BOX/state/owner.log")"

  # given a home on which two neighbours mounted something
  used_box; mounted "$HOME1" fuse.x user_id=5; mounted "$HOME1" fuse.x user_id=6

  # when the runner is reset
  local rc=0; reset_probe >/dev/null 2>&1 || rc=$?

  # then root takes both off, and the home goes with all that was under them
  assert_eq "should take off what covers the home" "0 2 no" "${rc} $(grep -c "^umount -l -- $HOME1\$" "$BOX/state/calls.log") $(exists "$HOME1/.npmrc")"

  # given one that comes back each time
  used_box; mounted "$HOME1" fuse.x user_id=5; printf '#!/usr/bin/env bash\nexit 1\n' > "$BOX/bin/umount"
  local out; rc=0; out=$(in_reset 'TRIES=3; main 1' 2>&1) || rc=$?
  assert_eq "should not move what it cannot close" "1 yes -" "${rc} $(exists "$HOME1/.npmrc") $(cat "$RECORD1")"
  assert_contains "should say which" "$out" "could not close $HOME1"
}
it_ends_the_mounts_of_the_runner

it_takes_the_newest_release_that_is_whole() {
  # given a converge that has just downloaded a new release, whole or not
  local got=""
  used_box; command cp "$BOX/cache/actions-runner-2.338.2.tar.gz" "$BOX/cache/actions-runner-2.1000.0.tar.gz"
  reset_probe >/dev/null 2>&1; got="$(cat "$TREE1/.runner-version") "
  used_box; printf 'half' > "$BOX/cache/actions-runner-2.1000.0.tar.gz"

  # when a runner is reset meanwhile
  reset_probe >/dev/null 2>&1; got+="$(cat "$TREE1/.runner-version")"

  # then it does not wait for the end of that converge
  assert_eq "should take the newer one, unless it is not whole" "2.1000.0 2.338.2" "$got"
}
it_takes_the_newest_release_that_is_whole

# What a job may call a file. The first becomes the relative path "etc" where a
# list is read line by line.
NAMES=($'x\netc' ' a b ' '*' '-rf' $'\n' $'end\n' '..x' "\$(id)" '%s\n')

it_deletes_files_of_any_name_and_nothing_else() {
  # given such files and directories in the home, the tool cache and the tree
  local d n out rc=0 left
  used_box
  for d in "$HOME1" "$HOME1/.cache" "$TOOLS1" "$TREE1"; do
    for n in "${NAMES[@]}"; do mkdir -p "$d/$n"; : > "$d/$n/$n"; done
  done
  mkdir -p "$BOX/etc"; put "$BOX/etc/keep"

  # when the runner is reset
  out=$(cd "$BOX" && in_reset 'cd() { :; }; main 1' 2>&1) || rc=$?
  left=$(find "$HOME1" "$TOOLS1" "$TREE1" -mindepth 1 -maxdepth 2 \( -name '*etc' -o -name ' *' -o -name '-*' -o -name '*[*%$]*' -o -name $'*\n' -o -name '..x' \) -print0 | tr '\0\n' '  ')

  # then all of them are gone, and nothing that a part of a name points at
  assert_eq "should succeed" "0" "$rc"
  assert_eq "should leave none of them" "" "$left"
  assert_eq "should not take a part of a name for a path" "yes" "$(exists "$BOX/etc/keep")"
  assert_not_contains "should reach nothing outside" "$out" "OUTSIDE"
}
it_deletes_files_of_any_name_and_nothing_else

it_always_leaves_a_directory_for_the_unit_to_start_in() {
  # given a reset that is killed at each step of taking the old tree away and of
  # putting the new one in place
  local at gone="" after=""
  for at in 'tar() { [[ "$1" != -x* ]] || exit 137; command tar "$@"; }' \
            'close_dir() { [[ "$1" != "$R" ]] || exit 137; }' \
            'find() { [[ "$*" != *"-exec chown"* ]] || exit 137; command find "$@"; }' \
            'rmdir() { exit 137; }' \
            'chmod() { [[ "$1 $3" != "0750 $R" ]] || exit 137; command chmod "$@"; }'; do
    used_box
    ( cd "$TREE1" && in_reset "${at}; main 1" ) >/dev/null 2>&1

    # when systemd starts the unit again, which first enters that directory
    ( cd "$TREE1" && reset_probe ) >/dev/null 2>&1 || gone+="failed: ${at} "
    after+="$(cat "$RECORD1" "$TREE1/run.sh" 2>/dev/null | paste -sd:):$(exists "$TREE1/_diag"):$(exists "$BOX/opt/actions-runner/.1.staging"):$(stat -c %a "$TREE1") "
  done

  # then it can, and the second reset does all of it
  assert_eq "should never take the directory away" "" "$gone"
  assert_eq "should put the whole tree in place the second time" "$(printf 'second-org:the release:no:no:750 %.0s' {1..5})" "$after"
}
it_always_leaves_a_directory_for_the_unit_to_start_in

it_gives_the_new_tree_away_last() {
  # given a used runner
  used_box

  # when it is reset
  local rc=0 b="$BOX/opt/actions-runner"
  in_reset 'main 1' >/dev/null 2>&1 || rc=$?

  # then what is in the staging directory changes its owner while that and the tree
  # are closed, the directory itself never does, and the tree is the last
  assert_eq "should have reset it" "0" "$rc"
  assert_eq "should change owners only behind closed doors" \
    "root:root -- $b/1 | 700|-R -h gha1:gha1 -- $b/.1.staging/* | 700 700|gha1:gha1 -- $b/1 | 700" \
    "$(sed -E 's#( [^ |]*/\.1\.staging/[^ |]+)+#'" $b/.1.staging/*#" "$BOX/state/owners.log" | paste -sd'|')"
  assert_eq "should give the settings to the runner and keep the version root's" "yes no" \
    "$(grep -q 'staging/\.env' "$BOX/state/owners.log" && echo yes) $(grep -q runner-version "$BOX/state/owners.log" && echo yes || echo no)"
  assert_eq "should have written both with their modes" "600 644" "$(stat -c %a "$TREE1/.env" "$TREE1/.runner-version" | paste -sd' ')"
}
it_gives_the_new_tree_away_last

it_never_deletes_through_a_link() {
  # given links that a job planted, to a directory that is not the runner's
  used_box
  put "$BOX/precious/keep"
  ln -s "$BOX/precious" "$HOME1/link"; ln -s "$BOX/precious" "$TOOLS1/link"; ln -s "$BOX/precious" "$TREE1/link"
  ln -s "$BOX/precious" "$HOME1/.local/share/docker/link"

  # when it is reset
  reset_probe >/dev/null 2>&1
  assert_eq "should remove the links and not what they point at" "yes no no" \
    "$(exists "$BOX/precious/keep") $(exists "$HOME1/link") $(exists "$TOOLS1/link")"

  # when the parent of Docker's data, or of the unit, is the link
  used_box; put "$BOX/precious/share/docker/keep"; put "$BOX/precious/systemd/user/keep"
  command rm -rf "${HOME1:?}/.local" "${HOME1:?}/.config"
  ln -s "$BOX/precious" "$HOME1/.local"; ln -s "$BOX/precious" "$HOME1/.config"
  reset_probe >/dev/null 2>&1

  # then nothing behind it is touched
  assert_eq "should not follow a link on the way either" "yes yes" \
    "$(exists "$BOX/precious/share/docker/keep") $(exists "$BOX/precious/systemd/user/keep")"
}
it_never_deletes_through_a_link

# owners <commands> - runs them where a file's owner is in its name, because
# whoever runs the suite cannot make files for others: "theirs*" is another
# runner's, "sub*" a subordinate id's, and all else the runner's own.
owners() {
  local real mode; real=$(PATH="$ORIG_PATH" type -P find); mode=$(PATH="$ORIG_PATH" type -P chmod)
  cat > "$BOX/bin/find" <<EOP
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$BOX/state/find.log"
args=(); ids=0
while (( \$# )); do
  case "\$1 \${2:-}" in
    "-uid ${NOBODY}") args+=(! -name 'theirs*' ! -name 'sub*' ! -name '.gha1.emptied*'); shift ;;
    "-uid +"*|"-uid -"*|"-uid 231080") args+=(-name 'sub*'); shift ;;
    '-printf %U\n') args+=(-printf '%f\n'); ids=1; shift ;;
    *) args+=("\$1") ;;
  esac
  shift
done
# find -execdir refuses a PATH with a relative part, which a developer's may have
export PATH="$BOX/bin:/usr/bin:/bin"
(( ids )) || exec "$real" "\${args[@]}"
"$real" "\${args[@]}" | sed -e 's/^sub.*/231080/;t' -e 's/.*/${NOBODY}/'
EOP
  # Mode 0 on a directory would keep the suite out of it, unlike as_owner.
  cat > "$BOX/bin/chmod" <<EOP
#!/usr/bin/env bash
if [[ "\$1" == 0 ]]; then for f in "\${@:2}"; do [[ "\$f" == -- || -d "\$f" ]] || "$mode" 0 "\$f"; done; exit; fi
exec "$mode" "\$@"
EOP
  chmod 0755 "$BOX/bin/find" "$BOX/bin/chmod"
  in_reset "$known $1"
}

it_empties_what_everybody_writes_to() {
  # given files of the runner, of its containers and of another runner in a
  # shared directory, one of that other's in a directory that is the runner's,
  # and one of the runner's in a directory that is the other's
  local sticky got=""
  for sticky in 1777 0777; do
    used_box; printf 'gha10:900000:65536\ngha1:231072:65536\n' > "$BOX/subuid"
    chmod "$sticky" "$BOX/tmp"
    put "$BOX/tmp/own/theirs-inside"; put "$BOX/tmp/sub-layer/x"; put "$BOX/shm/own"; put "$BOX/tmp/"$'x\nshm'
    put "$BOX/tmp/theirs/own"; put "$BOX/tmp/theirs/sub"; put "$BOX/tmp/theirs/theirs"; put "$BOX/tmp/theirs-alone"

    # when they go
    local rc=0; owners 'empty_shared; delete_aside' >/dev/null 2>&1 || rc=$?
    got+="${rc}: $(cd "$BOX/tmp" && find . -mindepth 1 | sed 's|^\./||' | sort | paste -sd' ')|"
  done

  # then whatever is the runner's or a container's went, a directory at the top
  # with all that anybody put in it, and the rest is as it was. Where the top is
  # not sticky, nothing moves: it all goes with its owner's rights.
  assert_eq "should leave what is somebody else's, and nothing more" \
    "0: theirs theirs-alone theirs/theirs|0: own own/theirs-inside theirs theirs-alone theirs/theirs|" "$got"
  assert_eq "should empty every one of the directories, and keep them" "yes " "$(exists "$BOX/shm") $(ls -A "$BOX/shm")"
  assert_contains "should look for all the ids of the runner's containers, and no others" "$(cat "$BOX/state/find.log")" "-uid +231071 -uid -296608"
  assert_eq "should act as each owner, by its number" "231080 ${NOBODY}" "$(cut -d' ' -f1 "$BOX/state/owner.log" | sort -u | paste -sd' ')"
}
it_empties_what_everybody_writes_to

it_is_not_held_up_by_another_runner() {
  # given a directory of the runner's inside another's, with that other's file in it
  used_box; put "$BOX/tmp/theirs/own/theirs"

  # when the shared directories are emptied
  local out rc=0
  out=$(owners empty_shared 2>&1) || rc=$?

  # then what cannot go is named, and the runner is not kept out
  assert_eq "should go on" "0 yes" "${rc} $(exists "$BOX/tmp/theirs/own/theirs")"
  assert_contains "should say what stays" "$out" "in a directory of somebody else's: $BOX/tmp/theirs/own"

  # given a file, and then a setuid program, that not even its owner can change
  used_box; put "$BOX/tmp/theirs/own"
  rc=0; owners 'as_owner() { :; }; empty_shared' >/dev/null 2>&1 || rc=$?
  assert_eq "should go on with a file as well" "0" "$rc"
  command chmod 4755 "$BOX/tmp/theirs/own"
  rc=0; out=$(owners 'as_owner() { :; }; empty_shared' 2>&1) || rc=$?
  assert_eq "should not hand a program that runs as the runner to anybody" "1" "$rc"
  assert_contains "should say where it is" "$out" "for everybody does not go: $BOX/tmp/theirs/own"
}
it_is_not_held_up_by_another_runner

it_closes_what_lies_aside() {
  # given setuid programs of the runner, of a container and of a neighbour, and
  # open directories, in what this reset and an earlier one put aside
  used_box; printf 'gha1:231072:65536\n' > "$BOX/subuid"
  local a="$BOX/home/.gha1.emptied/now/old" b="$BOX/opt/.hostedtoolcache-gha1.emptied/before/old" c="$BOX/tmp/.gha1.emptied.x/d"
  put "$a/open/own"; put "$a/open/sub"; put "$a/open/theirs"; put "$a/plain"; put "$b/own"; put "$c/own"
  command chmod 4755 "$a/open/own" "$a/open/theirs"; command chmod 2755 "$a/open/sub" "$b/own" "$c/own"; command chmod 0777 "$a/open"

  # when it is closed
  local rc=0; owners close_aside >/dev/null 2>&1 || rc=$?

  # then no program of the runner's ids has a mode, and nobody writes in there
  assert_eq "should close them all, but nothing of the neighbour's" "0 0 0 0 0 4755 700 644" \
    "${rc} $(stat -c %a "$a/open/own" "$a/open/sub" "$b/own" "$c/own" "$a/open/theirs" "$a/open" "$a/plain" | sed 's/^6[46]4$/644/' | paste -sd' ')"

  # given one that stays, and a directory that stays open
  used_box; put "$a/own"; command chmod 0777 "$a"
  rc=0; owners 'as_owner() { :; }; close_aside' >/dev/null 2>&1 || rc=$?
  assert_eq "should go on with an open directory" "0" "$rc"
  command chmod 4755 "$a/own"; rc=0; local out; out=$(owners 'as_owner() { :; }; close_aside' 2>&1) || rc=$?
  assert_eq "should not go on with a program" "1" "$rc"
  assert_contains "should name it" "$out" "cannot be closed: $a/own"
}
it_closes_what_lies_aside

it_closes_files_before_there_are_new_ones() {
  # given a used runner
  used_box

  # when it is reset
  in_reset 'note() { echo "$1 $(ls -d "$HOME1" "$TOOLS1" "$TREE1"/* 2>/dev/null | wc -l)" >> "$BOX/state/order"; }
    empty_shared() { note shared; }; close_aside() { note aside; }; eval "$(declare -f end_processes | sed "1s/^/real_/")"; end_processes() { note ended; real_end_processes; }; main 1' >/dev/null 2>&1

  # then whatever changes modes with the owner's rights is done by then, and the
  # last look at the processes comes after it
  assert_eq "should close first, then look for processes, then make new ones" "ended 5|shared 0|aside 0|ended 0" "$(paste -sd'|' "$BOX/state/order")"
}
it_closes_files_before_there_are_new_ones

it_acts_as_an_owner_and_no_longer_than_its_limit() {
  # given a setpriv that shows its arguments, and then one that goes on for long, as a
  # walk does that a process of the same owner has stopped
  used_box
  printf '#!/usr/bin/env bash\nif [[ "${@: -1}" == wait ]]; then trap "" TERM; for i in {1..60}; do /usr/bin/sleep 0.2; done; fi\necho "$*"\n' > "$BOX/bin/setpriv"; chmod 0755 "$BOX/bin/setpriv"

  # when something is done as an owner
  local args rc=0 start=$SECONDS
  args=$(in_reset 'real_as_owner 231080 find x')
  in_reset 'OWNER_LIMIT=1; real_as_owner 231080 wait' >/dev/null 2>&1 || rc=$?

  # then it has that number and one capability, and ends whatever it does
  assert_eq "should take the number and pass directories, and nothing else" \
    "--reuid=231080 --regid=231080 --clear-groups --inh-caps=-all,+dac_override --ambient-caps=-all,+dac_override -- find x" "$args"
  # uutils' timeout says 124 where GNU's says 137.
  assert_eq "should be ended by root" "137 yes" "${rc/124/137} $( (( SECONDS - start < 10 )) && echo yes)"
}
it_acts_as_an_owner_and_no_longer_than_its_limit

it_looks_in_every_directory_that_anybody_can_write_to() {
  # given the directories of a host, as an Ubuntu 26.04 has them
  # when the list of the shipped script is read
  # then all of them are in it
  assert_eq "should name them all" "/tmp /var/tmp /dev/shm /dev/mqueue /run/lock /run/screen /var/crash" \
    "$( ( export RUNNER_GUARD="${HOST_FILES}/runner-diskguard.sh"; . "${GITHUB_FILES}/gha-reset.sh"; echo "${SHARED_DIRS[*]}" ) )"
}
it_looks_in_every_directory_that_anybody_can_write_to

it_forgets_the_crashes_of_the_runner_alone() {
  # given core dumps as systemd names them: of the runner, of its container, of
  # another runner, and of one whose command looks like the runner's
  used_box; printf 'gha1:231072:65536\n' > "$BOX/subuid"
  local b=0123456789abcdef0123456789abcdef
  put "$BOX/cores/core.node.${NOBODY}.${b}.12.1700000000000000.zst"
  put "$BOX/cores/core.sh.231080.${b}.13.1700000000000000"
  put "$BOX/cores/core.node.70002.${b}.14.1700000000000000.zst"
  put "$BOX/cores/core.a.${NOBODY}.70002.${b}.15.1700000000000000.zst"

  # when the runner's go
  in_reset "$known "'forget_crashes' >/dev/null 2>&1

  # then the two others stay
  assert_eq "should go by the id that systemd wrote" "core.a.${NOBODY}.70002.${b}.15.1700000000000000.zst core.node.70002.${b}.14.1700000000000000.zst" \
    "$(ls "$BOX/cores" | sort | paste -sd' ')"
}
it_forgets_the_crashes_of_the_runner_alone

it_removes_memory_that_belongs_to_no_process() {
  # given System V objects of the runner, of its container, and of another,
  # in the columns of the kernel
  used_box; printf 'gha1:231072:65536\n' > "$BOX/subuid"
  {
    echo '       key      shmid perms                  size  cpid  lpid nattch   uid   gid  cuid  cgid      atime      dtime      ctime'
    echo "         0          5   600                  4096    10    10      0 ${NOBODY} 70001 ${NOBODY} 70001 0 0 0"
    echo '         0          6   600                  4096    11    11      0 70002 70002 70002 70002 0 0 0'
  } > "$BOX/ipc/shm"
  {
    echo '       key      msqid perms      cbytes       qnum lspid lrpid   uid   gid  cuid  cgid      stime      rtime      ctime'
    echo '         0          7   666           0          0     0     0 231080 231080 231080 231080 0 0 0'
  } > "$BOX/ipc/msg"
  {
    echo '       key      semid perms      nsems   uid   gid  cuid  cgid      otime      ctime'
    echo "         0          8   600          1 70002 70002 ${NOBODY} 70001 0 0"
  } > "$BOX/ipc/sem"

  # when they go
  in_reset "$known "'forget_ipc' >/dev/null 2>&1

  # then only the other's stays
  assert_eq "should remove all three kinds, by owner and by maker" "ipcrm -m 5 ipcrm -q 7 ipcrm -s 8" "$(paste -sd' ' "$BOX/state/ipc.log")"
}
it_removes_memory_that_belongs_to_no_process

it_removes_every_one_of_a_long_list() {
  # given seven segments of the runner in a row, with another's between them
  local n; used_box
  {
    echo 'key shmid perms size cpid lpid nattch uid gid cuid cgid'
    for n in 1 2 3 4; do echo "0 1${n} 600 4096 10 10 0 ${NOBODY} 70001 ${NOBODY} 70001"; done
    echo '0 20 600 4096 10 10 0 70002 70002 70002 70002'
    for n in 5 6 7; do echo "0 1${n} 600 4096 10 10 0 ${NOBODY} 70001 ${NOBODY} 70001"; done
  } > "$BOX/ipc/shm"

  # when they go, from a list that moves up under whoever reads it
  local rc=0; in_reset "$known "'forget_ipc' >/dev/null 2>&1 || rc=$?

  # then the other's is all that is left
  assert_eq "should leave none of them, and the other's" "0 20" "${rc} $(awk 'NR > 1 { print $2 }' "$BOX/ipc/shm" | paste -sd' ')"
}
it_removes_every_one_of_a_long_list

it_tells_a_segment_that_is_held_from_one_that_stays() {
  # given a segment that a process of somebody else has attached
  local out rc=0; used_box
  printf '%s\n' 'key shmid perms size cpid lpid nattch uid gid cuid cgid' \
    "0 5 600 4096 10 10 1 ${NOBODY} 70001 ${NOBODY} 70001" > "$BOX/ipc/shm"

  # when it goes
  out=$(in_reset "$known "'forget_ipc' 2>&1) || rc=$?

  # then the kernel removes it with that process, and the runner is not kept out
  assert_eq "should ask for it once, and go on" "0 ipcrm -m 5" "${rc} $(paste -sd' ' "$BOX/state/ipc.log")"
  assert_contains "should say that it is still there" "$out" "until the process that holds them ends: 5"

  # given one that nothing removes
  used_box; printf '#!/usr/bin/env bash\nexit 1\n' > "$BOX/bin/ipcrm"
  printf '%s\n' 'key semid perms nsems uid gid cuid cgid otime ctime' \
    "0 8 600 1 ${NOBODY} 70001 ${NOBODY} 70001 0 0" > "$BOX/ipc/sem"
  rc=0; out=$(in_reset "$known "'forget_ipc' 2>&1) || rc=$?
  assert_eq "should not hand that to the next organisation" "1" "$rc"
  assert_contains "should say what it is" "$out" "could not remove what gha1 left in System V sem"
}
it_tells_a_segment_that_is_held_from_one_that_stays

it_carries_nothing_over_but_seeds() {
  # given a path that the inventory keeps in every other reset, a seed that a job
  # has changed, and one whose source is gone
  used_box; put "$HOME1/.m2/settings.xml"; put "$HOME1/.m2/toolchains.xml"; echo 'from the host' > "$BOX/seed"
  printf 'RUNNER_HOME_KEEP=".m2/settings.xml .m2/toolchains.xml .gone"\nRUNNER_HOME_SEED=".m2/toolchains.xml %s .gone %s"\n' "$BOX/seed" "$BOX/not-there" >> "$BOX/host.env"

  # when the runner is reset for another organisation
  local out; out=$(reset_probe 2>&1)

  # then a job of the last one hands nothing on, and the seed is the host's
  assert_eq "should not keep it, and seed again" "no from the host" "$(exists "$HOME1/.m2/settings.xml") $(cat "$HOME1/.m2/toolchains.xml")"
  assert_contains "should say what it could not seed" "$out" "could not seed ~/.gone from $BOX/not-there"
  assert_eq "should go on without it" "second-org" "$(cat "$RECORD1")"
}
it_carries_nothing_over_but_seeds

echo
echo "when a runner is emptied"

if ! command -v jq >/dev/null; then echo "skip  gha-jitconfig: jq is not installed"; finish; fi

# start <n> [<status of the reset>|real] - gha-jitconfig, with a gha-reset that
# only records its call and, when it goes well, the registration, or the real one
start() {
  (
    . "${GITHUB_FILES}/gha-jitconfig.sh"
    ensure_root_dir() { mkdir -p "$1"; }
    chown() { :; }
    WELL="${2:-0}"
    run_reset() {
      if [[ "$WELL" == "real" ]]; then reset_probe; return; fi
      echo "reset $* for $(gh_registration_key)" >> "$BOX/state/order.log"
      (( WELL == 0 )) || return "$WELL"
      mkdir -p "${RECORD1%/*}"; gh_registration_key > "${RECORD1%/*}/gha$1"
    }
    curl() { echo "mint" >> "$BOX/state/order.log"; echo '{"encoded_jit_config":"fixture-jit-placeholder","runner":{"id":7}}'; }
    main "$1"
  ) > "$BOX/state/start.log" 2>&1
}
order() { paste -sd' ' "$BOX/state/order.log" 2>/dev/null; : > "$BOX/state/order.log"; }

it_empties_a_runner_once_and_before_it_registers() {
  # given a host without places, whose runner 1 has worked for the main organisation
  used_box; registrations "1 2" "3"

  # when it starts, then is given to the second organisation and starts twice,
  # then goes back
  local got
  start 1; got="$(order)|"
  registrations "2" "1 3"; start 1; got+="$(order)|"; start 1; got+="$(order)|"
  registrations "1 2" "3"; start 1; got+="$(order)"

  # then it is emptied exactly when the organisation changes, before the mint,
  # and a runner that does not move keeps its caches
  assert_eq "should empty it once for each move, before it registers" \
    "mint|reset 1 for second-org mint|mint|reset 1 for your-org mint" "$got"
}
it_empties_a_runner_once_and_before_it_registers

it_does_not_register_a_runner_that_could_not_be_emptied() {
  # given a runner given to another organisation, whose reset fails
  used_box; registrations "2" "1"

  # when it starts
  local rc=0; start 1 1 || rc=$?

  # then the start fails and GitHub is asked nothing
  assert_eq "should fail the start without a registration" "1 reset 1 for second-org" "${rc} $(order)"
}
it_does_not_register_a_runner_that_could_not_be_emptied

it_never_registers_a_runner_that_it_cannot_empty() {
  # given a runner that moved, on a host whose release somebody took out of the
  # cache, or whose gha-reset is gone
  local got="" rc=0 log
  used_box; rm -f "$BOX"/cache/actions-runner-*; : > "$BOX/state/order.log"

  # when it starts, with the real gha-reset
  start 1 real || rc=$?
  got="${rc} $(order)"; log=$(cat "$BOX/state/start.log")

  # then nothing is registered and nothing deleted, and the log says what to do
  assert_eq "should not register it" "1 " "$got"
  assert_eq "should delete nothing, and not forget whose it is" "yes yes your-org" \
    "$(exists "$HOME1/.npmrc") $(exists "$TREE1/run.sh") $(cat "$RECORD1")"
  assert_contains "should say what is missing" "$log" "no whole runner release in $BOX/cache: converge this host"
  assert_contains "should say what puts it back" "$log" "a converge puts back"

  # when there is no gha-reset at all
  rc=0; start 1 127 || rc=$?
  assert_eq "should not register it then either" "1 reset 1 for second-org" "${rc} $(order)"
}
it_never_registers_a_runner_that_it_cannot_empty

it_empties_a_runner_in_the_mounts_of_the_host() {
  # given the unit's own mounts, in which the home is one and cannot be renamed
  local got
  used_box
  printf '#!/bin/sh\necho "$@"\n' > "$BOX/bin/nsenter"; chmod 0755 "$BOX/bin/nsenter"

  # when gha-jitconfig has runner 1 emptied
  got=$( . "${GITHUB_FILES}/gha-jitconfig.sh"; run_reset 1 )

  # then that happens in the first process's
  assert_eq "should leave the mounts of the unit" "--target 1 --mount -- /usr/local/sbin/gha-reset 1" "$got"
}
it_empties_a_runner_in_the_mounts_of_the_host

it_empties_a_runner_nobody_knows_anything_about() {
  # given a runner without a record
  used_box; registrations "1 2" "3"; mkdir -p "$BOX/opt/actions-runner/3"

  # when runner 3 starts
  start 3

  # then it is emptied: on a host from before the record it may have moved
  assert_eq "should not trust a runner without a record" "reset 3 for second-org mint" "$(order)"
}
it_empties_a_runner_nobody_knows_anything_about

finish
