# shellcheck shell=bash
#
# vendor.sh (GitHub Actions) - the hooks <sbin>-admin and the janitor call on
# a GitHub box, and the registration lookup gha-jitconfig and gha-jitreap
# share. Installed by the runner_github role at
# /usr/local/lib/runner-hardening/vendor.sh (0644 root), beside lib.sh, and
# sourced by lib.sh's load_vendor after host.env is loaded. Sourcing it defines
# functions and empty globals, nothing else; each hook reads
# ${RUNNER_CONFIG_DIR}/env (the installer's exact keys), the registrations
# beside it and their admin PATs itself, when it is called.
#
#   vendor_verify             does GitHub see these runners, all online, at
#                             every registration?
#   vendor_diagnose [<n>]     with <n>: that runner's wrapper and registration;
#                             without: the registrations, the runner binary and
#                             how to start one by hand
#   vendor_reap               delete the offline registrations this host leaked
#   vendor_janitor [<n>...]   daily: each admin PAT's health, leaked registrations;
#                             <n>... are the runners the janitor found down
#   vendor_registered <n>     always true: see below

GH_API="https://api.github.com"
# The ephemeral wrapper, root-owned and outside every tree a job can write.
GH_WRAPPER="/usr/local/libexec/runner-hardening/gha-run-ephemeral"
GH_RESET="/usr/local/sbin/gha-reset"
GH_PLACES="/usr/local/sbin/gha-places"
GH_JITREAP="/usr/local/sbin/gha-jitreap"

# gh_api sets these, and is deliberately NOT used inside a command
# substitution: that would run it in a subshell and the globals would be lost.
GH_CODE=""; GH_BODY=""; GH_PAT_EXPIRY=""
GHA_PAT=""; GHA_PAT_FILE=""; GHA_WHERE=""
GH_RUNNERS="[]"; GH_RUNNERS_PATH=""
# The most one request may take. An API that stops answering for one
# organisation must not hold up whatever waits for the answer.
GH_TIMEOUT=60

# ===========================================================================
# REGISTRATIONS
#
# GitHub lets an organisation-level runner serve one organisation only, so a
# company with two organisations that share the hosts gives some runners of a
# host to the second one (runner_github_more_registrations). Every runner no
# entry names registers where /etc/github-runner/env says, as it always has:
# that file and /etc/github-runner/pat stay byte for byte the installer's, so
# a rollback still reads them. Each further registration is a pair in the
# root-only registrations/ directory beside them: <name>.env, holding the
# place, group, labels and GHA_RUNNERS (the runner numbers given to it), and
# <name>.pat, that organisation's own admin PAT. Beside the pairs, main holds
# the GHA_RUNNERS the main registration keeps.
#
# Every lookup fails closed. With further registrations, a runner registers at
# the main one only when main names it: a missing or half-changed <name>.env
# leaves its runners at no registration, an error, rather than quietly handing
# them, with the main PAT and labels, to the other organisation.
#
# A PAT never goes to the wrong organisation: a registration without its own
# PAT file is an error that names it, never a reason to try the main PAT.
# ===========================================================================

gh_registrations_dir() { printf '%s/registrations\n' "${RUNNER_CONFIG_DIR}"; }

# gh_registrations -> the name of every further registration, one a line
gh_registrations() {
  local f
  for f in "$(gh_registrations_dir)"/*.env; do
    [[ -f "$f" ]] || continue
    f="${f##*/}"
    printf '%s\n' "${f%.env}"
  done
}

# gh_runners_in <file> -> the runner numbers on its GHA_RUNNERS line, read
# without sourcing the file. By the shell alone: the file's name holds the
# organisation's, and a process given it would show it to every job (gh_address).
gh_runners_in() {
  local line
  { while IFS= read -r line; do
      if [[ "$line" =~ ^GHA_RUNNERS=\"([0-9\ ]*)\"$ ]]; then printf '%s\n' "${BASH_REMATCH[1]}"; fi
    done < "$1"; } 2>/dev/null || true
}

# gh_registration_runners <name> -> the runner numbers <name> is given
gh_registration_runners() { gh_runners_in "$(gh_registrations_dir)/${1}.env"; }

# gh_main_has <n> - may runner <n>, which no further registration names,
# register at the main one? Always without further registrations, which is
# when there is no main file.
gh_main_has() {
  local f; f="$(gh_registrations_dir)/main"
  [[ -e "$f" ]] || return 0
  [[ " $(gh_runners_in "$f") " == *" ${1} "* ]]
}

# gh_registration_of <n> -> the further registration runner <n> is given to;
# nothing for the main one; 1 when it is given to none, the main one included
gh_registration_of() {
  local n="$1" name
  while IFS= read -r name; do
    if [[ " $(gh_registration_runners "$name") " == *" ${n} "* ]]; then
      printf '%s\n' "$name"
      return 0
    fi
  done < <(gh_registrations)
  gh_main_has "$n"
}

# gh_runners_of [<name>] -> the runners of this host that register at <name>,
# or, without it, at the main registration
gh_runners_of() {
  local name="${1:-}" n taken=" " r out=""
  if [[ -n "$name" ]]; then
    for n in $(gh_registration_runners "$name"); do
      (( n <= ${RUNNER_COUNT:-0} )) && out+="${n} "
    done
  else
    while IFS= read -r r; do taken+="$(gh_registration_runners "$r") "; done < <(gh_registrations)
    for n in $(seq 1 "${RUNNER_COUNT:-0}"); do
      if [[ "$taken" != *" ${n} "* ]] && gh_main_has "$n"; then out+="${n} "; fi
    done
  fi
  printf '%s\n' "${out% }"
}

# gh_load [<name>] -> the GHA_* answers of the main registration, or of the
# further registration <name>: the main env first, for what the whole host
# shares (its runner name prefix, its heavy runners), then <name>'s place,
# group and labels over it. GHA_PAT_FILE is the PAT that registration's
# runners use and GHA_PAT what it holds, empty when there is none; GHA_WHERE
# names the registration in messages. 1 when this box stores no GitHub
# configuration, or none for <name>.
# The env file keeps the installer's exact keys, RUNNER_BASE among them, so a
# rollback to the installer still finds what it wrote. host.env is where the
# paths come from, so its RUNNER_BASE is the one kept.
gh_load() {
  local name="${1:-}" base="${RUNNER_BASE:-}"
  GHA_PAT=""; GHA_PAT_FILE="${RUNNER_CONFIG_DIR}/pat"
  # Only a further registration's env sets it: cleared, so loading the main one
  # after another never leaves that one's runners behind.
  # shellcheck disable=SC2034
  GHA_RUNNERS=""
  [[ -r "${RUNNER_CONFIG_DIR}/env" ]] || return 1
  # shellcheck source=/dev/null
  . "${RUNNER_CONFIG_DIR}/env" || return 1
  RUNNER_BASE="$base"
  if [[ -n "$name" ]]; then
    [[ -r "$(gh_registrations_dir)/${name}.env" ]] || return 1
    # Cleared first: a key <name>'s file lacks must be an error, never the main
    # organisation's answer beside <name>'s PAT.
    GHA_SCOPE=""; GHA_ORG=""; GHA_REPO=""; GHA_GROUP_ID=""; GHA_LABELS=""
    # shellcheck source=/dev/null
    . "$(gh_registrations_dir)/${name}.env" || return 1
    [[ -n "$GHA_SCOPE" && -n "$GHA_ORG" && -n "$GHA_GROUP_ID" && -n "$GHA_LABELS" ]] || return 1
    [[ "$GHA_SCOPE" != "repo" || -n "$GHA_REPO" ]] || return 1
    GHA_PAT_FILE="$(gh_registrations_dir)/${name}.pat"
  fi
  GHA_WHERE="${GHA_ORG:-}"
  if [[ "${GHA_SCOPE:-}" == "repo" ]]; then GHA_WHERE+="/${GHA_REPO:-}"; fi
  if [[ -s "$GHA_PAT_FILE" ]]; then GHA_PAT="$(< "$GHA_PAT_FILE")"; fi
  return 0
}

# gh_each_registration -> "" for the main registration, then each further one
gh_each_registration() { printf '\n'; gh_registrations; }

# gh_registration_key -> what names the loaded registration in a runner's
# record: its organisation, or <owner>+<repo>, lower-cased, because GitHub's
# names are not case-sensitive. The spelling of a further registration's file.
gh_registration_key() {
  local key="${GHA_ORG:-}"
  if [[ "${GHA_SCOPE:-}" == "repo" ]]; then key+="+${GHA_REPO:-}"; fi
  printf '%s\n' "${key,,}"
}

# gh_worked_for <n> -> the registration runner n's home, tool cache, tree and
# Docker belong to; nothing when that is not known. Root-owned, and kept across
# reboots: gha-jitconfig registers a runner only where this record says, and
# gha-reset, which empties all of it, is what changes the record.
gh_worked_for_file() { printf '%s/registered/%s\n' "$(state_dir)" "$(runner_user "$1")"; }
gh_worked_for() { cat "$(gh_worked_for_file "$1")" 2>/dev/null || true; }

# gh_forget_worked_for <n> - from now on the runner belongs to nobody, and is
# emptied before it registers anywhere. A record that says so, and not a missing
# one: a converge fills those in for the runners the main registration has
# (worked_for.yaml), which is right only on a host from before the record.
gh_forget_worked_for() {
  local f; f=$(gh_worked_for_file "$1")
  ensure_root_dir "${f%/*}" 0700
  (umask 077; printf -- '-\n' > "${f}.new") && mv -f "${f}.new" "$f"
}

gh_runners_path() {
  if [[ "${GHA_SCOPE:-}" == "org" ]]; then
    printf '/orgs/%s/actions/runners\n' "${GHA_ORG:-}"
  else
    printf '/repos/%s/%s/actions/runners\n' "${GHA_ORG:-}" "${GHA_REPO:-}"
  fi
}

# gh_address <file> <path> - writes the address of a request where curl reads
# it with --config. Never a curl ARGUMENT: a job reads the command line of every
# process on the box from a container with the host's pids, whatever its unit
# hides, and the path names an organisation that may not be the job's. 1, and
# nothing in the file, when the path is not one of this box's requests: a
# request without an address must be an error, not a request to somewhere else.
gh_address() {
  local names='[A-Za-z0-9._-]+'
  : > "$1" || return 1
  [[ "$2" =~ ^/(orgs/${names}|repos/${names}/${names})/actions/runners(/[a-z0-9-]+(/labels)?)?(\?[a-z0-9_=\&]+)?$ ]] || return 1
  printf 'url = "%s%s"\n' "$GH_API" "$2" > "$1"
}

# gh_api METHOD PATH [BODY] -> GH_CODE, GH_BODY, GH_PAT_EXPIRY
gh_api() {
  local m="$1" p="$2" body="${3:-}" tmp hdr auth address
  GH_CODE="000"; GH_BODY=""; GH_PAT_EXPIRY=""
  tmp=$(mktemp); hdr=$(mktemp); auth=$(mktemp); address=$(mktemp)
  if ! gh_address "$address" "$p"; then
    err "no address for a request to GitHub: check the scope, organisation and repository in ${RUNNER_CONFIG_DIR}"
    rm -f "$tmp" "$hdr" "$auth" "$address"
    return 0
  fi
  # The PAT must never be a curl ARGUMENT. /proc/<pid>/cmdline is world
  # readable, so for the life of every request any unprivileged account on this
  # box -- the runner users included -- could read the admin token straight out
  # of the process list. `-H @file` takes the header verbatim from a file that
  # mktemp creates 0600.
  #
  # `-K -` (config on stdin) was tried first and rejected: its unquoted value form
  # silently DROPS the header rather than failing, which sends the request
  # unauthenticated and turns a quoting mistake into a 200 nobody investigates.
  # The address has no such risk: gh_address lets through nothing that needs a
  # quote, and curl fails without one.
  printf 'Authorization: Bearer %s\n' "${GHA_PAT:-}" > "$auth"
  local -a args=(--config "$address" -sS --max-time "$GH_TIMEOUT" -o "$tmp" -D "$hdr" -w '%{http_code}' -X "$m"
    -H @"$auth"
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n "$body" ]]; then args+=(-d @-); fi
  GH_CODE=$(curl "${args[@]}" 2>/dev/null <<<"$body" || echo 000)
  GH_BODY=$(cat "$tmp" 2>/dev/null || true)
  # GitHub returns the PAT's expiry on every authenticated response.
  GH_PAT_EXPIRY=$(grep -i '^github-authentication-token-expiration:' "$hdr" 2>/dev/null \
                  | cut -d: -f2- | tr -d '\r' | xargs || true)
  rm -f "$tmp" "$hdr" "$auth" "$address"
  return 0
}

# The one label a runner registers with on a host with places. No job may ask for
# it: a label that is given with the registration can never be taken away again,
# not even self-hosted, and one that is given afterwards can.
# shellcheck disable=SC2034  # read by gha-jitconfig
GH_FIXED_LABEL="not-for-jobs"

# gh_labels <id> <labels> - gives the registration <id> these labels, comma-separated,
# beside its fixed one, or with "" takes all but that one away -> GH_CODE. A runner
# without them gets no new job from GitHub, and keeps the one it has.
gh_labels() {
  local path; path="$(gh_runners_path)/${1}/labels"
  if [[ -n "$2" ]]; then gh_api PUT "$path" "$(jq -Rc '{labels: split(",")}' <<<"$2")"
  else gh_api DELETE "$path"; fi
}

# gh_answer -> GH_CODE for the journal, "none" when GitHub did not answer
gh_answer() { if [[ "$GH_CODE" == [1-9]* ]]; then printf '%s\n' "$GH_CODE"; else echo none; fi; }

# Collect EVERY runner at the configured scope into GH_RUNNERS (a JSON array).
# GitHub defaults to per_page=30, so an unpaginated fetch silently truncates -
# which is how a cleanup pass reports success while leaving orphans on page 2.
gh_list_runners() {
  local page=1 chunk n acc='[]'
  GH_RUNNERS_PATH=$(gh_runners_path)
  while (( page <= 50 )); do
    gh_api GET "${GH_RUNNERS_PATH}?per_page=100&page=${page}"
    [[ "$GH_CODE" == "200" ]] || { GH_RUNNERS="$acc"; return 1; }
    chunk=$(jq -c '.runners // []' <<<"$GH_BODY" 2>/dev/null || echo '[]')
    n=$(jq 'length' <<<"$chunk" 2>/dev/null || echo 0)
    (( n == 0 )) && break
    acc=$(jq -c -s 'add' <<<"${acc}"$'\n'"${chunk}" 2>/dev/null || echo "$acc")
    (( n < 100 )) && break
    page=$(( page + 1 ))
  done
  GH_RUNNERS="$acc"
  return 0
}

# This box's own runners, as jq picks them out of GH_RUNNERS: named exactly the
# host (an old static runner) or <host>-<anything> (gha-jitconfig mints
# <host>-<n>-<epoch>). Never "contains": with it build-1 took build-10's runners
# for its own, counted them in verify, and reaped one that build-10 had minted
# seconds earlier and was still connecting.
# shellcheck disable=SC2016  # jq's variables, not the shell's
GH_OF_HOST='select(.name == $h or (.name | startswith($h + "-")))'
# The epoch a JIT name ends in; 0 for a name without one.
# shellcheck disable=SC2016  # jq's variables, not the shell's
GH_MINTED='((.name | capture("-(?<e>[0-9]{9,})$") | .e | tonumber) // 0)'

# gh_host -> the prefix this box names its runners with
gh_host() { printf '%s\n' "${RUNNER_NAME_PREFIX:-$(hostname -s)}"; }

# gh_count <host> [<status>] -> how many of GH_RUNNERS are <host>'s, with <status>
gh_count() {
  jq --arg h "$1" --arg s "${2:-}" "[.[] | ${GH_OF_HOST} | select(\$s == \"\" or .status == \$s)] | length" \
    <<<"$GH_RUNNERS" 2>/dev/null || echo 0
}

# gh_doomed <host> <now> -> "<id><TAB><name>" for each registration of <host>'s
# that is offline and was not minted in the last five minutes: a younger one is
# still connecting, whichever of this host's runners minted it
gh_doomed() {
  jq -r --arg h "$1" --argjson now "$2" \
    ".[] | select(.status == \"offline\") | ${GH_OF_HOST} | select(${GH_MINTED} < (\$now - 300)) | [.id, .name] | @tsv" \
    <<<"$GH_RUNNERS" 2>/dev/null || true
}

# gh_orphans <host> <now> -> the id of each JIT registration of <host>'s that is
# offline and older than five minutes. The janitor's, which asks nobody: a
# name without an epoch (an old static runner) is left to reap, which asks first.
gh_orphans() {
  jq -r --arg h "$1" --argjson now "$2" \
    ".[] | select(.status == \"offline\") | ${GH_OF_HOST} | select((.name | capture(\"-(?<e>[0-9]{9,})\$\") | .e | tonumber) < (\$now - 300)) | .id" \
    <<<"$GH_RUNNERS" 2>/dev/null || true
}

# gh_verify_one <name> -> the checks of one registration ("" for the main
# one); 1 when one of them failed
gh_verify_one() {
  local name="$1" fail=0 host cnt online offline up want n mine resting=0
  if [[ -n "$name" ]]; then
    gh_load "$name" || { err "no configuration for the registration ${name}"; return 1; }
    # Asked of the open file: its name holds the organisation's (gh_address).
    if [[ "$({ stat -c '%a %U' - < "$GHA_PAT_FILE"; } 2>/dev/null)" == "600 root" ]]; then
      ok "PAT of ${GHA_WHERE} is 0600 root:root"
    elif [[ -e "$GHA_PAT_FILE" ]]; then
      err "PAT file permissions are wrong for ${GHA_WHERE}: ${GHA_PAT_FILE}"; fail=1
    else
      err "no admin PAT for the registration ${GHA_WHERE}: ${GHA_PAT_FILE} is missing"; return 1
    fi
  else
    if [[ "$(stat -c '%a %U' "${RUNNER_CONFIG_DIR}/pat" 2>/dev/null)" == "600 root" ]]; then
      ok "PAT is 0600 root:root"
    else
      err "PAT file permissions are wrong"; fail=1
    fi
    gh_load || { err "no GitHub configuration at ${RUNNER_CONFIG_DIR}/env"; return 1; }
  fi
  [[ -n "${GHA_PAT:-}" ]] || return "$fail"
  mine=$(gh_runners_of "$name")
  want=$(wc -w <<<"$mine")

  # Does GitHub actually see the runners? Paginated, or the counts are fiction.
  if ! gh_list_runners; then
    warn "could not list runners at ${GHA_WHERE} (HTTP ${GH_CODE})"
    return "$fail"
  fi
  host=$(gh_host)
  cnt=$(gh_count "$host")
  online=$(gh_count "$host" online)
  offline=$(( cnt - online ))

  # How many units are actually up? Extra registrations mean completely
  # different things depending on this; an earlier version ignored it and
  # announced "run.sh is dying" while every unit was active. Counted through
  # runner_unit_healthy for the same reason the unit check uses it: a runner
  # waiting out RestartSec between jobs is up, and calling it down is what made
  # the restart-loop test below fire on a busy box. Only the runners that
  # register here count: another registration's are not GitHub's to see here.
  # Nor does one that rests because its place is taken: it registers nowhere,
  # and gh_verify_places checks it.
  up=0
  for n in $mine; do
    if runner_rests "$n"; then want=$(( want - 1 )); resting=$(( resting + 1 )); continue; fi
    runner_unit_healthy "$n" && up=$(( up + 1 )) || true
  done

  if (( want == 0 && cnt == 0 && resting > 0 )); then
    ok "every runner of ${host} for ${GHA_WHERE} rests: its place is taken"
  elif (( want == 0 && cnt == 0 )); then
    ok "no runner of ${host} registers at ${GHA_WHERE}"
  elif (( cnt == 0 )); then
    warn "GitHub sees no runner from ${host} at ${GHA_WHERE} yet - give it ~30s, then re-run verify"
  elif (( up < want && offline > want )); then
    err "${up}/${want} units up, and ${offline} offline registrations for ${host} at ${GHA_WHERE}."
    err "  That is a live restart loop: gha-jitconfig succeeds, run.sh dies."
    err "  Read the journal above - most often a CHDIR/exit-200 permission fault."
    fail=1
  elif (( offline > 0 )); then
    # Units are healthy, so these are leftovers from an earlier problem -
    # untidy, not a fault. Do not fail the run over them.
    warn "${online} runner(s) online at ${GHA_WHERE}; ${offline} leftover offline registration(s) from an earlier run."
    warn "  Not a current fault. Clear them with: ${0##*/} reap"
  else
    ok "GitHub sees ${cnt} runner(s) from ${host} at ${GHA_WHERE}, all ${online} online"
  fi
  for n in $(gh_left_unlabelled "$name"); do
    err "${RUNNER_UNIT}@${n}: has no labels at GitHub although its place is free, so it gets no jobs."
    err "  See: journalctl -u ${RUNNER_SBIN_PREFIX}-places. To register it again: systemctl restart ${RUNNER_UNIT}@${n}"
    fail=1
  done
  return "$fail"
}

# gh_verify_moved - a runner still registered where it was minted, not where it
# is given now: a busy one moves after its job, but an idle one a failed
# converge never got to restart would wait there for the wrong
# organisation's next job
gh_verify_moved() {
  local n now was
  for n in $(seq 1 "${RUNNER_COUNT:-0}"); do
    [[ -s "$(run_dir)/${n}.id" ]] || continue
    if ! now=$(gh_registration_of "$n"); then
      warn "runner ${n} is given to no registration in $(gh_registrations_dir): converge this host"
      continue
    fi
    was=$(cat "$(run_dir)/${n}.reg" 2>/dev/null || true)
    [[ "$was" == "$now" ]] \
      || warn "runner ${n} is still registered at ${was:-the main registration}, not ${now:-the main one}: it moves after its job, or now, when idle, with: ${0##*/} restart-idle"
  done
  return 0
}

# ---- places ----------------------------------------------------------------

# gh_unlabelled <name> -> "<n> <id>" for each runner of the registration <name>
# that has no labels at GitHub, by the list in GH_RUNNERS, although nobody else
# has a job in its place: it would wait for ever, and look healthy
gh_unlabelled() {
  local n id has
  places_on || return 0
  for n in $(gh_runners_of "$1"); do
    id=""; has=""
    { read -r id < "$(run_dir)/${n}.id"; read -r has _ < "$(run_dir)/${n}.labels"; } 2>/dev/null || true
    # Without that file it is still registering, or did before labels came later.
    [[ "$id" =~ ^[0-9]+$ && "$has" == "$id" ]] || continue
    jq -e --argjson i "$id" 'any(.[]; .id == $i and ((.labels // []) | all(.type != "custom")))' \
      <<<"$GH_RUNNERS" >/dev/null 2>&1 || continue
    if runner_busy "$n" || place_worker "$(place_of "$n")" "$n" >/dev/null; then continue; fi
    printf '%s %s\n' "$n" "$id"
  done
}

# gh_left_unlabelled <name> -> the numbers of those that still are PLACE_GRACE
# seconds later: a place that has just opened is no fault. Asks GitHub again only
# when there was one.
gh_left_unlabelled() {
  local first now line
  first=$(gh_unlabelled "$1")
  [[ -n "$first" ]] || return 0
  sleep "$PLACE_GRACE"
  gh_list_runners || return 0
  now=$(gh_unlabelled "$1")
  while IFS= read -r line; do
    if [[ $'\n'"$first"$'\n' == *$'\n'"$line"$'\n'* && -n "$line" ]]; then printf '%s\n' "${line%% *}"; fi
  done <<<"$now"
}

# place_worker <p> [<not this runner>] -> a runner of place <p> that is running
# a job, asked of systemd and the cgroups rather than of the places service
place_worker() {
  local p="$1" not="${2:-0}" n
  for (( n = p; n <= RUNNER_COUNT; n += RUNNER_PLACES )); do
    (( n != not )) || continue
    if runner_busy "$n"; then printf '%s\n' "$n"; return 0; fi
  done
  return 1
}

# Seconds verify gives a runner whose place has just opened to leave its rest.
PLACE_GRACE=10

# places_outdated - does the service still run what was installed before?
places_outdated() {
  local lib="${BASH_SOURCE[0]%/*}" unit="${RUNNER_SBIN_PREFIX}-places.service"
  outdated "$unit" "$GH_PLACES" "${lib}/lib.sh" "${lib}/vendor.sh" \
    "${RUNNER_HOST_ENV:-/etc/runner-hardening/host.env}" "${RUNNER_SYSTEMD_DIR:-/etc/systemd/system}/${unit}"
}

# gh_verify_places - the service answers, and a runner rests only while its
# place is really taken; 1 when either is not so
gh_verify_places() {
  local fail=0 n p by i
  places_on || return 0
  if places_alive; then
    ok "${RUNNER_SBIN_PREFIX}-places answers: ${RUNNER_PLACES} job(s) at a time, whoever sent them"
  else
    err "${RUNNER_SBIN_PREFIX}-places does not answer: nothing keeps two jobs out of one place (systemctl status ${RUNNER_SBIN_PREFIX}-places)"
    fail=1
  fi
  if places_outdated; then
    err "${RUNNER_SBIN_PREFIX}-places runs an older version than the installed one: systemctl restart ${RUNNER_SBIN_PREFIX}-places"
    fail=1
  fi
  for n in $(seq 1 "$RUNNER_COUNT"); do
    runner_rests "$n" || continue
    p=$(place_of "$n"); by=""
    for (( i = 0; i <= PLACE_GRACE; i++ )); do
      if by=$(place_worker "$p" "$n"); then break; fi
      runner_rests "$n" || continue 2
      sleep 1
    done
    if [[ -n "$by" ]]; then
      ok "${RUNNER_UNIT}@${n}: rests while runner ${by} has a job in place ${p}"
    else
      err "${RUNNER_UNIT}@${n}: rests although no job is in place ${p} (see: ${0##*/} diagnose)"; fail=1
    fi
  done
  return "$fail"
}

# gh_diagnose_place <n> - who has runner n's place, and since when
gh_diagnose_place() {
  local n="$1" p state
  places_on || return 0
  p=$(place_of "$n"); read_place "$p"; read_uptime || true
  if [[ "$PL_DOOR" == "open" ]]; then
    state="free"
  elif [[ "$PL_HOLDER" == "$n" ]]; then
    state="its own for $(( UPTIME - PL_SINCE ))s"
  else
    state="runner ${PL_HOLDER}'s for $(( UPTIME - PL_SINCE ))s"
    if runner_busy "$n"; then state+=" - THIS RUNNER HAS A JOB THAT WAITS FOR IT"; fi
  fi
  if runner_rests "$n"; then state+=" - it rests, registered nowhere"
  elif [[ -e "$(run_dir)/${n}.off" ]]; then state+=" - it has no labels at GitHub, so it gets no new job"; fi
  places_alive || state+="   (${RUNNER_SBIN_PREFIX}-places DOES NOT ANSWER, so nothing here holds)"
  printf '    place   : %s, %s\n' "$p" "$state"
}

vendor_verify() {
  local fail=0 name
  local -a names=()
  gh_verify_one "" || fail=1
  # No main configuration means nothing to check the others against.
  [[ -r "${RUNNER_CONFIG_DIR}/env" ]] || return "$fail"
  mapfile -t names < <(gh_registrations)
  for name in "${names[@]}"; do gh_verify_one "$name" || fail=1; done
  gh_verify_moved
  gh_verify_places || fail=1
  return "$fail"
}

vendor_diagnose() {
  local n="${1:-}" u name
  if [[ -n "$n" ]]; then
    gh_diagnose_place "$n"
    printf '    works for: %s\n' "$(gh_worked_for "$n" | grep '[a-z0-9]' || echo 'nobody yet: it is emptied before it registers')"
    printf '    wrapper : %s\n' "$(stat -c '%a %U:%G' "$GH_WRAPPER" 2>/dev/null || echo MISSING)"
    printf '    jit file: %s\n' "$(stat -c '%a %U:%G' "$(run_dir)/${n}.jit" 2>/dev/null || echo '(none - normal when stopped)')"
    if ! name=$(gh_registration_of "$n"); then
      printf '    registers at: NOWHERE - no file in %s names it: converge this host\n' "$(gh_registrations_dir)"
    elif gh_load "$name"; then
      printf '    registers at: %s%s\n' "$GHA_WHERE" "$([[ -n "$name" ]] && printf ' (registration %s)' "$name")"
      printf '    its PAT : %s\n' "$({ stat -c '%a %U:%G' - < "$GHA_PAT_FILE"; } 2>/dev/null || echo "MISSING: ${GHA_PAT_FILE}")"
    else
      printf '    registers at: (no configuration%s)\n' "$([[ -n "$name" ]] && printf ' for the registration %s' "$name")"
    fi
    return 0
  fi
  u=$(runner_user 1)
  echo
  echo "${C_B}registrations${C_R}"
  while IFS= read -r name; do
    if gh_load "$name"; then
      printf '    %-40s runners: %s\n' "$GHA_WHERE" "$(gh_runners_of "$name")"
    else
      printf '    %-40s (no configuration)\n' "${name:-main}"
    fi
  done < <(gh_each_registration)
  echo "${C_B}runner binary${C_R}"
  # In the runner's own tree, which a job can write: read as its user, never
  # through a link (read_untrusted, lib.sh), or diagnose would print whatever
  # root-only file a job pointed it at.
  printf '    %s\n' "$(read_untrusted "$(runner_dir 1)/bin/runnerversion" 2>/dev/null || echo '?')"
  echo "${C_B}manual JIT mint (root path, proves the PAT still works)${C_R}"
  echo "    /usr/local/sbin/gha-jitconfig 1 && echo OK"
  echo "${C_B}run one by hand, outside the systemd sandbox${C_R}"
  echo "    /usr/local/sbin/gha-jitconfig 1"
  # The registration is group-readable by that runner's user and nobody else,
  # so the user reads it itself: it holds no sudo to read it with. Handed over
  # in the environment, as gha-run-ephemeral does, never on a command line.
  echo "    sudo -u ${u} -i bash -c 'cd $(runner_dir 1) && ACTIONS_RUNNER_INPUT_JITCONFIG=\"\$(cat $(run_dir)/1.jit)\" ./run.sh'"
  echo "    ${C_DIM}works by hand but not under systemd => the unit sandbox is the cause${C_R}"
  return 0
}

# gh_reap_one <name> - reap's pass over one registration ("" for the main one)
gh_reap_one() {
  local name="$1" host now id name_ e seen left done_n=0 failed=0
  local -a doomed=()
  if [[ -n "$name" ]]; then
    gh_load "$name" || { warn "no configuration for the registration ${name}"; return 0; }
    [[ -n "${GHA_PAT:-}" ]] || { warn "no admin PAT for ${GHA_WHERE} at ${GHA_PAT_FILE}"; return 0; }
  else
    gh_load || { warn "no GitHub configuration at ${RUNNER_CONFIG_DIR}/env"; return 0; }
    [[ -n "${GHA_PAT:-}" ]] || { warn "no admin PAT stored at ${RUNNER_CONFIG_DIR}/pat"; return 0; }
  fi
  host=$(gh_host); now=$(date +%s)

  gh_list_runners || { warn "could not list runners at ${GHA_WHERE} (HTTP ${GH_CODE})"; return 0; }

  while IFS=$'\t' read -r id name_; do
    [[ -n "$id" ]] || continue
    doomed+=("${id}:${name_}")
  done < <(gh_doomed "$host" "$now")

  if (( ${#doomed[@]} == 0 )); then
    ok "nothing to reap for ${host} at ${GHA_WHERE}"
    return 0
  fi

  seen=$(jq 'length' <<<"$GH_RUNNERS" 2>/dev/null || echo '?')
  echo "  ${#doomed[@]} offline registration(s) from ${host} at ${GHA_WHERE} (scanned ${seen} runners, all pages):"
  for e in "${doomed[@]:0:8}"; do echo "    - ${e#*:}"; done
  (( ${#doomed[@]} > 8 )) && echo "    ... and $(( ${#doomed[@]} - 8 )) more"
  echo
  confirm "Delete all ${#doomed[@]} from GitHub?" y || { warn "left in place"; return 0; }

  for e in "${doomed[@]}"; do
    gh_api DELETE "${GH_RUNNERS_PATH}/${e%%:*}"
    if [[ "$GH_CODE" == "204" ]]; then done_n=$(( done_n + 1 )); else failed=$(( failed + 1 )); fi
    printf '\r  deleted %d/%d' "$done_n" "${#doomed[@]}"
  done
  echo
  (( failed )) && warn "${failed} deletion(s) failed"

  # Re-list and prove the job is actually finished, rather than assuming it.
  gh_list_runners || { ok "reaped ${done_n}"; return 0; }
  left=$(gh_count "$host" offline)
  if (( left == 0 )); then
    ok "reaped ${done_n}; verified none remain for ${host} at ${GHA_WHERE}"
  else
    warn "reaped ${done_n}; ${left} still offline at ${GHA_WHERE} (minted in the last 5 min, or deletion failed)"
  fi
  return 0
}

# Delete offline JIT registrations this host has leaked, at every registration.
vendor_reap() {
  local name
  local -a names=()
  head1 "Reaping orphan runner registrations"
  gh_reap_one ""
  [[ -r "${RUNNER_CONFIG_DIR}/env" ]] || return 0
  # Never a `while read` loop: it would take over stdin, and confirm, seeing no
  # terminal there, would answer its own question with yes.
  mapfile -t names < <(gh_registrations)
  for name in "${names[@]}"; do gh_reap_one "$name"; done
  return 0
}

# gh_janitor_one <name> - the janitor's pass over one registration ("" for
# the main one)
gh_janitor_one() {
  local name="$1" path exp_s days orphans count=0 rid n
  if [[ -n "$name" ]]; then
    gh_load "$name" || { log "no configuration for the registration ${name}"; return 0; }
    # Never the main PAT instead: it belongs to another organisation.
    [[ -n "${GHA_PAT:-}" ]] || { log "NO ADMIN PAT FOR ${GHA_WHERE} (${GHA_PAT_FILE}): its runners cannot register. Fix: converge with its pat"; return 0; }
  else
    gh_load || return 0
    [[ -n "${GHA_PAT:-}" ]] || return 0
  fi
  path=$(gh_runners_path)

  # ---- PAT health ----
  # This token is used on EVERY runner start. If it dies, the whole fleet
  # stops registering, and nothing else on the box would notice.
  gh_api GET "${path}?per_page=1"
  case "$GH_CODE" in
    200)
      if [[ -n "${GH_PAT_EXPIRY:-}" ]]; then
        exp_s=$(date -d "$GH_PAT_EXPIRY" +%s 2>/dev/null || echo 0)
        if (( exp_s > 0 )); then
          days=$(( (exp_s - $(date +%s)) / 86400 ))
          (( days <= 14 )) && log "ADMIN PAT FOR ${GHA_WHERE} EXPIRES IN ${days} DAY(S) (${GH_PAT_EXPIRY}) - rotate it or every runner registering there stops"
        fi
      fi ;;
    401) log "ADMIN PAT FOR ${GHA_WHERE} REJECTED (401): expired or revoked. Runners will stop registering. Fix: playbooks/rotate_github_pat.yaml" ;;
    403) log "ADMIN PAT FOR ${GHA_WHERE} LACKS RUNNER-ADMIN PERMISSION (403). Fix: playbooks/rotate_github_pat.yaml" ;;
    000) log "could not reach api.github.com to check the admin PAT for ${GHA_WHERE}" ;;
    *)   log "unexpected HTTP ${GH_CODE} checking the admin PAT for ${GHA_WHERE}" ;;
  esac

  # ---- orphan JIT registrations ----
  # A restart loop leaks one registration per attempt. Left alone they pile up
  # in the org's runner list forever. Only this host's, only offline ones, and
  # only those minted more than five minutes ago: a younger one is still
  # connecting.
  gh_list_runners || true
  if [[ "$GH_RUNNERS" != "[]" ]]; then
    orphans=$(gh_orphans "$(gh_host)" "$(date +%s)")
    for rid in ${orphans:-}; do
      [[ "$rid" =~ ^[0-9]+$ ]] || continue
      gh_api DELETE "${GH_RUNNERS_PATH}/${rid}"
      [[ "$GH_CODE" == 2* ]] && count=$(( count + 1 ))
    done
    (( count > 0 )) && log "reaped ${count} orphan JIT registration(s) at ${GHA_WHERE}"
    for n in $(gh_left_unlabelled "$name"); do
      log "RUNNER ${n} HAS NO LABELS AT GITHUB ALTHOUGH ITS PLACE IS FREE: it gets no jobs. See: journalctl -u ${RUNNER_SBIN_PREFIX}-places. Fix: systemctl restart ${RUNNER_UNIT}@${n}"
    done
  fi
  return 0
}

# The janitor's GitHub half. Logs through the janitor's own `log`, which
# reaches the journal under the janitor's name.
vendor_janitor() {
  local name more n out
  local -a names=()
  if (( $# )); then
    more=$(gh_registrations)
    log "Most common cause: the admin PAT in ${RUNNER_CONFIG_DIR}/pat${more:+ (or, for a runner of a further registration, its own in $(gh_registrations_dir))} expired or was revoked."
  fi
  if places_on && ! places_alive; then
    log "${RUNNER_SBIN_PREFIX}-places DOES NOT ANSWER: jobs of different organisations share a place until it does. See: systemctl status ${RUNNER_SBIN_PREFIX}-places"
  fi
  # What a reset put aside and could not delete. Not beside a reset that runs, or
  # has to run once more: that one deletes it itself.
  for n in $(seq 1 "$RUNNER_COUNT"); do
    if [[ -x "$GH_RESET" && "$(gh_worked_for "$n")" != "-" ]]; then
      out=$("$GH_RESET" "$n" leftovers 2>&1) || true
      if [[ -n "$out" ]]; then log "$out"; fi
    fi
  done
  gh_janitor_one ""
  [[ -r "${RUNNER_CONFIG_DIR}/env" ]] || return 0
  mapfile -t names < <(gh_registrations)
  for name in "${names[@]}"; do gh_janitor_one "$name"; done
  return 0
}

# vendor_no_more_jobs <n> - before an idle runner is stopped: takes its labels away,
# which its ExecStop then does not ask for again. 1 when it has none to lose: a host
# without places, or a runner that rests.
vendor_no_more_jobs() {
  [[ -e "$(run_dir)/${1}.labels" ]] || return 1
  "$GH_JITREAP" labels "$1"
}

# A GitHub runner registers itself at every start with a single-use JIT config
# (gha-jitconfig), so there is no standing registration to be missing: an
# instance that is not registered right now is one between two jobs.
vendor_registered() { return 0; }
