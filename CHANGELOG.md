# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.3.0] - 2026-12-30

### Added

- added `runner_github_more_registrations`, which gives chosen runners of each host to a further organisation or repository with that organisation's own admin PAT, so a company with two organisations can build on the same hosts; `gha-jitconfig`, `gha-jitreap`, the janitor and `gha-admin verify`, `diagnose` and `reap` each use the registration and PAT of the runner at hand, and `playbooks/rotate_github_pat.yaml` takes `runner_github_rotate_registration` to rotate one of those PATs
- added `runner_memory_limits`, a map from a runner number to MB that holds that runner and its containers to a memory limit of its own, below `runner_slice_ceiling`, its guaranteed share and the `CODEQL_RAM` its jobs see, so a runner added to a host never takes the memory of the others; the runners without a limit share what it gives up
- added `runner_places`, the number of jobs a host runs at a time whichever organisation sent them: each registration has one runner in each place, the `gha-places` service takes the others of a place out of their queues while one works, a job that was handed over meanwhile waits in a job-started hook, and `runner_place_turn` makes the organisations take turns; `runner_heavy_runners` and `runner_memory_limits` then name places
- added a check that stops the converge of a host with several registrations, before it changes anything, when others than root can write in `/`, `/home` or `/opt`: a job could then exchange the directories of another runner, and `gha-reset` refuses to empty one there

### Fixed

- fixed a converge that stops between a new file and the restart it asks for leaving an idle runner on the old definition for one more job: the next converge now compares when each runner started with when its files were installed, through the new `gha-admin restart-idle --outdated`
- fixed a dry run (`--check`) that ended with an error on a host without all of its runners yet, such as a fresh one, one whose `runner_count` grows or one that gets `runner_places`: two steps asked for the uid of a user that only a real converge creates
- fixed a runner whose registration is refused, which tried again every few seconds for ever and used up the API requests its account shares: a start that fails before the runner runs now counts toward the wait of 10 seconds to 5 minutes, counted from the last failure, on both flavours; a drain, or a restart of a runner that is up, forgets that count, so a repaired runner does not wait again, neither for a converge nor each time its place is taken; the janitor reports a runner that keeps failing as down, and `verify` only warns about one that is up again but has not run a job yet
- fixed runners that change their organisation on a real host: `gha-reset` ran among the mounts that systemd makes for the unit, where the home is one, so it refused to empty the runner and the runner never registered again; a reset that was cut short, or a job that left a directory for `.env`, no longer keeps the unit from starting

### Removed

- removed `CPUAccounting=` from the old runner slice, which does nothing on a supported host and which systemd `258` and later, as on Ubuntu `26.04`, warn about each time they read the unit

### Security

- fixed a converge that installs a runner or agent tree giving the directory to its user before all in it had changed its owner: a process that user still had could put a link in the way and be handed a file of root's, so the directory now stays closed until root is done in it
- fixed a runner that moves to another organisation or repository keeping the home, tool cache, tree, Docker data and temporary files of the one before: it now gets a new home, tool cache and tree before it registers there, with `runner_home_seed` and without `runner_home_keep_extra`, and does not register when it cannot be emptied, and the runners of a further registration are emptied once after this upgrade, because nobody knows whom they worked for
- fixed organisation names in the arguments of `curl` and `logger`, which every job on the host can read, and file names with a line break that the disk guard never evicted and that `gha-admin diagnose` and `audit` took for two

## [1.2.0] - 2026-12-23

### Added

- added `.github/CODEOWNERS` naming `@rios0rios0` the code owner of every path, so the code-owner review the default branch requires needs the owner's approval

## [1.1.3] - 2026-12-16

### Fixed

- fixed the memory policy so that one cap holds all of CI: each runner unit now runs in its own user's slice, where its bare steps and its rootless containers share one per-runner budget, and a new `user.slice` drop-in (`10-<sbin>-aggregate.conf`) caps every runner and every container together, where before only the runner units were capped in aggregate and CI could use that cap plus every runner's container ceiling, which on 12 GB, 6 vCPU hosts running two or three runners let the global OOM killer take processes of jobs on other runners; a converge applies the new cap at once and moves each runner at its next restart, the old runner slice (`gha.slice`, `azp.slice`) keeps capping a runner until then and is empty once every runner has restarted, to be removed in a later release, and `verify` and `diagnose` now report each runner's slice and `user.slice`'s cap
- fixed three checks of the admin tool that piped `id -nG` and `modinfo` into `grep -q` under `pipefail`: an early match could end the writer with SIGPIPE and fail the check, which ShellCheck 0.12 reports as SC2337

## [1.1.2] - 2026-12-09

### Changed

- refreshed `AGENTS.md` and `.github/copilot-instructions.md`: the Copilot test list now names `test/ansible/agent_json.yaml` and `test/ansible/unpack.yaml`, and `AGENTS.md` merged its duplicated variable and unit-setting rules
- updated the shared ignore rules of `rios0rios0/pipelines` in `.gitignore`

## [1.1.1] - 2026-11-18

### Fixed

- fixed a fresh pipeline agent failing to register: the agent package's `./` entry gave the existing 0700 staging directory its own mode (0775), and `azp-register` refused it as not a fresh unpack; both vendor roles now unpack with `--no-overwrite-dir`, which also keeps the GitHub runner's staging copy root-only while it fills, and `test/ansible/unpack.yaml` runs each role's own unpack options against a package shaped like the real ones

## [1.1.0] - 2026-11-17

### Added

- added opt-in DNS resilience for self-hosted CI runner hosts to the `runner_host` role: `runner_dns_servers` gives systemd-resolved upstream resolvers that it asks in parallel with the ones the network gives the host, which stay in place, `runner_dns_fallback_servers` sets `FallbackDNS=`, `runner_dns_stale_retention_sec` keeps names already resolved answering from the cache while no upstream answers (systemd 254 or later; an older host is warned and gets the rest), and `runner_dns_cache` sets `Cache=`. With none of them set the role writes nothing, and it restarts systemd-resolved only when its drop-in changes

## [1.0.0] - 2026-11-16

### Added

- added `runner_extra_packages`, `runner_extra_apt_repositories` and `runner_extra_binaries`, so the tools a project expects its jobs to find are installed system-wide and root-owned, from a signed apt repository or a release download checked against its SHA-256, instead of by hand into a home every job can write
- added Azure Pipelines support with the `runner_azure_devops` role: one job per agent process (`run.sh --once`) under the same disk guard, restart backoff, slice and rootless Docker as GitHub runners; adoption of agents that are already registered, which needs no PAT; fresh registration with the PAT passed as `VSTS_AGENT_INPUT_TOKEN`, never as an argument; and an `lru` work policy that keeps each pipeline working directory between jobs and evicts the stale ones
- added the `converge` workflow, which converges both playbooks twice on a disposable GitHub-hosted VM and fails unless the second run changes nothing
- added the `runner_github` role, which converges a host the shell installer set up without renaming its users, units or caches: `/etc/github-runner/env` keeps its exact format, so the shell installer from `0.1.0` stays a working rollback, and a runner tree is replaced, after draining only that runner, when its release changes and never otherwise
- added the `slice_ceiling` key (`GHA_SLICE_CEILING`): `heavy` lifts the memory ceiling of runners 1..`heavy_runners` from 85% of what the box has left after its reserve to the whole `gha.slice` budget, and `all` lifts every runner, so a job too large for the usual ceiling (one compile of a very large package) is no longer OOM-killed with the slice's last gigabytes unused. `none`, the default, keeps every ceiling as it was, and the slice still caps all runners together
- added the Ansible collection `rios0rios0.runner_hardening`, which replaces the shell installer: a vendor-neutral `runner_host` role (per-runner users, rootless Docker, the hardened unit, slice and resource policy, disk guard, janitor, reboot guard and the retirement of surplus instances) called by one role per CI vendor, plus playbooks to converge, verify, diagnose, drain and uninstall

### Changed

- changed every runtime script from a heredoc inside the installer into a static file that sources `/usr/local/lib/runner-hardening/lib.sh`, so ShellCheck lints it and a test suite drives it against scratch trees; the restart backoff is one shared definition instead of functions spliced in with `declare -f`
- changed the busy check to look only inside the runner unit own cgroup, so a process a job leaves behind can no longer hold off a reboot or a drain, and made a converge that lowers a runner memory limit drain that runner first, so a policy change never OOM-kills a job in flight
- changed the reboot guard to judge whether a runner is busy from its own worker process instead of the GitHub API, so it needs no PAT and serves Azure Pipelines agents too; its journal tag is now `<prefix>-reboot-if-idle`
- made `--check --diff` complete on a host that has no runner users yet, changing nothing, so a dry run is the first step of every migration

### Fixed

- fixed `--check` failing on a first converge that installs `runner_extra_binaries`: a dry run creates no download cache, so the download into it is now skipped until a real run has created it
- fixed a converge failing on a host where an apt source for a repository in `runner_extra_apt_repositories` was already added by hand: apt refused every source over the two `Signed-By` values, so any other file naming a repository this role writes is now moved aside to `/var/lib/runner-hardening/apt-sources-moved-aside` first
- fixed container jobs on Azure Pipelines agents under rootless Docker: the agent runs a step as `docker exec -u <its own uid>`, which rootless Docker maps to a subordinate uid that owns nothing of the agent's, so a step could read neither its task key, nor the checkout, nor a `Cache@2` restore; the first `docker` on every agent's `PATH` now runs that one call as container root, the agent's own user, and every agent's unit tells it not to stat or mount the root Docker socket a rootless box does not have
- fixed Docker CE failing to install over the distribution own Docker packages (`docker-compose-v2` ships the same `docker-compose` plugin file): on a dedicated host the packages Docker install guide lists as conflicting are now removed first
- fixed the adoption of a real Azure Pipelines agent stopping at discovery: the agent writes `.agent` and `.credentials` as UTF-8 with a byte-order mark, which Python JSON parsing (`from_json`) rejects, so every task that parses them now strips it first
- fixed the byte-order mark the agent writes at the start of `.agent` breaking the converge summary, the registration record and `azp-admin diagnose`, as it had broken adoption
- fixed the old rootful daemon socket file surviving the dismantle: a stopped socket unit leaves `/run/docker.sock` behind, `root:docker` though nothing answers on it, so it is now removed with the rest of the rootful stack

### Removed

- **BREAKING CHANGE:** removed `harden-gha-runners.sh`, `fleet.sh` and `fleet.conf.example`: hosts are converged by the collection playbooks, a fleet is an Ansible inventory instead of `fleet.conf`, and `git checkout 0.1.0` keeps the shell installer available as a rollback

### Security

- kept a job from leaving code behind for the jobs after it: with `runner_trust: untrusted` the disk guard restores a root-owned copy of the runner rootless Docker unit before every job, and the single-use JIT configuration now reaches the runner in `ACTIONS_RUNNER_INPUT_JITCONFIG` instead of on its command line
- kept every credential away from what a job can write: a fresh Azure Pipelines registration runs only in a pristine, root-owned unpack of the verified agent package, an agent is removed by the ids recorded when it was registered instead of by its job-writable `.agent`, root never reads a file under a runner home or tree through a link a job could have planted, `--diff` never shows such a file, and a PAT is written through `stdin` so no temporary copy of it is left on the host
- moved the per-job wrapper out of the runner tree a job can write into a root-owned `/usr/local/libexec/runner-hardening`, so a job can no longer rewrite the wrapper the next job runs, and made every trust value other than exactly `internal` get the full reset between jobs

## [0.1.0] - 2026-11-04

### Added

- added `.github/copilot-instructions.md` so GitHub Copilot Chat gets the same architecture map and repository conventions that `CLAUDE.md` already gives Claude Code
- added `fleet.sh --no-pat`, which sends no admin token and lets each host reuse the one it already stores at `/etc/github-runner/pat`. a re-deploy of already-registered machines converges on the credential they hold: every unattended run reads it through `load_config`, whichever mode; the wizard's own "reuse the stored PAT" prompt is what an interactive run on the box uses -- no copy of the admin token is needed on the machine driving the fleet. It is rejected alongside `--pat-file`, and warns on modes that never send a PAT
- added `fleet.sh`, which runs any installer mode across every machine in `fleet.conf` over SSH in parallel, with per-host logs and a pass/fail summary. The installer and the per-host answers travel on the connection stdin into a 0700 staging directory, so no credential ever appears in a process list on either side
- added `GHA_COUNT=auto`, which sizes the runner count from the box's own CPU and RAM instead of prompting. This is what makes an unattended install possible on a machine whose capacity the caller does not know
- added `harden-gha-runners.sh`, a self-contained installer that turns a raw Ubuntu box into a hardened GitHub Actions runner host: one unprivileged user per runner with no `sudo` and no `docker` group, rootless Docker per user, ephemeral JIT registrations with a fresh workspace per job, hardened systemd units, and a capacity-derived memory and CPU policy
- added `unzip` to the packages installed on every runner host. `actions/cache`, `actions/download-artifact` and every action shipping a `.zip` release shell out to it, and a fresh Ubuntu server image does not have it -- without it those steps failed mid-job with a bare `unzip: command not found`
- added a CodeQL memory budget: every runner now exports `CODEQL_RAM`, which `codeql-action` prefers to its own estimate of the whole machine less 1 GB. `GHA_CODEQL_RAM` (`codeql_ram` in `fleet.conf`) takes `auto` (the default: what one heavy job can take while each other runner keeps 1 GB, never above a runner's own ceiling), a number of MB, or `off` to let CodeQL size itself
- added a disk check to `verify`, which now warns once the disk holding the runners' caches passes the 75% soft threshold and fails past the 90% hard threshold -- a box one large job away from failing every job with `ENOSPC` used to pass every check. `diagnose` now reports each runner's home and tool-cache size and the disk guard's latest actions
- added an OOM-kill count to `verify`: no unit result records a kill any more, so it reads the kernel log and warns on any job process killed in the runners' units or slices in the last 24 hours
- added heavy runners: the first `GHA_HEAVY_RUNNERS` runners on each box (`heavy_runners` in `fleet.conf`, default `1`) also register with the label `heavy`, so a workflow that sends its CodeQL analysis to `[self-hosted, heavy]` never has more of them on one box than that. An analysis sizes itself from the whole machine and fills its runner's memory ceiling, so two on one box overran `gha.slice` and the kernel killed one of them
- added the `.github/skills/code-review/SKILL.md` Copilot review skill so pull-request reviews here judge changes against the ephemeral-loop invariant, the secret-in-argv rule, and the cross-file sync lists
- added the `checks` workflow, so pull requests here run the shared `code-check > quality:basic-checks` gate (rebase status and the changelog rule) that every repository with a language pipeline already gets as that pipeline's first job. This repository has no build to attach it to, so it had no changelog enforcement at all — which is how the weekly configuration and documentation refresh hand-edited a generated `CHANGELOG.md` across the fleet before anything objected
- added Ubuntu `26.04` to the tested-on list, verified by `verify` passing on a live four-host fleet running kernel `7.0.0`

### Changed

- changed the delay before a runner registers again after its job from 10 seconds to 1. Every job ends in a restart, so the delay sat between every two jobs a runner takes and was most of the gap, idle time while queued jobs waited; a runner whose starts keep failing is still held back by the 10-second-to-5-minute backoff in `gha-jitconfig`
- changed the installer to refuse, rather than guess, when an unattended run finds more than one over-privileged user. Picking the menu's first option would lock an arbitrary account out and kill its processes; it now names the candidates and asks for `GHA_OLD_USER`
- changed the wizard to stop prompting for the old over-privileged user when a run is unattended and the scan found nothing to de-privilege -- it was reaching for a terminal an SSH-driven run does not have, to ask a question with exactly one possible answer
- corrected the heredoc-escaping rule and the stale `CLAUDE.md` pointers in `.github/copilot-instructions.md` and the code-review skill, and condensed the reasons `AGENTS.md` copied from code comments
- documented that an SSH agent holding more keys than `sshd`'s `MaxAuthTries` (6 by default) exhausts the attempt budget before the right key is offered, failing every host with `Too many authentication failures` even when the key is installed -- pin the identity with `IdentitiesOnly`
- moved the agent instructions from `CLAUDE.md` to `AGENTS.md`, keeping a `CLAUDE.md` that imports it
- re-wrapped the secret-hygiene bullet of the `code-review` skill to the fleet-standard five-line form the weekly refresh prescribes, without changing a word of it
- refreshed `CLAUDE.md` so the tests section lists the `runner_state_between_jobs` health-gate function the suite now exercises and corrects the bootstrap case count
- switched the 3 hand-written `chlog new` examples in `CLAUDE.md`, `.github/copilot-instructions.md`, and `CONTRIBUTING.md` to a single-quoted body argument, so a body carrying backticks is not command-substituted by the shell

### Fixed

- fixed `fleet.sh` inventing answers for keys `fleet.conf` never mentions. It substituted `scope=org`, `group_id=1`, `trust=internal`, `runners=auto`, `old_user=none` and a derived label set, then sent them -- harmless while the installer discarded them, but an override once it stopped. An omitted key is now not sent at all, so the host keeps what it has; most importantly a box registered as `untrusted` can no longer be silently flipped to `internal`, which would stop it wiping Docker state between fork-PR jobs
- fixed `fleet.sh` reporting a configuration error and then installing anyway. Every check in `build_env` ends in `die`, but `build_env` was only ever called inside a command substitution, where `exit` ends the subshell and nothing else -- so a bad `trust`, `scope`, `group_id`, `runners` or a missing `org` printed its message, the run announced "configuration valid for all N host(s)", and the offending host was shipped an empty environment file while every other host was installed. The output is now assigned, which propagates the failure and stops the run before anything is contacted
- fixed `fleet.sh` warning about a `repo` set without a `scope` on modes that never send answers, and reworded it: the key is ignored unless the host is already stored as `scope = repo`, not merely when it has no stored scope
- fixed `fleet.sh` writing diagnostics into the environment file it ships to each host. `warn` printed to stdout, and `build_env`'s stdout is that file -- so a `fleet.conf` setting `repo` without `scope` put the warning text where the remote shell sourced it, producing `command not found` in the host's log while the operator saw nothing. `warn` now goes to stderr like `err`, and a test pins that the file contains nothing but `export` lines
- fixed `GHA_PAT` being overwritten by `/etc/github-runner/pat`, which made it impossible to replace a stored credential with an install. A supplied token now wins, and the stored one is used only when the caller sends none -- which is what `fleet.sh --no-pat` relies on
- fixed `make setup`, `make lint` and `make sast` on a fresh clone. The gate targets come from the shared pipelines checkout, which a new contributor does not have, so `make lint` died with `No rule to make target 'shellcheck'` and `make setup` -- the first command `CONTRIBUTING.md` asks for -- did not exist at all, because it is defined in the very file that was missing. The `Makefile` now bootstraps that checkout itself and explains what to run when it is absent
- fixed `reconfigure` overwriting stored answers on an unattended run. It is not gated on a stored configuration, so it never loaded one -- and once `ask`/`ask_menu` gained unattended defaults, every key `fleet.conf` omitted was answered from scratch: a host stored as `untrusted` came back `internal` and stopped wiping Docker state between jobs. Both modes now load the stored answers as a baseline whenever the run is unattended, while an interactive `reconfigure` still re-asks everything
- fixed `trust = untrusted` runners keeping their home directory and hosted tool cache from one job to the next, although the setting promised to wipe state between jobs: a fork PR could leave a `~/.gitconfig` hook, a Docker CLI plugin or credential helper, a user unit or a poisoned build cache for the next job to run. `gha-diskguard` now resets an untrusted runner in full before every job, from the root-owned `ExecStartPre` rather than the job-writable wrapper: its workspace, every Docker container (running ones included), image, volume and build cache, its tool cache, and its home down to what the rootless daemon needs. That set is narrower at every trust level too: a reset keeps only the daemon's user unit, the link that enables it and its data root -- no longer `~/.docker`, the rest of `~/.config/systemd` or the login-shell dotfiles. The README's limits now name what no reset reaches: the runner's own install tree, and processes a job starts through its user's service manager
- fixed `verify` failing on a perfectly healthy host. These runners are ephemeral, so the unit exits after every single job and `Restart=always` brings it back a few seconds later with a fresh registration -- a window `systemctl is-active` reports as `activating`, which the check read as a fault: it printed the unit as broken, dumped the journal and exited non-zero for a runner that had just finished a job successfully. With runners cycling constantly that window was hit often enough to make `./fleet.sh verify` useless as a health gate. An auto-restart whose last run succeeded is now reported as healthy and counted as up by the GitHub-side cross-check, so the "live restart loop" heuristic no longer misfires; an auto-restart after a failed run, an inactive unit and a failed unit all still fail exactly as before
- fixed `warn` and `err` colouring their output based on whether stdout is a terminal when they write to stderr. Redirecting only stderr wrote escape sequences into the file, and redirecting only stdout stripped them from a terminal that could show them
- fixed a re-install aborting on a box that was serving jobs. `phase_stop_existing` only ever removed the old-style `actions.runner.*` services, so this project's own `gha-runner@*` units kept executing straight through the destructive phases -- a live job writing into `_work` raced `rm -rf`, which exited "Directory not empty" and, under `errexit`, killed the install on a half-converged host. A re-install now drains first: each runner finishes the job it is on and is then stopped, bounded by `GHA_DRAIN_TIMEOUT` (default 30 minutes), and an EXIT trap puts the runners back if anything later fails. `phase_wipe` also retries and warns instead of dying when a tree cannot be removed
- fixed a test that could hang the suite. It relied on `ensure_tty` failing but only redirected stdin, and `ensure_tty` falls back to `/dev/tty` -- the controlling terminal, which a command substitution inherits regardless. It passed in CI and blocked forever on a developer machine, with the prompt swallowed by the surrounding redirection. The probe now runs detached under `setsid`
- fixed an interactive install asking "Proceed?" twice when the operator declines to reuse the stored configuration. `wizard` already ends in `confirm_plan`, and the dispatch called it again -- with the default `n`, so a reflexive Enter aborted a run that had just been confirmed, after the environment file was written
- fixed an interactive install using caller-supplied answers for the run and then discarding them. `save_config` is reached only from `wizard`, so answering "Reuse it?" applied a `GHA_PAT` or `GHA_LABELS` from the environment without writing either back. For the credential that is worse than cosmetic: the runners registered on the new token while `/etc/github-runner/pat` kept the old one, and `gha-jitconfig` reads that file on every job start. The shortcut is no longer offered when the caller supplied anything
- fixed an OOM-killed job process taking its whole runner down: the runner unit now sets `OOMPolicy=continue`, so only the killed step fails, as killed (exit code 137), and the job ends as a failure. With systemd's default of `stop` the job logged "The runner has received a shutdown signal", which read as if someone had stopped the runner, and was reported as cancelled when the killed process sat below the step, such as a compiler or an extractor
- fixed an unattended install dying on any answer the caller did not supply. `ask` and `ask_menu` called `ensure_tty` even when a default was passed, so once `fleet.sh` stopped inventing values a first-time `install` failed with `no terminal available` for every key `fleet.conf` omits -- `group_id` among them. Both now take their default when `GHA_YES` is set, and `choose_runner_group` falls back to group 1 with a warning. This cannot overwrite anything: it is reached only on a host with no stored answer
- fixed declining "Reuse it?" on an interactive install silently keeping the stored PAT. `load_config` had already read it, so unsetting only the answers left the credential in place and skipped the wizard's own question about it
- fixed every healthy runner idling for five minutes before each job. The unit used systemd's `RestartSteps`/`RestartMaxDelaySec` to slow down crash loops, but systemd counts every automatic restart and an ephemeral runner restarts after every job, so once a runner had finished six jobs it waited the full `RestartMaxDelaySec` before registering for each next one -- every restart measured on a live host waited 300 s. The backoff now lives in `gha-jitconfig` and applies only to cycles that ran no job, judged by the `_diag/Worker_*.log` the runner writes per job rather than by the exit status, which the runner's `run-helper` sets to 0 even on a terminated error: a healthy runner registers again 10 s after its job, a failing one waits 10 s doubling to 5 min, and a stop somebody asked for never counts. `verify` now fails a runner whose last three starts ran no job, and `diagnose` shows the count
- fixed every install that met a new runner release leaving the previous release tarball in `/var/cache` for good, about 220 MB each time; only the current one is kept
- fixed four more health checks that counted a runner between jobs as down. `rotate-pat` was the one that mattered: it restarts the units, waits 8 seconds and then requires every one to be active, so a runner that picked up and finished a job inside that window failed the rotation on a fleet whose new token had just worked. The daily janitor logged `RUNNERS DOWN` naming healthy runners and blaming an expired PAT, and `sandbox-relax` / `sandbox-off` under-reported how many runners came back
- fixed jobs failing with `make: command not found` or `ensurepip is not available` on hosts whose image lacks those tools: the installer now installs `make`, `python3` and `python3-venv` with its other prerequisites
- fixed jobs failing with `No space left on device` while the disk had room. Ubuntu 26.04 mounts `/tmp` as a tmpfs sized at half the RAM, and each runner's private `/tmp` is only a directory on it, so every runner on a box shared one small RAM disk that a few concurrent test suites filled. Each runner now sets `TMPDIR=/var/tmp`, which is just as private and wiped after every job, but on disk. `verify` now reports that disk too, and says so when it is a separate `/var` with no runner cache for the disk guard to free
- fixed lowering `runners` leaving the runners above the new count enabled: they came back at the next boot with fresh registrations and kept their users, homes and tool caches. `install` now retires them completely, and `uninstall` no longer leaves a failed `user@<uid>.service` behind for each runner it removes
- fixed runner hosts filling their disk until jobs failed with `No space left on device`. With `trust = internal` every runner keeps its home directory and its hosted tool cache from one job to the next, each runner holding its own copy, and nothing ever pruned either: the janitor trimmed only Docker, once a day, a small share of the growth. A new `gha-diskguard` runs before every job, while the runner is still unregistered and so guaranteed idle, and once the disk passes 75% frees space from that runner's own caches, cheapest loss first: a leftover workspace, then tool versions and caches no job has read in 7 days, then its Docker store, its whole tool cache, and last everything in its home the installer did not put there, stopping as soon as the disk is back under the threshold. Every deletion runs as the runner user, so a symlink a job plants cannot make it delete anything the job could not
- fixed the `repo`-without-`scope` warning firing twice per host. It lived in `build_env`, which runs once to validate and once to build the bootstrap that is sent; it is a configuration check, so it now runs once in the validation pass before anything is contacted
- fixed the comment rule documented in `fleet.conf.example`, which claimed only a whole line could be a comment while the parser also strips a `#` or `;` that follows whitespace on a value line -- the behaviour the example file relies on for its own trailing notes
- fixed the installer silently ignoring every answer it was given. `load_config` sourced `/etc/github-runner/env` over the caller's environment, and the install dispatch runs it inside an `&&` chain for its side effect -- so an already-configured host reported success while keeping its old labels, runner count and group. The stored file is now a default: caller-supplied `GHA_*` values win, anything not supplied still falls back to the file
- regenerated 2 hand-written changelog fragments with `chlog new`, keeping their kind and body, so the filename prefix and the `time` field come from chlog's own clock like every other fragment's

### Removed

- removed the `ManagedOOM*` policy from `gha.slice` and the runners' user slices, and the attempt to enable `systemd-oomd`. It is a separate package that a server install lacks, so the policy never acted, and where it does run it SIGKILLs a runner's whole unit, which GitHub reports as a lost runner

### Security

- kept the admin PAT out of every process argument list. `curl` was receiving it as a literal `-H "Authorization: Bearer ..."`, and `/proc/<pid>/cmdline` is world readable -- so for the life of each request any unprivileged account on the box, including the runner users the installer itself creates, could read the admin token out of the process list. All seven call sites (the installer, `gha-jitconfig`, `gha-jitreap`, `gha-janitor` and `gha-reboot-if-idle`) now pass the header with `-H @file` from a 0600 temp file removed by an EXIT trap

