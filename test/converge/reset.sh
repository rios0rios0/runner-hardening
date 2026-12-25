#!/usr/bin/env bash
#
# reset.sh - gha-reset against jobs of another runner that work against it while
# it runs, with real users, ids, modes and processes. Run as root in a throwaway
# container (.github/workflows/converge.yaml), never on a host: it creates users
# and empties their homes.
#
#   docker run --rm -v "$PWD:/src:ro" -e RESET_DISPOSABLE=true ubuntu:24.04 \
#     bash /src/test/converge/reset.sh
#
# The script, its libraries and every tool are the real ones. Doubles are systemd,
# Docker, and the constants that say how long to wait. Not here, because a plain
# container may not mount: what mounts do is in test/runtime/reset_test.sh.
#
# Runner 2 is emptied, runner 1 is the neighbour that attacks, runner 3 a victim.
set -uo pipefail

if [[ "${RESET_DISPOSABLE:-}" != "true" || "$(id -u)" != "0" || -e /etc/runner-hardening ]]; then
  echo "reset.sh: only as root in a throwaway container, with RESET_DISPOSABLE=true" >&2
  exit 1
fi

SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
RESET=/usr/local/sbin/gha-reset
RECORD=/var/lib/runner-hardening/registered/gha2
HOME2=/home/gha2; TOOLS2=/opt/hostedtoolcache-gha2; TREE2=/opt/actions-runner/2
FAILED=0
LOG=/root/reset.log

ok()   { printf '  ok  %s\n' "$1"; }
fail() { printf 'FAIL  %s: %s\n' "$1" "${2:-}"; FAILED=$(( FAILED + 1 )); }
same() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1" "expected [$2], got [$3]"; fi; }
as()   { runuser -u "gha$1" -- env -C / bash -c "$2"; }

# reset [<commands>] -> RC, TOOK, and what it said in LOG. With shorter waits.
reset() {
  local start="$SECONDS"
  RC=0
  # In a shell of its own, whose complaint about a killed child nobody needs.
  ( timeout 170 bash -c '. "$1"; OWNER_LIMIT=5; DELETE_LIMIT=20; DOCKER_WAIT=2; eval "$2"; main 2' \
      gha-reset "$RESET" "${1:-:}" > "$LOG" 2>&1; exit "$?" ) 2>/dev/null || RC=$?
  TOOK=$(( SECONDS - start ))
}

# attack <commands> - as runner 1, in the background, until calm
ATTACKS=()
attack() { setsid runuser -u gha1 -- env -C / bash -c "$1" >/dev/null 2>&1 & ATTACKS+=("$!"); sleep 0.5; }
calm()   { local p; for p in "${ATTACKS[@]}"; do kill -KILL -- "-$p"; done 2>/dev/null; wait 2>/dev/null; ATTACKS=(); }

# used - runner 2 has worked for your-org, and is given to second-org
used() {
  as 2 "cd ~ && mkdir -p .cache open && echo secret > .cache/left && echo secret > left"
  touch "$TREE2/left" "$TOOLS2/left"; chown gha2: "$TREE2/left" "$TOOLS2/left"
  echo your-org > "$RECORD"
}
emptied() {
  same "$1" "0 second-org " \
    "${RC} $(cat "$RECORD") $(find "$HOME2" "$TOOLS2" "$TREE2" -name 'left*' | paste -sd' ')"
  if (( RC != 0 )); then cat "$LOG"; fi
}

install_host() {
  local g="$SRC/roles" n
  if ! command -v setfacl >/dev/null; then
    { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq acl; } >/dev/null 2>&1 \
      || { echo "reset.sh: cannot install acl" >&2; exit 1; }
  fi
  for n in systemctl docker logger; do printf '#!/bin/sh\nexit 0\n' > "/usr/local/bin/$n"; chmod 0755 "/usr/local/bin/$n"; done
  install -d /usr/local/lib/runner-hardening /etc/runner-hardening /etc/github-runner/registrations \
    /var/lib/runner-hardening/{registered,rootless} /opt/actions-runner
  install -m 0644 "$g/runner_host/files/lib.sh" "$g/runner_github/files/vendor.sh" /usr/local/lib/runner-hardening/
  install -m 0700 "$g/runner_host/files/runner-diskguard.sh" /usr/local/sbin/gha-diskguard
  install -m 0700 "$g/runner_github/files/gha-reset.sh" "$RESET"
  for n in 1 2 3; do
    useradd -m -s /bin/bash "gha$n"; chmod 0750 "/home/gha$n"
    install -d -o "gha$n" -g "gha$n" -m 0750 "/opt/actions-runner/$n"
    install -d -o "gha$n" -g "gha$n" -m 0700 "/opt/hostedtoolcache-gha$n"
    echo 'the unit as installed' > "/var/lib/runner-hardening/rootless/gha$n.docker.service"
  done
  cat > /etc/runner-hardening/host.env <<'EOF'
RUNNER_FLAVOR="github"
RUNNER_USER_PREFIX="gha"
RUNNER_BASE="/opt/actions-runner"
RUNNER_UNIT="gha-runner"
RUNNER_SBIN_PREFIX="gha"
RUNNER_CONFIG_DIR="/etc/github-runner"
RUNNER_COUNT="3"
RUNNER_TRUST="internal"
RUNNER_WORKER_PATTERN="Runner\.Worker"
RUNNER_WORK_POLICY="wipe"
RUNNER_TOOLCACHE_PREFIX="/opt/hostedtoolcache-"
RUNNER_HOME_SEED=".seeded /srv/seed"
EOF
  local place='GHA_SCOPE="org"\nGHA_REPO=""\nGHA_GROUP_ID="1"\nGHA_LABELS="a"\nRUNNER_NAME_PREFIX="build-01"\n'
  printf "${place}GHA_ORG=\"your-org\"\n" > /etc/github-runner/env
  printf "${place}GHA_ORG=\"second-org\"\nGHA_RUNNERS=\"2\"\n" > /etc/github-runner/registrations/second-org.env
  echo 'GHA_RUNNERS="1 3"' > /etc/github-runner/registrations/main
  echo fixture-token-placeholder | tee /etc/github-runner/pat > /etc/github-runner/registrations/second-org.pat
  echo seed > /srv/seed
  install -d /root/release; echo 'the release' > /root/release/run.sh
  tar -czf /var/cache/actions-runner-2.0.0.tar.gz -C /root/release .
  install -d /srv/victim; echo root > /srv/victim/left; echo root > /srv/victim-file; chmod 0644 /srv/victim-file
  as 3 'echo mine > ~/file; chmod 666 ~/file; chmod 711 ~'
  UID2=$(id -u gha2)
  SUB2=$(awk -F: '$1 == "gha2" { print $2 }' /etc/subuid)
}

install_host
. /etc/os-release
echo "reset.sh on ${PRETTY_NAME}: $(chmod --version | head -1), $(setpriv --version)"

echo; echo "a home that was open to everybody"
used
as 2 'chmod 0777 ~ ~/.cache; mkdir -m 0777 ~/.config'
chmod 0777 "$TOOLS2" "$TREE2"; setfacl -m u:gha1:rwx -m d:u:gha1:rwx "$TREE2" "$HOME2"
# Its .cache is a link to a directory of root's half of the time.
attack 'cd /home/gha2; while :; do mv -T .cache .c 2>/dev/null && ln -s /srv/victim .cache; rm -f .cache; mv -T .c .cache; done'
reset; calm
emptied "should empty it while a neighbour exchanges .cache"
same "should leave root's directory alone" "root" "$(cat /srv/victim/left 2>&1)"
same "should open none of them again" "750 gha2 700 gha2 750 gha2" "$(stat -c '%a %U' "$HOME2" "$TOOLS2" "$TREE2" | paste -sd' ')"
same "should leave no access list" "" "$(getfacl -p "$HOME2" "$TOOLS2" "$TREE2" 2>/dev/null | grep gha1)"
same "should let the neighbour into none of them" "" "$(as 1 "ls -a $HOME2 $TOOLS2 $TREE2 2>/dev/null; cat $HOME2/.seeded 2>/dev/null")"
same "should put the seed in again, as the runner's" "seed gha2" "$(cat "$HOME2/.seeded") $(stat -c %U "$HOME2/.seeded")"
same "should put the Docker unit in again" "the unit as installed gha2" \
  "$(cat "$HOME2/.config/systemd/user/docker.service") $(stat -c %U "$HOME2/.config/systemd/user/docker.service")"
same "should delete all that it put aside" "" "$(find /home /opt /tmp /var/tmp /dev/shm -path '*.emptied*' -mindepth 3)"

echo; echo "a setuid program that a neighbour holds open"
used
as 2 "cp /usr/bin/perl ~/program; chmod 4755 ~/program; chmod 0755 ~"
as 2 "cp /usr/bin/perl /tmp/program; chmod 4755 /tmp/program"
cp /usr/bin/perl "$HOME2/open/of-a-container"; chown "$SUB2:$SUB2" "$HOME2/open/of-a-container"; chmod 4755 "$HOME2/open/of-a-container"
# Runs as runner 2, and stops whatever else runs as it (a walk of gha-reset's).
stopper='$< = $>; while (1) { kill "STOP", -1; select undef, undef, undef, 0.05 }'
hold="exec 7< $HOME2/program 8< /tmp/program 9< $HOME2/open/of-a-container; touch /tmp/held"
attack "$hold; while :; do /proc/self/fd/7 -e '$stopper' & /proc/self/fd/8 -e 'sleep 100' & sleep 0.2; [[ ! -e /tmp/try ]] || break; done
  for f in 7 8 9; do /proc/self/fd/\$f -e 'print \"runs as \$>\n\"' >> /tmp/tried 2>/dev/null; done; touch /tmp/tried; sleep 100"
[[ -e /tmp/held ]] && same "should have the program of the runner's running" "yes" "$(pgrep -u gha2 >/dev/null && echo yes)"
reset
emptied "should end while the neighbour starts it in a loop"
as 1 'touch /tmp/try'; for _ in {1..50}; do [[ -e /tmp/tried ]] && break; sleep 0.2; done
same "should not let it start any more through the open file" "yes " "$([[ -e /tmp/tried ]] && echo yes) $(cat /tmp/tried 2>/dev/null)"
same "should leave no process of the runner's" "" "$(ps -eo pid=,ruid=,euid=,suid= | awk -v u="$UID2" '$2 == u || $3 == u || $4 == u')"
calm; rm -f /tmp/held /tmp/try /tmp/tried
echo "      (it took ${TOOK}s)"

echo; echo "a name that is exchanged between the look at a file and its chmod"
used
as 2 'mkdir ~/open/many; for d in ~/open/many /tmp; do for t in root other; do cp /usr/bin/perl $d/to-$t; chmod 4755 $d/to-$t; done; done'
as 1 'mkdir -m 0777 /tmp/of-1'; as 2 'mv /tmp/to-root /tmp/to-other /tmp/of-1/'
# First on the PATH of find: does what a neighbour would have to be quick for, and
# notes what of the new runner there is by then.
install -m 0666 /dev/null /var/tmp/seen
cat > /usr/local/bin/chmod <<'EOF'
#!/bin/bash
if [[ "$1" == 0 ]]; then
  for f in "${@:2}"; do
    case "$f" in */to-root) to=/srv/victim-file ;; */to-other) to=/home/gha3/file ;; *) continue ;; esac
    rm -f "$f"; ln -s "$to" "$f"
    echo "$PWD ${f##*/} $(ls -d /home/gha2 /opt/hostedtoolcache-gha2 /opt/actions-runner/2/* 2>/dev/null)" >> /var/tmp/seen
  done
fi
exec /usr/bin/chmod "$@"
EOF
/usr/bin/chmod 0755 /usr/local/bin/chmod
reset; rm -f /usr/local/bin/chmod; hash -r
emptied "should empty it all the same"
same "should have exchanged them in both places" "2 2" "$(grep -c '^/home/.gha2.emptied/' /var/tmp/seen) $(grep -c '^/tmp/of-1 ' /var/tmp/seen)"
same "should change neither root's file nor another runner's" "644 root 666 gha3" "$(stat -c '%a %U' /srv/victim-file /home/gha3/file | paste -sd' ')"
same "should have made nothing new by then, which has the same owner" "" "$(cut -d' ' -f3- /var/tmp/seen | tr -d '\n')"
rm -rf /tmp/of-1 /var/tmp/seen

echo; echo "a new tree, while a program of the runner still runs"
# A release with as many files as the real one has, so that a walk takes its time.
mkdir -p /root/release/externals; (cd /root/release/externals && mkdir d{1..60} && for d in d*; do touch "$d"/f{1..50}; done)
tar -czf /var/cache/actions-runner-2.0.0.tar.gz -C /root/release .
install -d -m 0755 /srv/victim-dir; touch /srv/victim-dir/f{1..50}; chmod 0600 /srv/victim-file
victims() { stat -c '%n %a %U' /srv/victim-file /srv/victim-dir /srv/victim-dir/*; cat /srv/victim-file; }
before=$(victims)
# Puts links wherever it gets in: in the place of the version, and of a directory
# that root is about to walk. Notes that it got in while root was still at it.
cat > /srv/exchanger.pl <<'EOF'
use strict; my ($s, $t) = @ARGV; my $i = 0; open(my $r, ">", "/tmp/at-it"); close $r;
while (1) { for my $d ($s, $t) {
  unlink "$d/.runner-version"; symlink "/srv/victim-file", "$d/.runner-version";
  if ($d eq $s && -d "$d/externals") { my $n = "$d/externals/d" . (1 + $i++ % 60);
    if (!-l $n && rename $n, "$n.away") { symlink "/srv/victim-dir", $n; }
    open(my $f, ">>", "/tmp/got-in"); close $f; } } }
EOF
# Started by the reset itself, after its last look at the processes: that one was
# hidden from it, as a program that a neighbour starts in that moment is.
starts='eval "$(declare -f new_tree | sed "1s/^/real_/")"
new_tree() {
  setsid runuser -u gha2 -- env -C / perl /srv/exchanger.pl "$STAGING" "$R" >/dev/null 2>&1 &
  until [[ -e /tmp/at-it ]]; do sleep 0.02; done
  real_new_tree; pkill -KILL -u gha2 perl; rm -f /tmp/at-it
}'
got=""
for _ in {1..10}; do used; reset "$starts"; got+="${RC}$([[ -e /tmp/got-in ]] && echo '(got in)') "; rm -f /tmp/got-in; pkill -KILL -u gha2 perl; done
same "should let it into the staging directory never" "0 0 0 0 0 0 0 0 0 0 " "$got"
same "should leave root's files as they were" "$(cksum <<<"$before")" "$(victims | cksum)"
rm -rf /tmp/at-it

# Doubles that look at the doors at each change of an owner and at each move.
for t in chown mv; do
  cat > "/usr/local/bin/$t" <<'EOF'
#!/bin/bash
s=/opt/actions-runner/.2.staging
if [[ -d "$s" ]]; then echo "${0##*/} $(stat -c '%U %a' "$s" /opt/actions-runner/2 | paste -sd' ')" >> /root/doors; fi
exec "/usr/bin/${0##*/}" "$@"
EOF
  chmod 0755 "/usr/local/bin/$t"
done
rm -f /root/doors; used; reset; rm -f /usr/local/bin/chown /usr/local/bin/mv; hash -r
emptied "should empty it with nobody there as well"
same "should keep both root's and closed at each step" "chown root 700 root 700|mv root 700 root 700" "$(uniq /root/doors | paste -sd'|')"
same "should give all but the version to the runner" "root 644 .runner-version" \
  "$(find "$TREE2" -mindepth 1 ! -user gha2 -printf '%u %m %P\n')"
same "should keep its settings from everybody else" "gha2 600" "$(stat -c '%U %a' "$TREE2/.env")"

echo; echo "the directories that everybody writes to"
used
as 2 'mkdir -m 0777 /tmp/of-2; echo secret > /tmp/of-2/left'
as 1 'mkdir -m 0777 /tmp/of-1; echo mine > /tmp/of-1/file'
as 2 'echo secret > /tmp/of-1/left; chmod 666 /tmp/of-1/left; cp /usr/bin/perl /tmp/of-1/left-program; chmod 4755 /tmp/of-1/left-program; mkdir -m 0777 /tmp/of-1/left-dir'
as 1 'echo mine > /tmp/of-1/left-dir/file'
chown "$((SUB2 + 5))" "$(as 1 'mktemp /tmp/of-1/left-layer.XXXX')"
attack 'cd /tmp/of-2; i=0; while :; do echo x > "n$((++i))"; done'
attack 'cd /tmp/of-1; mkdir -p ~/kept; i=0; while :; do ln left ~/kept/$((++i)); ln left more; mv -f more left; done'
reset; calm
emptied "should end while a neighbour writes into an open directory and links an open file"
echo "      (it took ${TOOK}s)"
same "should leave nothing of the runner's but a closed shell" "/tmp/of-1/left-dir 0" "$(find /tmp /var/tmp /dev/shm \( -uid "$UID2" -o -uid "+$((SUB2 - 1))" -uid "-$((SUB2 + 65536))" \) -printf '%p %m\n')"
same "should leave the neighbour's files" "mine mine" "$(cat /tmp/of-1/file /tmp/of-1/left-dir/file | paste -sd' ')"
same "should let nobody read a file through another link" "" "$(as 1 'cat ~/kept/* 2>/dev/null | head -1')"
rm -rf /tmp/of-1 /home/gha1/kept

echo; echo "processes by any of their ids"
used
setsid setpriv --reuid="$((SUB2 + 100))" --regid="$((SUB2 + 100))" --clear-groups sleep 300 & disown
# setresuid of x86_64, the one architecture of these hosts: only the saved id is
# the runner's, and pgrep finds that one by neither of its questions.
setsid perl -e 'syscall(117, $ARGV[0] + 0, $ARGV[0] + 0, $ARGV[1] + 0) == 0 or die; sleep 300' "$(id -u gha3)" "$UID2" & disown
as 2 'setsid sleep 300 &'
sleep 0.5
running() { ps -eo ruid=,euid=,suid= | awk -v u="$UID2" -v s="$SUB2" '$1 == u || $2 == u || $3 == u || ($1 >= s && $1 < s + 65536)' | wc -l; }
same "should have one of each kind" "3" "$(running)"
reset; emptied "should empty it"
same "should end all three" "0" "$(running)"

echo; echo "a reset that is killed at each of its steps"
got=""
for step in stop_everything end_own_mounts put_aside put_tree_aside forget_crashes empty_shared close_aside delete_aside \
            new_dir seed_home new_tree start_again sync mktemp chown; do
  used; as 2 "echo secret > /tmp/left"
  # Killed as it begins, and once more in the middle of whatever follows.
  reset "$step() { kill -KILL \$\$; }"
  got+="${RC}/$(cat "$RECORD")"
  reset "mv() { command mv \"\$@\"; [[ -e /root/second ]] || { touch /root/second; kill -KILL \$\$; }; }"
  rm -f /root/second
  reset
  [[ "$RC" == 0 && "$(cat "$RECORD")" == second-org && -z "$(find "$HOME2" "$TOOLS2" "$TREE2" /tmp -name 'left*')" \
     && "$(cat "$TREE2/run.sh")" == "the release" && -e "$HOME2/.seeded" \
     && -z "$(find /home /opt /tmp -mindepth 3 -path '*.emptied*')" ]] || got+="(${step}: rc ${RC})"
  got+=" "
done
same "should finish at the next start, wherever it was" "$(printf '137/- %.0s' {1..15})" "$got"

echo; echo "${FAILED} failed"
exit "$(( FAILED > 0 ))"
