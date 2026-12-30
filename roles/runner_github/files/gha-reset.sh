#!/usr/bin/env bash
#
# gha-reset <n> - empties runner <n> before it registers at another
# registration than the one it last worked for, and records the new one: the one
# its files give it to now. It is no argument, because every job on the host
# could read it there (gh_address in vendor.sh).
# Called by gha-jitconfig, as root, in the unit's ExecStartPre: no job runs and
# no listener is up. Installed 0700 root by the runner_github role from
# roles/runner_github/files/gha-reset.sh.
#
# gha-reset <n> leftovers - deletes what earlier resets could not (the janitor).
#
# Two registrations are two organisations, and a job of the second must find
# nothing of the first. A job knows this script, may have opened its directories
# to every other runner, and those run jobs meanwhile. So nothing is cleaned
# where it is:
#   - The home and the tool cache are renamed, in one step, into a directory
#     that only root can enter, and new ones are made. A new directory has no
#     old mode, access list or open handle. The tree is the unit's
#     WorkingDirectory and may not be away: it is closed, its content moves the
#     same way, and it is opened again at the end.
#   - What moved is deleted there. A neighbour may still hold a program or a
#     directory in there open, so both are closed first (close_aside).
#   - Where somebody else can still exchange a name, root changes nothing: what
#     the runner left there goes with the rights of its owner (as_owner).
#   - Nothing that a job wrote is read or carried over, not even the paths that
#     runner_home_keep_extra keeps in every other reset. The Docker unit and the
#     seeds come from root's own copies.
# What this does not stop is in the README: a neighbour who helps on purpose.
#
# The record (gh_worked_for in vendor.sh) names nobody first, and the new
# registration last: a reset that a reboot or the unit's start timeout
# interrupts leaves a runner that belongs to nobody, and the next start begins
# again from the top. Any step that does not do its work ends it the same way,
# and the runner does not register.
#
# Looks first whether everything it needs is there, a whole runner release among
# it, and touches nothing when it is not. The runner stays down then, with all
# that it has, until a converge puts back what is missing.
set -euo pipefail

# The disk guard knows what a runner owns, and brings lib.sh with it.
# shellcheck source=../../runner_host/files/runner-diskguard.sh
. "${RUNNER_GUARD:-/usr/local/sbin/gha-diskguard}" \
  || { echo "${0##*/}: no disk guard at ${RUNNER_GUARD:-/usr/local/sbin/gha-diskguard}: converge this host" >&2; exit 1; }

# Every directory of the host where any user may write, and /var/lib/systemd/
# coredump, where systemd writes what it kept of a user's crashed process.
SHARED_DIRS=(/tmp /var/tmp /dev/shm /dev/mqueue /run/lock /run/screen /var/crash)
COREDUMPS=/var/lib/systemd/coredump
SPOOL=/var/spool/cron
MAIL=/var/mail
SYSVIPC=/proc/sysvipc
JOURNALS=(/var/log/journal /run/log/journal)
SUBUID=/etc/subuid
RELEASES=/var/cache
PROC=/proc
MOUNTINFO=/proc/self/mountinfo
DOCKER_WAIT=120
# Seconds for deleting what was put aside. A neighbour that holds a directory in
# there open can fill it as fast as rm empties it; the janitor deletes the rest.
DELETE_LIMIT=300
# Seconds for one walk with the rights of a file's owner. A program that runs as
# that owner may stop the walk (SIGSTOP), and root ends it then.
OWNER_LIMIT=120
# A neighbour may be faster than one look, but not this often in a row.
TRIES=100

# is_own_id <uid> - the runner's, or one of its containers'
is_own_id() { (( $1 == RUID || (FIRST_SUB > 0 && $1 >= FIRST_SUB && $1 <= LAST_SUB) )); }

# own_processes -> PIDS, every process that has one of the runner's ids as any of
# its four: the real, the effective, the saved or the file system's. pgrep knows
# two of them, and no container's.
own_processes() {
  local f line i
  local -a lines=() ids=()
  PIDS=()
  for f in "$PROC"/[1-9]*/status; do
    { mapfile -t lines < "$f"; } 2>/dev/null || continue
    for line in ${lines[@]+"${lines[@]}"}; do
      case "$line" in
        State:*Z*) break ;;   # over, but for its parent
        Uid:*)
          read -ra ids <<<"${line#Uid:}"
          for i in "${ids[@]}"; do
            if is_own_id "$i"; then f="${f%/status}"; PIDS+=("${f##*/}"); break; fi
          done
          break ;;
      esac
    done
  done
}

# end_processes -> 0 when none is left
end_processes() {
  local i
  for (( i = 0; i < 15; i++ )); do
    own_processes
    (( ${#PIDS[@]} > 0 )) || return 0
    kill -KILL "${PIDS[@]}" 2>/dev/null || true
    sleep 1
  done
  return 1
}

# stop_everything - the user manager, with the Docker daemon and every
# container and service under it, and then whatever else runs as this user.
# A process that is still there is no reason to stop yet: a neighbour may start a
# setuid program of this runner's again and again, until its file is gone.
stop_everything() {
  # A crontab, or a job of at, would start something again a minute later.
  find "$SPOOL" -xdev -type f \( -user "$RUID" -o -path "*/crontabs/$(runner_user "$N")" \) -delete 2>/dev/null || true
  # With its runtime directory, a tmpfs that jobs write to as well.
  systemctl stop "user@${RUID}.service" "user-runtime-dir@${RUID}.service" || true
  end_processes || true
}

# is_roots <dir> - may nobody but root exchange a name in it, or on the way to it?
# When somebody may, OPEN says where.
is_roots() {
  local d mode uid
  OPEN="$1"
  d=$(realpath -e -- "$1") || return 1
  while :; do
    uid=$(stat -c %u -- "$d")
    mode=$(stat -c %a -- "$d")
    OPEN="${d} (owner ${uid}, mode ${mode})"
    [[ "$uid" == "0" ]] && (( (8#$mode & 8#022) == 0 )) || return 1
    [[ "$d" != "/" ]] || return 0
    d="${d%/*}"; d="${d:-/}"
  done
}

# is_mounted_on <dir> - is a file system mounted on exactly that directory?
is_mounted_on() {
  local line
  local -a lines=() f=()
  mapfile -t lines < "$MOUNTINFO"
  for line in "${lines[@]}"; do
    read -ra f <<<"$line"
    if [[ "${f[4]:-}" == "$1" ]]; then return 0; fi
  done
  return 1
}

# user_of_mount <"type source options"> -> the user who made a FUSE mount; 1 for
# any other mount, which only root can have made
user_of_mount() {
  [[ "$1" == fuse* && ",${1##* }," =~ ,user_id=([1-9][0-9]*), ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# operators_mount <dir> -> the first mount on that directory, or anywhere in it,
# that no user made; 1 when there is none. It would come back with the next
# reboot, and bring back what the last organisation left on it.
operators_mount() {
  local line
  local -a lines=() f=()
  mapfile -t lines < "$MOUNTINFO"
  for line in "${lines[@]}"; do
    read -ra f <<<"$line"
    if [[ "${f[4]:-}/" == "$1"/* ]] && ! user_of_mount "${line#* - }" >/dev/null; then
      printf '%s\n' "${f[4]}"
      return 0
    fi
  done
  return 1
}

# end_own_mounts - every FUSE mount of the runner's user, wherever it is: it
# would hide what is under it. As that user, so it ends nobody else's.
end_own_mounts() {
  local line u p i
  local -a lines=() f=()
  command -v fusermount3 >/dev/null || return 0
  mapfile -t lines < "$MOUNTINFO"
  # The last one first: it may be inside of another.
  for (( i = ${#lines[@]} - 1; i >= 0; i-- )); do
    line="${lines[$i]}"
    u=$(user_of_mount "${line#* - }") || continue
    [[ "$u" == "$RUID" ]] || continue
    read -ra f <<<"$line"
    printf -v p '%b' "${f[4]//\\/\\0}"   # a blank in a name is \040 there
    as_owner "$RUID" fusermount3 -u -z -- "$p" 2>/dev/null || true
  done
}

# close_dir <dir> - from here on only root can enter it, not even a process that
# has it open, and nothing is mounted on it. Its parent is root's (is_roots), so
# the name means the same directory all the time.
close_dir() {
  local i
  for (( i = 0; i < TRIES; i++ )); do
    while is_mounted_on "$1"; do umount -l -- "$1" || break; done
    # The access list hides behind the mode, and shows again when it goes.
    if chmod 0700 -- "$1" && chown root:root -- "$1" && setfacl -b -- "$1" && chmod 0700 -- "$1" \
       && ! is_mounted_on "$1"; then
      return 0
    fi
  done 2>/dev/null
  die "could not close $1"
}

# aside_of <dir> -> where the content of a home, a tool cache or a tree goes:
# beside it, so on the same file system, and root's. retire_instance.yaml and
# wipe.yaml know the name too.
aside_of() { printf '%s/.%s.emptied\n' "${1%/*}" "${1##*/}"; }

# new_aside <dir> -> a new directory in there
new_aside() {
  local a; a=$(aside_of "$1")
  install -d -m 0700 -- "$a"
  mktemp -d "${a}/XXXXXX"
}

# put_aside <dir> - the whole directory, in one step. Not there is a reset that
# stopped before it made the new one.
put_aside() {
  local t
  [[ -e "$1" || -L "$1" ]] || return 0
  [[ -L "$1" || ! -d "$1" ]] || close_dir "$1"
  t=$(new_aside "$1")
  mv -T -- "$1" "${t}/old"
}

# put_tree_aside - all that is in the runner's tree. The directory itself is
# never away: it is the unit's WorkingDirectory, without which systemd runs not
# even the ExecStartPre that would come back here. It stays closed until
# new_tree has filled it, which stops nothing: that step runs as root.
put_tree_aside() {
  local t i e
  local -a rest=()
  # Only root can have taken it away.
  if [[ ! -d "$R" || -L "$R" ]]; then rm -f -- "$R"; install -d -m 0700 -- "$R"; fi
  close_dir "$R"
  t=$(new_aside "$R")
  for (( i = 0; i < 5; i++ )); do
    find "$R" -mindepth 1 -maxdepth 1 -exec mv -t "$t" -- {} + 2>/dev/null || true
    mapfile -d '' -t rest < <(find "$R" -mindepth 1 -maxdepth 1 -print0)
    (( ${#rest[@]} > 0 )) || return 0
    # A mount point has no other name while it is one.
    for e in "${rest[@]}"; do umount -l -- "$e" 2>/dev/null || true; done
  done
  die "could not empty ${R}"
}

# find_aside -> ASIDE, whatever this or an earlier reset put aside. Where everybody
# writes, anybody can make a directory of that name: root's alone are taken.
find_aside() {
  local d e
  ASIDE=()
  for d in "$H" "$TC" "$R"; do
    for e in "$(aside_of "$d")"/*; do if [[ -d "$e" ]]; then ASIDE+=("$e"); fi; done
  done
  for d in "${SHARED_DIRS[@]}"; do
    for e in "$d/.$(runner_user "$N").emptied."*; do
      if [[ -d "$e" && ! -L "$e" && -O "$e" ]]; then ASIDE+=("$e"); fi
    done
  done
}

# close_aside - nobody can enter what lies aside, but a neighbour may hold a
# program in there open, and start it that way: it would run as this runner for
# the next organisation too. Without a mode it does not start. A directory held
# open is closed the same way, because its mode is asked at each use: nobody can
# fill it any more while it is deleted.
# In such a directory a neighbour can put a link in the place of a file, so its
# owner does this and not root.
close_aside() {
  local i u left
  local -a uids=()
  find_aside
  (( ${#ASIDE[@]} > 0 )) || return 0
  for (( i = 0; i < 5; i++ )); do
    mapfile -t uids < <(find "${ASIDE[@]}" -xdev -mindepth 1 "${WHOSE[@]}" \
      \( -type f -perm /6000 -o -type d -perm /022 \) -printf '%U\n' 2>/dev/null | sort -u)
    (( ${#uids[@]} > 0 )) || return 0
    for u in "${uids[@]}"; do
      as_owner "$u" find "${ASIDE[@]}" -xdev -mindepth 1 -uid "$u" \
        \( -type f -perm /6000 -execdir chmod 0 {} + -o -type d -perm /022 -execdir chmod 0700 {} + \) 2>/dev/null || true
    done
    # One that runs already may have made another meanwhile: hence the next look.
    end_processes || true
  done
  left=$(find "${ASIDE[@]}" -xdev "${WHOSE[@]}" -type f -perm /6000 -print -quit 2>/dev/null) || true
  [[ -z "$left" ]] || die "a program that runs as $(runner_user "$N") cannot be closed: $(printf '%q' "$left")"
}

# delete_aside - rm walks by open directories and follows no link. What does not
# go, a mount or a directory that a neighbour keeps filling, is out of everybody's
# reach, and keeps nobody waiting.
delete_aside() {
  local e size
  find_aside
  (( ${#ASIDE[@]} > 0 )) || return 0
  timeout "$DELETE_LIMIT" rm -rf --one-file-system -- "${ASIDE[@]}" 2>/dev/null || true
  find_aside
  for e in ${ASIDE[@]+"${ASIDE[@]}"}; do
    size=$(timeout 60 du -sxh -- "$e" 2>/dev/null | cut -f1) || true
    log "not deleted yet, closed to everybody, and tried again every day: ${e} (${size:-size unknown})"
  done
}

# new_dir <dir> <mode> - a new home or tool cache, as users.yaml makes them
new_dir() {
  local u; u=$(runner_user "$N")
  install -d -m 0700 -- "$1"
  chown "${u}:${u}" -- "$1"
  chmod "$2" -- "$1"
}

# seed_home - runner_home_seed again, from its sources, by the code a converge uses
seed_home() {
  local i
  local -a seeds=()
  read -ra seeds <<<"$RUNNER_HOME_SEED"
  for (( i = 0; i + 1 < ${#seeds[@]}; i += 2 )); do
    seed_path "${seeds[i+1]}" "${H}/${seeds[i]}" "$(runner_user "$N")" "$H" 2>/dev/null \
      || log "could not seed ~/${seeds[i]} from ${seeds[i+1]}"
  done
}

# find_release -> RELEASE, the runner release a converge keeps in the cache:
# root's. Two are a converge half way through a new one: the newer, unless it
# is the one that did not arrive whole. 1 when there is none.
find_release() {
  local f
  local -a found=()
  RELEASE=""
  for f in "$RELEASES"/actions-runner-*.tar.gz; do
    if [[ -f "$f" && ! -L "$f" ]]; then found+=("$f"); fi
  done
  (( ${#found[@]} > 0 )) || return 1
  while IFS= read -r f; do
    if tar -tzf "$f" >/dev/null 2>&1; then RELEASE="$f"; return 0; fi
  done < <(printf '%s\n' "${found[@]}" | sort -rV)
  return 1
}

# new_tree - the runner's tree as a converge installs it. One that this leaves
# half full is no danger, because the record is written last.
#
# The staging directory and the tree stay root's and closed until root has
# nothing more to do in them, and only what lies in there changes its owner:
# `chown -R` on the directory itself gives it away first with uutils (Ubuntu
# 26.04) and last with GNU (24.04), and a program that still runs as the runner
# would then put links in the way of all that root does after it.
new_tree() {
  local u version
  u=$(runner_user "$N")
  version="${RELEASE##*/actions-runner-}"; version="${version%.tar.gz}"
  rm -rf -- "$STAGING"
  install -d -m 0700 -- "$STAGING"
  tar -xzf "$RELEASE" -C "$STAGING" --no-same-owner --no-overwrite-dir
  printf '%s\n' "DOCKER_HOST=unix:///run/user/${RUID}/docker.sock" \
    "XDG_RUNTIME_DIR=/run/user/${RUID}" 'DOCKER_BUILDKIT=1' > "${STAGING}/.env"
  chmod 0600 "${STAGING}/.env"
  printf '%s\n' "$version" > "${STAGING}/.runner-version"
  chmod 0644 "${STAGING}/.runner-version"
  # That one stays root's, as a converge makes it: no job writes another version.
  find "$STAGING" -mindepth 1 -maxdepth 1 ! -name .runner-version -exec chown -R -h "${u}:${u}" -- {} +
  find "$STAGING" -mindepth 1 -maxdepth 1 -exec mv -t "$R" -- {} +
  rmdir -- "$STAGING"
  chown "${u}:${u}" -- "$R"
  chmod 0750 -- "$R"
}

# A user may read its own journal, and the last organisation's image and
# container names are in it. journald looks only every few seconds whether its
# file is still there, and what it writes until then is lost with the old one:
# the first lines of the new runner. So it is told to open new files.
forget_journal() {
  local d
  for d in "${JOURNALS[@]}"; do
    [[ -d "$d" ]] || continue
    find "$d" -xdev -type f \( -name "user-${RUID}.journal*" -o -name "user-${RUID}@*.journal*" \) -delete 2>/dev/null || true
  done
  timeout 30 journalctl --rotate >/dev/null 2>&1 || true
}

# load_ids -> FIRST_SUB and LAST_SUB, the subordinate ids of the runner's user,
# which own what its containers wrote; both 0 when it has none. And WHOSE, the
# same as a question to find: numbers, because a subordinate id has no name.
load_ids() {
  local name first count
  FIRST_SUB=0; LAST_SUB=0; WHOSE=(-uid "$RUID")
  while IFS=: read -r name first count; do
    if [[ "$name" == "$(runner_user "$N")" && "$first" =~ ^[1-9][0-9]*$ && "$count" =~ ^[1-9][0-9]*$ ]]; then
      FIRST_SUB="$first"; LAST_SUB=$(( first + count - 1 ))
      WHOSE=(\( -uid "$RUID" -o -uid "+$(( FIRST_SUB - 1 ))" -uid "-$(( LAST_SUB + 1 ))" \))
      return 0
    fi
  done 2>/dev/null < "$SUBUID" || true
}

# as_owner <uid> <command>... - with that id and one capability: to pass every
# directory. The kernel then lets it change the mode of its own files and of
# nobody else's, whatever a neighbour puts in its way between two steps. Root
# would change whatever it finds there.
as_owner() {
  local u="$1"; shift
  timeout -s KILL "$OWNER_LIMIT" setpriv --reuid="$u" --regid="$u" --clear-groups \
    --inh-caps=-all,+dac_override --ambient-caps=-all,+dac_override -- "$@"
}

# empty_shared - what the runner and its containers left where everybody writes.
#
# At the top of a shared directory that is sticky and root's, only the owner of an
# entry can exchange it: it moves aside as a whole, whoever owns what is in it.
#
# Deeper, in a directory of somebody else's, its owner closes each file and then
# deletes it. Mode 0 takes setuid away and shuts the file through every other
# name it has. What cannot be deleted is an empty shell, or a directory with
# somebody else's file in it, and no reason to keep the runner out. But a setuid
# program is: whoever runs it becomes this runner.
empty_shared() {
  local d t u i left
  local -a dirs=() skip=() uids=() rest=()
  for d in "${SHARED_DIRS[@]}"; do
    [[ -d "$d" && ! -L "$d" ]] || continue
    dirs+=("$d")
    [[ -k "$d" && -O "$d" ]] || continue
    # /dev/mqueue holds no directories: there it is all "deeper".
    t=$(mktemp -d "${d}/.$(runner_user "$N").emptied.XXXXXX" 2>/dev/null) || continue
    find "$d" -xdev -mindepth 1 -maxdepth 1 "${WHOSE[@]}" -exec mv -t "$t" -- {} + 2>/dev/null || true
  done
  (( ${#dirs[@]} > 0 )) || return 0
  find_aside
  for t in ${ASIDE[@]+"${ASIDE[@]}"}; do skip+=(! -path "${t}/*"); done

  for (( i = 0; i < 5; i++ )); do
    mapfile -t uids < <(find "${dirs[@]}" -xdev -mindepth 1 "${WHOSE[@]}" "${skip[@]}" -printf '%U\n' 2>/dev/null | sort -u)
    (( ${#uids[@]} > 0 )) || return 0
    for u in "${uids[@]}"; do
      as_owner "$u" find "${dirs[@]}" -xdev -mindepth 1 -uid "$u" ! -type l "${skip[@]}" -execdir chmod 0 {} + 2>/dev/null || true
      as_owner "$u" find "${dirs[@]}" -xdev -depth -mindepth 1 -uid "$u" "${skip[@]}" -delete 2>/dev/null || true
    done
  done
  left=$(find "${dirs[@]}" -xdev -mindepth 1 "${WHOSE[@]}" "${skip[@]}" -type f -perm /6000 -print -quit 2>/dev/null | tr '\n' '?') || true
  [[ -z "$left" ]] || die "a program that runs as $(runner_user "$N") for everybody does not go: ${left}"
  mapfile -d '' -t rest < <(find "${dirs[@]}" -xdev -mindepth 1 "${WHOSE[@]}" "${skip[@]}" -print0 2>/dev/null)
  for t in ${rest[@]+"${rest[@]}"}; do
    log "left, closed, in a directory of somebody else's: $(printf '%q' "$t")"
  done
}

# forget_crashes - systemd's core dumps are root's, and an access list lets the
# user read its own: whose they are is in the name,
# core.<command>.<uid>.<boot>.<pid>.<time>, whose command a job chose. Those of
# apport are the user's own, in /var/crash.
forget_crashes() {
  local f
  local -a all=()
  [[ -d "$COREDUMPS" ]] || return 0
  mapfile -d '' -t all < <(find "$COREDUMPS" -xdev -mindepth 1 -maxdepth 1 -name 'core.*' -print0)
  for f in ${all[@]+"${all[@]}"}; do
    [[ "${f##*/}" =~ \.(0|[1-9][0-9]{0,9})\.[0-9a-f]{32}\.[0-9]+\.[0-9]+(\.[a-z0-9]+)?$ ]] || continue
    if is_own_id "${BASH_REMATCH[1]}"; then rm -f -- "$f"; fi
  done
}

# forget_ipc - System V shared memory, queues and semaphores belong to no
# process and stay after the last one. The kernel's own list, whose columns the
# first line names. Read whole before the first one goes, because all after a
# row that goes move up, and read again, until none is left that can go: a
# segment that is marked (01000 in perms) is gone for everybody but the process
# of somebody else that still holds it, and with that process for good.
forget_ipc() {
  local kind file flag id line i try
  local -a lines=() col=() row=() mine=() held=()
  for kind in shm:m:shmid msg:q:msqid sem:s:semid; do
    IFS=: read -r file flag id <<<"$kind"
    [[ -r "${SYSVIPC}/${file}" ]] || continue
    for (( try = 0; ; try++ )); do
      mapfile -t lines < "${SYSVIPC}/${file}"
      read -ra col <<<"${lines[0]:-}"
      mine=(); held=()
      for line in "${lines[@]:1}"; do
        read -ra row <<<"$line"
        local -A of=()
        for i in "${!col[@]}"; do of[${col[$i]}]="${row[$i]:-}"; done
        [[ "${of[$id]:-}" =~ ^[0-9]+$ && "${of[uid]:-}" =~ ^[0-9]+$ && "${of[cuid]:-}" =~ ^[0-9]+$ \
           && "${of[perms]:-}" =~ ^[0-7]+$ ]] || continue
        is_own_id "${of[uid]}" || is_own_id "${of[cuid]}" || continue
        if (( 8#${of[perms]} & 8#1000 )); then held+=("${of[$id]}"); else mine+=("${of[$id]}"); fi
      done
      (( ${#mine[@]} > 0 )) || break
      (( try < 5 )) || die "could not remove what $(runner_user "$N") left in System V ${file}: ${mine[*]}"
      for i in "${mine[@]}"; do ipcrm "-${flag}" "$i" || true; done
    done
    if (( ${#held[@]} > 0 )); then
      log "System V ${file} of $(runner_user "$N") that stay until the process that holds them ends: ${held[*]}"
    fi
  done
}

# start_again - the user manager and its Docker daemon, from the unit as it was
# installed, now that nothing else a job left in the home can start with them
start_again() {
  local i
  put_unit_back || true
  systemctl start "user@${RUID}.service"
  for (( i = 0; i < DOCKER_WAIT; i++ )); do
    if as_runner "$N" timeout 10 docker version >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  die "the rootless Docker of $(runner_user "$N") did not come back - see: journalctl -u user@${RUID}.service"
}

main() {
  local n="${1:-}" d m reg key record
  [[ "$n" =~ ^[1-9][0-9]*$ && "${2:-}" =~ ^(leftovers)?$ ]] || die "usage: ${0##*/} <runner-number> [leftovers]"
  # Out of the tree, whose content is about to go.
  cd /
  load_host_env || die "cannot read this host's configuration: converge this host"
  load_vendor
  # Not guard_init, which knows no runner without a home: a reset may have
  # stopped just there.
  N="$n"
  RUID=$(runner_uid "$n") || die "runner ${n} is not on this host"
  H=$(runner_home "$n"); TC=$(runner_toolcache "$n"); R=$(runner_dir "$n")
  STAGING="${RUNNER_BASE}/.${N}.staging"
  if [[ -n "${2:-}" ]]; then
    delete_aside
    return 0
  fi

  has_hook gh_forget_worked_for || die "no GitHub hooks beside lib.sh (vendor.sh), or older ones: converge this host"
  has_hook seed_path || die "the shared library is older than this script: converge this host"
  has_hook put_unit_back || die "the disk guard is older than this script: converge this host"
  command -v setfacl >/dev/null || die "setfacl (package acl) is missing: converge this host"
  [[ -s "$(unit_reference)" ]] || die "no copy of the rootless Docker unit at $(unit_reference): converge this host"
  find_release || die "no whole runner release in ${RELEASES}: converge this host"
  for d in "$H" "$TC" "$R"; do
    is_roots "${d%/*}" || die "${OPEN} can be changed by others than root: give it to root and run chmod go-w on it, then start the runner again"
    if m=$(operators_mount "$d"); then
      die "${m} is a file system of its own, which cannot be put aside: empty it and unmount it for good, then start the runner again"
    fi
  done
  load_ids
  if ! reg=$(gh_registration_of "$n") || ! gh_load "$reg"; then
    die "runner ${n} is given to no complete registration: converge this host"
  fi
  key=$(gh_registration_key)
  [[ "$key" =~ ^[a-z0-9][a-z0-9._+-]*$ ]] || die "runner ${n}'s registration names no organisation"
  record=$(gh_worked_for_file "$n")
  gh_forget_worked_for "$n"

  stop_everything
  end_own_mounts
  put_aside "$H"
  put_aside "$TC"
  put_tree_aside
  forget_journal
  rm -f -- "${MAIL}/$(runner_user "$N")"
  forget_crashes
  forget_ipc
  # Both close files with the rights of their owner, and a neighbour can lead a
  # chmod to any other file of that owner. So the new home, tool cache and tree,
  # which are that owner's too, must not exist before the two are done.
  empty_shared
  close_aside
  # None of its programs starts any more, so nobody can bring one back.
  end_processes || die "processes of $(runner_user "$N") do not end"
  delete_aside

  new_dir "$H" 0750
  new_dir "$TC" 0700
  seed_home
  new_tree
  start_again

  # On the disk before the record is: after a power cut the record must not
  # vouch for a deletion that was lost.
  sync
  (umask 077; printf '%s\n' "$key" > "${record}.new")
  mv -f "${record}.new" "$record"
  log "emptied: it works for ${key} now"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
