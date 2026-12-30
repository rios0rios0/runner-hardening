#!/usr/bin/env bash
#
# places.sh - runner_places on a real systemd: two organisations take turns in
# the one place of a converged host. Run as root by .github/workflows/converge.yaml,
# on the disposable VM of the pipeline and nowhere else: it stops and starts the
# runners, empties one of them and replaces its release in the cache.
#
# The scripts, the units and the rootless Docker daemons are the installed ones.
# Two things are doubles:
#   - GitHub: /usr/local/bin/curl, first on the PATH of every unit, answers for
#     api.github.com from files under /srv/double, and hands the rest to curl;
#   - run.sh in each runner's tree: it waits for a job as the listener does,
#     starts a process with the worker's name, and that runs the job hook the
#     runner's .env names, before it "works". Told to stop, it says whether its
#     registration still has labels.
#
# Runner 1 is your-org's and runner 2 is second-org's, both in place 1.
set -uo pipefail

if [[ "${GITHUB_ACTIONS:-}" != "true" || "$(id -u)" != "0" ]]; then
  echo "places.sh: only for the disposable VM of the converge workflow, as root" >&2
  exit 1
fi

D=/srv/double
BASE=/opt/actions-runner
RECORDS=/var/lib/runner-hardening/registered
declare -A RUNNER=([your-org]=1 [second-org]=2)
FAILED=0
GIVEN=0
SINCE="@$(date +%s)"

ok()   { printf '  ok  %s\n' "$1"; }
fail() { printf 'FAIL  %s: %s\n' "$1" "${2:-}"; FAILED=$(( FAILED + 1 )); }

# within <seconds> <command...> -> 0 as soon as the command succeeds
within() {
  local end=$(( SECONDS + $1 )); shift
  until "$@"; do
    (( SECONDS < end )) || return 1
    sleep 0.2
  done
}
# check <name> <seconds> <command...>
check() {
  local name="$1" secs="$2"; shift 2
  if within "$secs" "$@"; then ok "$name"; else fail "$name" "not within ${secs}s: $*"; fi
}
not()  { ! "$@"; }
unit() { printf 'gha-runner@%s.service\n' "$1"; }
prop() { systemctl show -p "$2" --value "$(unit "$1")"; }
is()   { [[ "$(prop "$1" "$2")" == "$3" ]]; }

# ---- the doubles -----------------------------------------------------------

github_double() {
  install -d -m 0755 "$D" "$D/reg" "$D/job"
  cat > "$D/curl" <<'EOF'
#!/usr/bin/env bash
# reg/<id>.<org> is a registration and holds the labels that it was given
# afterwards, job/<id> the job it was given
set -u
D=/srv/double
m=GET; out=""; url=""; token=""; code_only=0
# These scripts give curl the address in a file, everybody else as an argument.
prev=""
for a in "$@"; do
  case "${prev} ${a}" in "--config "*) url=$(sed -n 's/^url = "\(.*\)"$/\1/p' "$a") ;; esac
  prev="$a"
done
[[ "$url" == https://api.github.com/orgs/* ]] || exec /usr/bin/curl "$@"
while (( $# )); do
  case "$1" in
    -X) m="$2"; shift ;; -o) out="$2"; shift ;; -w) code_only=1; shift ;; -d|-D|--config|--max-time) shift ;;
    -H) [[ "$2" == @* ]] && token=$(sed -n 's/^Authorization: Bearer //p' "${2#@}"); shift ;;
  esac
  shift
done
org="${url#*/orgs/}"; org="${org%%/*}"; id="${url##*/runners/}"
answer() {
  printf '%s %s %s %s\n' "$m" "$org" "$id" "$1" >> "$D/api.log"
  if [[ -n "$out" ]]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi
  if (( code_only )); then printf '%s' "$1"; elif [[ "$1" != 2* ]]; then exit 22; fi
  exit 0
}
want=fixture-token-placeholder
if [[ "$org" == "second-org" ]]; then want+=-second; fi
if [[ "$token" != "$want" ]]; then echo "$org" >> "$D/wrong-token"; answer 401 '{}'; fi
# GitHub decides one thing after the other, and so does this.
exec 9> "$D/lock"; flock 9
case "$m" in
  POST)
    if [[ -e "$D/refuse" ]]; then answer 403 '{}'; fi
    id=$(( $(cat "$D/last-id" 2>/dev/null || echo 100) + 1 )); echo "$id" > "$D/last-id"
    : > "$D/reg/${id}.${org}"
    answer 201 "{\"encoded_jit_config\":\"${id}\",\"runner\":{\"id\":${id}}}" ;;
  PUT|DELETE)
    [[ -e "$D/reg/${id%/labels}.${org}" ]] || answer 404 '{}'
    if [[ "$id" == */labels ]]; then
      if [[ "$m" == PUT ]]; then cat; fi > "$D/reg/${id%/labels}.${org}"
      answer 200 '{"labels":[]}'
    fi
    if [[ -e "$D/job/$id" ]] && ! compgen -G "/opt/actions-runner/*/_diag/done.${id}" >/dev/null; then
      answer 422 '{"message":"is still running a job"}'
    fi
    rm -f "$D/reg/${id:?}.${org}"
    if [[ -e "$D/job/$id" ]]; then answer 404 '{}'; fi
    answer 204 '' ;;
  *) answer 200 '{"runners":[]}' ;;
esac
EOF
  chmod 0755 "$D/curl"
  # Whole at once: a unit may be calling curl.
  install -m 0755 "$D/curl" /usr/local/bin/curl
}

runner_double() {
  local n tar
  install -d -m 0755 "$D/tree"
  cat > "$D/tree/run.sh" <<'EOF'
#!/usr/bin/env bash
cd "$(dirname "$0")" || exit 1
id="$ACTIONS_RUNNER_INPUT_JITCONFIG"; unset ACTIONS_RUNNER_INPUT_JITCONFIG
set -a; . ./.env; set +a
stopped() {
  local f with=without
  for f in "/srv/double/reg/$id".*; do if [[ -s "$f" ]]; then with=with; fi; done
  echo "STOPPED $id $with labels"
  exit 0
}
trap stopped TERM
while [[ ! -s "/srv/double/job/$id" ]]; do sleep 0.1; done
mkdir -p _diag; : > "_diag/Worker_${id}.log"
bash -c 'exec -a "$PWD/bin/Runner.Worker" bash ./worker "$1"' _ "$id" &
wait $!
EOF
  cat > "$D/tree/worker" <<'EOF'
up() { cut -d' ' -f1 /proc/uptime; }
id="$1"
bash -e "$ACTIONS_RUNNER_HOOK_JOB_STARTED" || echo "HOOK-FAILED $id"
echo "JOB $id START $(up)"
sleep "$(cat "/srv/double/job/$id")"
echo "JOB $id END $(up)"
: > "_diag/done.$id"
EOF
  chmod 0755 "$D/tree/run.sh"; chmod 0644 "$D/tree/worker"
  for n in 1 2; do
    install -o "gha$n" -g "gha$n" -m 0755 "$D/tree/run.sh" "$BASE/$n/run.sh"
    install -o "gha$n" -g "gha$n" -m 0644 "$D/tree/worker" "$BASE/$n/worker"
  done
  # What gha-reset unpacks: the one release a converge keeps.
  tar=$(find /var/cache -maxdepth 1 -name 'actions-runner-*.tar.gz')
  tar -czf "$D/release.tar.gz" -C "$D/tree" run.sh worker
  cat "$D/release.tar.gz" > "$tar"
}

# ---- what the stories ask --------------------------------------------------

# waiting <org> -> ID, its newest registration that has labels and no job
waiting() {
  local f
  ID=""
  for f in "$D"/reg/*."$1"; do
    [[ -s "$f" ]] || continue
    f="${f##*/}"; f="${f%%.*}"
    if [[ ! -e "$D/job/$f" ]] && (( f > ${ID:-0} )); then ID="$f"; fi
  done
  [[ -n "$ID" ]]
}
# listening <org> - registered, and its listener is up to take a job
listening() { waiting "$1" && is "${RUNNER[$1]}" SubState running && [[ "$(cat "/run/gha-runner/${RUNNER[$1]}.id" 2>/dev/null)" == "$ID" ]]; }
# settled <org> - it listens, or its reset has refused, which waiting does not mend
settled() { listening "$1" || says "${RUNNER[$1]}" "could not be emptied"; }
both_listen() { listening your-org && listening second-org; }
# give <org> <seconds> - GitHub hands it a job; its id is in JOB
give() {
  JOB=""
  if ! within 60 listening "$1"; then fail "a job for $1" "no runner of it is waiting"; return 1; fi
  JOB="$ID"; GIVEN=$(( GIVEN + 1 ))
  echo "$2" > "$D/job/.new"; mv "$D/job/.new" "$D/job/$JOB"
}
journal() { journalctl --no-pager -o cat --since "$SINCE" -u "$(unit "$1")"; }
says()    { grep -qF -- "$2" <<<"$(journal "$1")"; }
rests()   { [[ -e "/run/gha-runner/$1.rest" ]] && is "$1" ActiveState active; }
posts()   { grep -c "^POST $1 " "$D/api.log"; }
# idle <n> <id> - runner n has no labels, and its listener is up with the same registration
idle()    { [[ "$(cat "/run/gha-runner/$1.id" 2>/dev/null)" == "$2" && "$(cat "/run/gha-runner/$1.off" 2>/dev/null)" == "$2 done" ]] && is "$1" SubState running && ! rests "$1"; }

# What a job leaves outside of its home: leave <n> as gha<n>, and left <n>
# lists what is there of it, one line for each.
CANARY=/places-canary
SHARED=(/dev/shm /run/lock /var/crash /dev/mqueue)
as() { local n="$1"; shift; runuser -u "gha$n" -- env -C / "XDG_RUNTIME_DIR=/run/user/$(id -u "gha$n")" "$@"; }
leave() {
  local n="$1" many="$2" d i
  for (( i = 0; i < 2 * many; i++ )); do as "$n" ipcmk -M 4096; done
  for (( i = 0; i < many; i++ )); do as "$n" ipcmk -Q; as "$n" ipcmk -S 1; done
  for d in "${SHARED[@]}"; do
    if ! as "$n" test -w "$d"; then echo "skip  ${d}: gha${n} cannot write there" >&2; continue; fi
    as "$n" touch "$d/left-by-$n"
    # Split at its line break, the second name is the canary's, below the root.
    # A message queue file system holds no directories.
    if [[ "$d" == /dev/mqueue ]]; then as "$n" touch "$d/left-by-$n"$'\n'"${CANARY#/}"; continue; fi
    as "$n" mkdir "$d/dir-of-$n" "$d/dir-of-$n"$'\n'
    as "$n" touch "$d/dir-of-$n/file" "$d/dir-of-$n"$'\n'"$CANARY"
  done
  # No setsid: it would fork, and systemd ends the service with the first process.
  as "$n" systemd-run --user --quiet --collect --service-type=exec sleep "10000$n"
  if command -v crontab >/dev/null; then echo '0 0 1 1 * true' | as "$n" crontab -; else echo "skip  crontab: not on this image" >&2; fi
} >/dev/null
left() {
  local n="$1" u kind d
  u=$(id -u "gha$n")
  for kind in shm:8 msg:8 sem:5; do
    awk -v u="$u" -v c="${kind#*:}" -v k="${kind%:*}" 'NR > 1 && $c == u { print k }' <<<"$(cat "/proc/sysvipc/${kind%:*}")"
  done
  for d in "${SHARED[@]}"; do
    if [[ -d "$d" ]]; then find "$d" -xdev -user "$u" \( -name '*left-by-*' -o -name 'dir-of-*' -o -name file -o -name "${CANARY#/}" \) -printf 'path %p\0' | sort -z | tr '\n\0' '?\n'; fi
  done
  if pgrep -u "$u" -f "(^|/)sleep 10000$n\$" >/dev/null; then echo process; fi
  if [[ -e "/var/spool/cron/crontabs/gha$n" ]]; then echo crontab; fi
}
same() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1" "expected [$2], got [$3]"; fi; }

# ---- the stories -----------------------------------------------------------

github_double
runner_double
touch /home/gha1/.kept /home/gha2/.kept
systemctl is-active --quiet gha-places.service || systemctl start gha-places.service

echo; echo "two organisations, one place"
systemctl start "$(unit 1)" "$(unit 2)"
check "should register both organisations while the place is free" 90 both_listen
[[ -e /home/gha1/.kept && -e /home/gha2/.kept ]] \
  && ok "should keep the caches of runners that stay with their organisation" \
  || fail "should keep the caches of runners that stay with their organisation" "a home was emptied"

echo; echo "a job, and then the turn of the other one"
within 60 listening second-org; other="$ID"
if give your-org 10; then
  first="$JOB"
  check "should take the other organisation out of its queue" 15 not waiting second-org
  check "should leave the other runner's listener up" 15 idle 2 "$other"
  check "should finish the job" 30 says 1 "JOB $first END"
  check "should have both in their queues again" 60 both_listen
  same "should not ask for the labels of a runner whose job is over" "" "$(grep "^DELETE your-org $first/labels" "$D/api.log")"
  waiting your-org; mine="$ID"; waiting second-org
  same "should keep the registration of the other one" "$other" "$ID"
  back=$(grep -n "^PUT second-org $other/labels 200" "$D/api.log" | tail -1 | cut -d: -f1)
  again=$(grep -n "^PUT your-org $mine/labels 200" "$D/api.log" | tail -1 | cut -d: -f1)
  if (( ${back:-0} > 0 && back < ${again:-0} )); then ok "should let the other organisation into its queue first"; else fail "should let the other organisation into its queue first" "lines ${back:-none} and ${again:-none} of the requests"; fi
fi

echo; echo "a job that GitHub gives to a runner whose labels are gone"
within 60 both_listen
waiting second-org; other="$ID"
if give your-org 8; then
  a="$JOB"
  within 15 idle 2 "$other"
  GIVEN=$(( GIVEN + 1 )); echo 3 > "$D/job/.new"; mv "$D/job/.new" "$D/job/$other"
  check "should make it wait in its hook" 10 says 2 "This host is finishing another job"
  check "should finish the first job" 30 says 1 "JOB $a END"
  check "should run it then" 40 says 2 "JOB $other END"
  if grep -q "^DELETE second-org $other 204" "$D/api.log"; then fail "should delete no registration that has a job" "$(grep " $other" "$D/api.log")"; else ok "should delete no registration that has a job"; fi
fi

echo; echo "a runner that starts while its place is taken"
within 60 both_listen
waiting second-org; other="$ID"
if give your-org 12; then
  # Until the service has seen the job, the place is free, and it would register.
  within 10 idle 2 "$other"
  systemctl restart "$(unit 2)"
  check "should rest, registered nowhere" 15 rests 2
  check "should finish the job" 30 says 1 "JOB $JOB END"
  check "should register once the place is free" 60 both_listen
fi

echo; echo "a job for each at the same moment"
within 60 both_listen
if give your-org 6 && a="$JOB" && give second-org 6; then
  b="$JOB"
  check "should run the first" 40 says 1 "JOB $a END"
  check "should run the second" 40 says 2 "JOB $b END"
  if says 1 "This host is finishing another job" || says 2 "This host is finishing another job"; then
    ok "should make one of them wait in its hook"
  else
    fail "should make one of them wait in its hook" "no log says so"
  fi
fi

echo; echo "the service is restarted in the middle of a job"
within 60 both_listen
waiting second-org; other="$ID"
if give your-org 12; then
  c="$JOB"
  within 15 idle 2 "$other"
  systemctl restart gha-places.service
  sleep 5
  if idle 2 "$other"; then ok "should keep the place taken"; else fail "should keep the place taken" "runner 2 is back in its queue beside a job"; fi
  check "should not touch the job" 30 says 1 "JOB $c END"
  check "should give the labels back that the one before it took away" 15 listening second-org
fi

echo; echo "the service is killed at the moment in which the labels go"
within 60 both_listen
waiting second-org; other="$ID"
if give your-org 10; then
  within 10 test -e /run/gha-runner/2.off
  systemctl kill -s KILL gha-places.service
  check "should finish what it had begun" 20 idle 2 "$other"
  check "should not touch the job" 30 says 1 "JOB $JOB END"
  check "should have both in their queues again" 60 both_listen
fi

echo; echo "a person stops a runner whose labels are gone"
within 60 both_listen
waiting second-org; other="$ID"
if give your-org 6; then
  within 15 idle 2 "$other"
  systemctl stop "$(unit 2)"
  within 30 says 1 "JOB $JOB END"
  within 60 listening your-org
  sleep 5
  if is 2 ActiveState inactive; then ok "should leave it stopped"; else fail "should leave it stopped" "$(prop 2 ActiveState)"; fi
  systemctl start "$(unit 2)"
fi

echo; echo "an idle runner is stopped"
within 60 both_listen
waiting second-org; other="$ID"
systemctl stop "$(unit 2)"
check "should leave its queue before its listener is told to stop" 10 says 2 "STOPPED $other without labels"
same "should ask for that once, and then for the deletion" "DELETE second-org $other/labels 200,DELETE second-org $other 204" \
  "$(grep "^DELETE second-org ${other}[/ ]" "$D/api.log" | paste -sd,)"
systemctl start "$(unit 2)"

echo; echo "a converge restarts the idle runners, and GitHub gives one a job in that moment"
within 60 both_listen
waiting second-org; other="$ID"
GIVEN=$(( GIVEN + 1 )); echo 5 > "$D/job/.late"
( within 60 grep -q "^DELETE second-org $other/labels 200" "$D/api.log" && mv "$D/job/.late" "$D/job/$other" ) &
out=$(gha-admin restart-idle 2>/dev/null)
wait $!
same "should restart only the one without a job" "restarted 1" "$out"
check "should let that job end" 40 says 2 "JOB $other END"
check "should have both in their queues again" 60 both_listen

echo; echo "a place that opens on a full disk"
within 60 both_listen
cp -a /etc/runner-hardening/host.env "$D/host.env"
sed -i 's/^RUNNER_DISK_SOFT=.*/RUNNER_DISK_SOFT="1"/' /etc/runner-hardening/host.env
systemctl restart gha-places.service
waiting second-org; other="$ID"
if give your-org 6; then
  within 15 idle 2 "$other"
  check "should finish the job" 30 says 1 "JOB $JOB END"
  check "should restart the runner that had no labels" 15 not test -e "$D/reg/$other.second-org"
  check "should have both in their queues again" 120 both_listen
  same "should not give the old registration its labels back" "1" "$(grep -c "^PUT second-org $other/labels" "$D/api.log")"
  if grep -q 'runner 2: the disk of its caches is [0-9]*% full' <<<"$(journalctl --no-pager -o cat --since "$SINCE" -u gha-places.service)"; then ok "should say why"; else fail "should say why" "the service's journal does not"; fi
fi
cp -a "$D/host.env" /etc/runner-hardening/host.env
systemctl restart gha-places.service

echo; echo "try-restart, which is all the service asks of systemd"
within 60 both_listen
n=$(posts second-org)
systemctl kill -s KILL "$(unit 2)"
if within 30 is 2 SubState auto-restart; then
  systemctl try-restart --no-block "$(unit 2)"
  check "should start a unit in auto-restart" 60 listening second-org
  if [[ "$(posts second-org)" == "$(( n + 1 ))" ]]; then ok "should register it once"; else fail "should register it once" "$(posts second-org) after ${n}"; fi
else
  fail "should start a unit in auto-restart" "it was never seen in that state"
fi
# A backoff keeps the next start in ExecStartPre for long enough to meet it there.
systemctl stop "$(unit 2)"
echo 2 > /run/gha-runner/2.fails
n=$(posts second-org)
systemctl start --no-block "$(unit 2)"
if within 10 is 2 SubState start-pre; then
  sleep 1
  systemctl try-restart --no-block "$(unit 2)"
  sleep 3
  if [[ "$(cat /run/gha-runner/2.fails)" == "2" ]]; then ok "should count no failed cycle in ExecStartPre"; else fail "should count no failed cycle in ExecStartPre" "$(cat /run/gha-runner/2.fails) failures"; fi
  check "should start a unit in ExecStartPre again" 90 listening second-org
  if [[ "$(posts second-org)" == "$(( n + 1 ))" ]]; then ok "should register that one once as well"; else fail "should register that one once as well" "$(posts second-org) after ${n}"; fi
else
  fail "should start a unit in ExecStartPre again" "it was never seen in that state"
fi

echo; echo "GitHub refuses a registration"
systemctl stop "$(unit 2)"
rm -f /run/gha-runner/2.fails
touch "$D/refuse"
n=$(posts second-org)
systemctl start --no-block "$(unit 2)"
# 10 seconds between the first two starts, and 20 before the third.
sleep 20
rm -f "$D/refuse"
same "should count each refused start, and wait before the next" "2 2" \
  "$(cat /run/gha-runner/2.fails 2>&1) $(( $(posts second-org) - n ))"
gha-admin drain 2 >/dev/null; gha-admin undrain 2 >/dev/null
check "should come back at once from a drain, without the old wait" 5 listening second-org

echo; echo "a runner that worked for another organisation"
echo 'not of any runner' > "$CANARY"
leave 1 1; leave 2 3
systemctl stop "$(unit 2)"
# gha-reset deletes the runner's own journal too, so the checks at the end read
# here what it logged until now.
emptied_log=$(journal 2)
others=$(left 1); before=$(left 2)
same "should have six segments, three queues and three semaphore sets to remove" "6 3 3" \
  "$(for k in shm msg sem; do grep -c "^$k\$" <<<"$before"; done | paste -sd' ')"
if grep -q '^process$' <<<"$before"; then ok "should have a process that outlives the unit"; else fail "should have a process that outlives the unit" "$before"; fi
if grep -q '^path /dev/shm/' <<<"$before" && grep -q '^path /dev/mqueue/' <<<"$before"; then ok "should have files in shared memory and queues"; else fail "should have files in shared memory and queues" "$before"; fi
same "should have objects of each kind of the other runner" "shm msg sem process" "$(grep -xE 'shm|msg|sem|process' <<<"$others" | uniq | paste -sd' ')"
echo 'third-org' > "$RECORDS/gha2"
touch "$BASE/2/left-behind" /var/tmp/left-behind
chown gha2: "$BASE/2/left-behind" /var/tmp/left-behind
# Its home was open to everybody, and runner 1 makes its .cache a link to a
# directory of root's half of the time while it is emptied.
install -d "$D/victim"; echo 'not of any runner' > "$D/victim/file"
as 2 mkdir -p /home/gha2/.cache; as 2 chmod 0777 /home/gha2 /home/gha2/.cache; chmod 0777 /opt/hostedtoolcache-gha2 "$BASE/2"
setsid runuser -u gha1 -- env -C /home/gha2 bash -c "while :; do mv -T .cache .c && ln -s $D/victim .cache; rm -f .cache; mv -T .c .cache; done" >/dev/null 2>&1 & attacker=$!
systemctl start --no-block "$(unit 2)"
within 240 settled second-org
check "should register once it has been emptied" 1 listening second-org
kill -KILL -- "-$attacker"; wait "$attacker" 2>/dev/null
same "should not be led into a directory of root's" "not of any runner" "$(cat "$D/victim/file" 2>&1)"
same "should be closed to the other runner" "" "$(as 1 ls -a /home/gha2 /opt/hostedtoolcache-gha2 "$BASE/2" 2>/dev/null)"
same "should have deleted what was put aside" "" "$(find /home /opt -mindepth 2 -path '*.emptied/*' -prune -print 2>/dev/null)"
left=$(ls -d /home/gha2/.kept "$BASE/2/left-behind" /var/tmp/left-behind 2>/dev/null)
if [[ -z "$left" && "$(cat "$RECORDS/gha2")" == "second-org" ]]; then ok "should leave nothing of the other one"; else fail "should leave nothing of the other one" "${left:-the record says $(cat "$RECORDS/gha2")}"; fi
same "should leave nothing outside of its home either" "" "$(left 2)"
same "should leave everything of the runner beside it" "$others" "$(left 1)"
same "should not take half a name for a path" "not of any runner" "$(cat "$CANARY" 2>&1)"
if runuser -u gha2 -- env DOCKER_HOST="unix:///run/user/$(id -u gha2)/docker.sock" docker version >/dev/null 2>&1; then
  ok "should have its rootless Docker back"
else
  fail "should have its rootless Docker back" "docker version fails"
fi

# What a power cut in the middle of a reset leaves: no home, no tool cache, no
# runtime directory. And a directory where systemd mounts a file.
systemctl stop "$(unit 2)"
as 2 rm -f "$BASE/2/.env"; as 2 mkdir -p "$BASE/2/.env/x"
systemctl start --no-block "$(unit 2)"
within 90 settled second-org
check "should start again after a job left a directory for .env" 1 listening second-org
systemctl stop "$(unit 2)"
systemctl stop "user@$(id -u gha2).service" "user-runtime-dir@$(id -u gha2).service"
echo '-' > "$RECORDS/gha2"
mv -T /home/gha2 "$D/cut-home"; mv -T /opt/hostedtoolcache-gha2 "$D/cut-toolcache"
systemctl start --no-block "$(unit 2)"
within 240 settled second-org
check "should empty it again after a reset that was cut short" 1 listening second-org
same "should have its home back" "gha2 750" "$(stat -c '%U %a' /home/gha2 2>&1)"
if give second-org 2; then check "should work after that" 40 says 2 "JOB $JOB END"; fi

echo; echo "over all of it"
# Every start and end of a job, in the order of their time.
events=$({ journal 1; echo "$emptied_log"; journal 2; } | grep -E '^JOB [0-9]+ (START|END) ' | sort -u | sort -k4,4n)
overlap=$(awk '$3 == "START" { if (open) print open, $2; open = $2 } $3 == "END" { open = "" }' <<<"$events")
if [[ -z "$overlap" ]]; then ok "should never run two jobs beside each other"; else fail "should never run two jobs beside each other" "$overlap"; fi
ends=$(grep -c ' END ' <<<"$events")
if [[ "$ends" == "$GIVEN" ]]; then ok "should finish every job it was given (${GIVEN})"; else fail "should finish every job it was given" "${ends} of ${GIVEN}"; fi
if [[ ! -e "$D/wrong-token" ]]; then ok "should use each token at its own organisation only"; else fail "should use each token at its own organisation only" "$(sort "$D/wrong-token" | uniq -c)"; fi
if ! says 1 second-org && ! says 2 your-org && ! grep -qF your-org <<<"$emptied_log"; then ok "should name no organisation to another"; else fail "should name no organisation to another" "a unit's log has the other name"; fi

systemctl stop "$(unit 1)" "$(unit 2)"
rm -f /usr/local/bin/curl
if (( FAILED > 0 )); then
  echo; printf '%s\n' "$events"; cat "$D/api.log"
  journalctl --no-pager -o short-precise --since "$SINCE" -u gha-places.service -u "$(unit 1)" -u "$(unit 2)" | tail -n 300
  echo; journalctl --no-pager -o short-precise --since "$SINCE" -u "user@$(id -u gha2).service" -u "user-runtime-dir@$(id -u gha2).service" | tail -n 60
  systemctl --no-pager --full status "$(unit 2)" "user@$(id -u gha2).service"
fi
echo; echo "${FAILED} failed"
exit "$(( FAILED > 0 ))"
