#!/bin/bash
#
# Launch GitX for real-world inspection and leave it running.
#
# This is the manual counterpart to the XCUITest harness: it reproduces the
# same deterministic launch environment the UI tests use, so what you observe
# by hand matches what CI observes. It also starts an os_log stream before the
# app launches, so startup logging is never missed.
#
# The generated repository and isolated preferences live in session-owned
# scratch. An active verification profile puts that scratch on its volume.
# Pointing --repo at a protected location can require macOS consent.
#
# Usage:
#   scripts/run_app.sh                          # build, launch on a fresh fixture
#   scripts/run_app.sh --no-build               # relaunch without rebuilding
#   scripts/run_app.sh --m3 review              # deterministic Milestone 3 journey
#   scripts/run_app.sh --repo /tmp/some-repo    # open an existing repository
#   scripts/run_app.sh --repo /tmp/some-repo --preserve-git-environment
#                                             # preserve caller identity, dates, signing, authentication, and helpers
#                                             # always clear repository/storage selector variables
#   scripts/run_app.sh --stop                   # terminate app and log stream
#
# Milestone 2 scenarios: push-create, existing-pull-request, exact-checkout,
#                        deep-link, deep-link-no-checkout, staging-create, sync-fork
# Milestone 3 scenarios: review, suggested-change, lifecycle, merge,
#                        queue-delete, post-merge

set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
# A selected repository owns storage, regardless of preserved caller identity.
for gitx_repository_selector in GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
    GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH GIT_NAMESPACE; do
    unset "$gitx_repository_selector"
done

if [[ "${GITX_GUARDED_ENTRY:-}" != "$root/scripts/run_app.sh" ]]; then
	exec python3 "$root/scripts/workflow_session.py" guard "$root/scripts/run_app.sh" "$@"
fi
unset GITX_GUARDED_ENTRY
cd "$root" || exit 2

app_bundle="$root/build/GitX.app"
session_dir=$root/build/Logs/run-app
log_file=
stdout_file=
app_pid_file=$session_dir/app.pid
log_pid_file=$session_dir/logstream.pid
session_file=$session_dir/session.txt
last_session_file=$session_dir/last-session.txt
scratch_record=$session_dir/runtime-scratch.json

repository=
fixture_name=gitx-fixture
milestone2_scenario=
milestone3_scenario=
should_build=1
reset_tcc=0
stop_only=0
log_level=info
ready_timeout=30
preserve_git_environment=0

while (( $# )); do
	case "$1" in
		--repo)
			repository=${2:-}
			shift 2 || exit 2
			;;
		--preserve-git-environment)
			preserve_git_environment=1
			shift
			;;
		--fixture)
			if (( $# < 2 )); then
				echo "--fixture requires a fixture name." >&2
				exit 2
			fi
			fixture_name=$2
			shift 2
			;;
		--m2)
			milestone2_scenario=${2:-}
			shift 2 || exit 2
			;;
		--m3)
			milestone3_scenario=${2:-}
			shift 2 || exit 2
			;;
		--log-level)
			log_level=${2:-}
			shift 2 || exit 2
			;;
		--timeout)
			ready_timeout=${2:-}
			shift 2 || exit 2
			;;
		--no-build)
			should_build=0
			shift
			;;
		--reset-tcc)
			reset_tcc=1
			shift
			;;
		--stop)
			stop_only=1
			shift
			;;
		-h|--help)
			# Print the header comment block, however long it grows.
			awk 'NR == 1 { next } /^#/ { sub(/^#[[:space:]]?/, ""); print; next } { exit }' "$0"
			exit 0
			;;
		*)
			echo "Unknown option: $1" >&2
			exit 2
			;;
	esac
done

if (( preserve_git_environment )) && [[ -z "$repository" || -n "$milestone2_scenario" || -n "$milestone3_scenario" ]]; then
	echo "--preserve-git-environment requires --repo and cannot be used with generated scenario fixtures." >&2
	exit 2
fi

# A pid file can outlive its process, and the kernel reuses pids, so only a
# pid whose executable and start time still match what this script started may
# be killed.
# Waits for the process to exit so a relaunch never races the dying instance.
process_start_time() {
	local pid=$1
	ps -p "$pid" -o lstart= 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# Publish a record only once it is complete. An interruption or a failed write
# leaves the previous record or none, never a partial one that names no process.
# Standard input is the record's content.
write_record() {
	local destination=$1 temporary
	if [[ -L "$destination" || ( -e "$destination" && ! -f "$destination" ) ]]; then
		echo "Refusing to replace $destination: it is not a regular file." >&2
		return 1
	fi
	temporary=$destination.partial.$$
	if cat >"$temporary" && mv -f -- "$temporary" "$destination"; then
		return 0
	fi
	rm -f -- "$temporary"
	echo "Could not publish $destination." >&2
	return 1
}

write_pid_file() {
	local pid_file=$1 pid=$2 start_time
	start_time=$(process_start_time "$pid") || return 1
	[[ -n "$start_time" ]] || return 1
	printf '%s\t%s\n' "$pid" "$start_time" | write_record "$pid_file"
}

# Returns 0 when it stopped the recorded process, 1 when that process is gone,
# 2 when it would not stop, 3 when its identity cannot be verified, 4 when no
# record exists, and 5 when the record is unreadable (empty, truncated, or
# malformed). An unreadable record names no process, so callers treat it like
# a missing one and prove the absence of every candidate instead.
stop_pid_file() {
	local pid_file=$1 expected=$2 require_absence=${3:-0} pid recorded_start_time executable current_start_time
	[[ -f "$pid_file" ]] || return 4
	if ! IFS=$'\t' read -r pid recorded_start_time <"$pid_file" || [[ ! "$pid" =~ ^[0-9]+$ ]]; then
		echo "Ignoring unreadable process record $pid_file; it names no process that can be verified." >&2
		return 5
	fi
	if ! kill -0 "$pid" 2>/dev/null; then
		if [[ "$(ps -p "$pid" -o pid= 2>/dev/null)" =~ [0-9] ]]; then
			echo "Cannot verify whether process $pid can be stopped." >&2
			return 3
		fi
		return 1
	fi
	if [[ -z "$recorded_start_time" ]]; then
		echo "Ignoring legacy PID-only record $pid_file; process identity cannot be verified." >&2
		return 3
	fi
	executable=$(ps -p "$pid" -o comm= 2>/dev/null)
	[[ -n "$executable" ]] || return 3
	current_start_time=$(process_start_time "$pid") || return 3
	[[ -n "$current_start_time" ]] || return 3
	if [[ ( "$executable" != "$expected" && "$executable" != */"$expected" )
		|| "$current_start_time" != "$recorded_start_time" ]]; then
		if (( require_absence )) && ! process_is_absent "$pid"; then
			echo "Cannot verify the recorded $expected process $pid is stopped." >&2
			return 3
		fi
		return 1
	fi
	kill "$pid" 2>/dev/null || return 2
	for _ in {1..20}; do
		if ! kill -0 "$pid" 2>/dev/null || [[ "$(ps -p "$pid" -o stat= 2>/dev/null)" == *Z* ]]; then
			return 0
		fi
		sleep 0.25
	done
	echo "Process $pid ($expected) did not exit after SIGTERM; leaving $pid_file for retry." >&2
	return 2
}

process_is_absent() {
	local pid=$1 process_state
	[[ "$pid" =~ ^[0-9]+$ ]] || return 1
	if kill -0 "$pid" 2>/dev/null; then
		process_state=$(ps -p "$pid" -o stat= 2>/dev/null) || return 1
		[[ "$process_state" == *Z* ]]
		return
	fi
	if [[ "$(ps -p "$pid" -o pid= 2>/dev/null)" =~ [0-9] ]]; then return 1; fi
	return 0
}

# Every complete session record starts with the app's pid. One without it was
# cut short or damaged and names no process.
session_record_is_readable() {
	[[ -f "$session_file" && ! -L "$session_file" ]] && grep -Eq '^app_pid=[0-9]+$' "$session_file" 2>/dev/null
}

# Set once a record without its log_pid line has been checked system-wide.
missing_log_pid_absent=

# An unreadable session record proves nothing; stop_session then requires the
# system-wide absence check instead.
recorded_process_is_absent() {
	local key=$1 pid
	session_record_is_readable || return 0
	if ! pid=$(awk -F= -v wanted="$key" '$1 == wanted { print $2; found = 1; exit } END { if (!found) exit 1 }' "$session_file"); then
		# A readable record always names app_pid. Records written before they
		# were published atomically could stop before their log_pid line; such
		# a record names no log stream, so prove none is running anywhere.
		if [[ -z "$missing_log_pid_absent" ]]; then
			if unrecorded_process_absent log; then
				missing_log_pid_absent=1
			else
				missing_log_pid_absent=0
				echo "Cannot verify the log stream: $session_file names no log_pid, and a search found ${unverified_processes##*; }." >&2
			fi
		fi
		(( missing_log_pid_absent ))
		return
	fi
	if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
		echo "Cannot verify malformed $key in $session_file." >&2
		return 1
	fi
	if ! process_is_absent "$pid"; then
		echo "Cannot verify the recorded $key process $pid is stopped." >&2
		return 1
	fi
	return 0
}

recorded_isolated_home() {
	[[ -f "$session_file" ]] || return 1
	awk '
		index($0, "isolated_home=") == 1 {
			print substr($0, length("isolated_home=") + 1)
			found = 1
			exit
		}
		END { if (!found) exit 1 }
	' "$session_file"
}

runtime_scratch() {
	python3 "$root/scripts/workflow_session.py" runtime-scratch "$@"
}

# The launch below streams with this predicate. Recovery finds that stream by its
# command line when no record of it exists, so keep the two in step.
log_stream_predicate='subsystem BEGINSWITH "com.gitx"'
log_stream_pattern='(^|/)log stream --predicate subsystem BEGINSWITH "com\.gitx"'

# A launch arms its scratch before starting each process, so an interruption
# can leave the scratch armed for a process whose identity was never recorded:
# a fork failure, a signal between the two steps, a failed record write, or
# SIGKILL. With no record to check, only the absence of every candidate process
# proves the scratch is idle. That is the launch rule too: no other GitX may run.
# A forked child is still bash or env until it execs, so neither name matches
# it yet; the launch kind covers that window. The guard starts each launcher
# as the leader of a new process group, and its children stay in that group,
# so an empty group proves no child of the interrupted launch can still become
# GitX, start the log stream, or write the fixture.
# Candidates that are still running are appended to the caller's
# unverified_processes for its recovery instructions.
unrecorded_process_absent() {
	local kind=$1 description pids status launch_group
	case "$kind" in
		app)
			description=GitX
			pids=$(pgrep -x GitX 2>/dev/null)
			status=$?
			;;
		log)
			description="harness log stream"
			pids=$(pgrep -f -- "$log_stream_pattern" 2>/dev/null)
			status=$?
			;;
		launch)
			description="process from the interrupted launch"
			if ! launch_group=$(runtime_scratch launch-group); then
				unverified_processes="${unverified_processes:+$unverified_processes; }$description (its process group could not be read)"
				return 1
			fi
			if [[ -z "$launch_group" ]]; then
				echo "The runtime scratch record predates launch process groups; relying on the GitX and log stream checks."
				return 0
			fi
			description="$description (process group $launch_group)"
			pids=$(pgrep -g "$launch_group" 2>/dev/null)
			status=$?
			;;
		*) return 1 ;;
	esac
	if (( status == 1 )); then
		echo "No $description is running, so an unrecorded one cannot be using the runtime scratch."
		return 0
	fi
	if (( status == 0 )); then
		pids=$(printf '%s' "$pids" | tr '\n' ' ')
		description="$description (pid(s): ${pids% })"
	else
		description="$description (process search failed with status $status)"
	fi
	unverified_processes="${unverified_processes:+$unverified_processes; }$description"
	return 1
}

stop_session() {
	local stopped=0 failed=0 result legacy_home app_recorded=0 log_recorded=0 require_absence=0
	local app_absent log_absent unverified_processes='' session_readable=0 records_unreadable=0 scratch_present=0
	[[ ! -e "$scratch_record" && ! -L "$scratch_record" ]] || scratch_present=1
	if session_record_is_readable; then
		session_readable=1
	elif [[ -f "$session_file" || -L "$session_file" ]]; then
		echo "Ignoring unreadable session record $session_file; it names no process that can be verified." >&2
		records_unreadable=1
	fi
	if (( ! session_readable && scratch_present )); then
		require_absence=1
	fi
	[[ ! -f "$app_pid_file" ]] || app_recorded=1
	[[ ! -f "$log_pid_file" ]] || log_recorded=1
	if stop_pid_file "$app_pid_file" GitX "$require_absence"; then
		stopped=1
	else
		result=$?
		case "$result" in
			1|4) recorded_process_is_absent app_pid || failed=1 ;;
			5) app_recorded=0; records_unreadable=1; recorded_process_is_absent app_pid || failed=1 ;;
			*) failed=1 ;;
		esac
	fi
	if stop_pid_file "$log_pid_file" log "$require_absence"; then
		stopped=1
	else
		result=$?
		case "$result" in
			1|4) recorded_process_is_absent log_pid || failed=1 ;;
			5) log_recorded=0; records_unreadable=1; recorded_process_is_absent log_pid || failed=1 ;;
			*) failed=1 ;;
		esac
	fi
	if (( stopped )); then
		echo "Stopped the previous GitX session."
	fi
	recorded_process_is_absent app_pid || failed=1
	recorded_process_is_absent log_pid || failed=1
	if (( failed == 0 )); then
		if (( scratch_present )) && { (( session_readable )) || (( app_recorded && log_recorded )); }; then
			runtime_scratch retire --verified || failed=1
		elif (( scratch_present || records_unreadable )); then
			# A readable record has already been stopped or proven absent
			# above. A missing or unreadable one names no process, so prove
			# every candidate absent system-wide.
			app_absent=$(( app_recorded || session_readable ))
			log_absent=$(( log_recorded || session_readable ))
			if (( ! app_absent )) && unrecorded_process_absent app; then app_absent=1; fi
			if (( ! log_absent )) && unrecorded_process_absent log; then log_absent=1; fi
			if (( scratch_present )); then
				if ! unrecorded_process_absent launch; then
					failed=1
				elif (( app_absent && log_absent )); then
					runtime_scratch retire --verified || failed=1
				elif (( log_absent )); then
					runtime_scratch retire --log-stopped || failed=1
				else
					runtime_scratch retire || failed=1
				fi
			elif (( ! (app_absent && log_absent) )); then
				failed=1
			fi
			if (( failed )) && [[ -n "$unverified_processes" ]]; then
				echo "An interrupted launch may still be running: $unverified_processes." >&2
				echo "Quit or stop it, then run scripts/run_app.sh --stop." >&2
			fi
		fi
		if (( ! scratch_present )) && legacy_home=$(recorded_isolated_home); then
			echo "Left legacy runtime home without scratch ownership: $legacy_home" >&2
		fi
		if (( failed == 0 )); then
			if [[ -f "$session_file" ]]; then
				write_record "$last_session_file" <"$session_file" || failed=1
			fi
			if (( failed == 0 )); then
				# A launcher stopped mid-publish can leave its temporary record behind.
				rm -f -- "$session_file" "$app_pid_file" "$log_pid_file" "$session_dir"/*.partial.* || failed=1
			fi
		fi
	fi
	if (( failed == 0 )); then
		# Scratch an earlier stop retained after a possibly transient failure.
		runtime_scratch retry-retained || echo "Could not retry retained runtime scratch; the next stop tries again." >&2
	fi
	(( failed == 0 ))
}

# The outer process holds the desktop and staged-bundle leases through exit.
/bin/mkdir -p "$session_dir" || exit 2

stop_session
stop_status=$?
if (( stop_status != 0 )); then
	exit "$stop_status"
fi
if (( stop_only )); then
	exit 0
fi

# Preferences stay isolated in either mode. Only explicit existing-repository
# launches may retain the caller's Git identity, signing, config, and helpers.
apply_git_environment() {
	if (( preserve_git_environment )); then
		echo "Preserving caller Git identity, dates, signing configuration, authentication, and helpers; repository/storage selectors are cleared."
	else
		for gitx_git_environment_key in "${!GIT_@}"; do
			unset "$gitx_git_environment_key"
		done
		export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
		export GIT_CONFIG_COUNT=3
		export GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
		export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false
		export GIT_CONFIG_KEY_2=init.templateDir GIT_CONFIG_VALUE_2=/dev/null
		export GIT_AUTHOR_NAME="GitX Tests" GIT_AUTHOR_EMAIL="gitx-tests@example.invalid"
		export GIT_COMMITTER_NAME="GitX Tests" GIT_COMMITTER_EMAIL="gitx-tests@example.invalid"
		export GCM_INTERACTIVE=never GIT_ASKPASS=/usr/bin/false GIT_TERMINAL_PROMPT=0 LC_ALL=C
		echo "Using deterministic Git fixture identity and configuration (signing disabled)."
	fi
}

# Peekaboo resolves targets by bundle identifier, so a second GitX process makes
# window lookups ambiguous and `see` returns an empty element list even when the
# correct window id is supplied. Leftover debug instances are the usual cause,
# and launching alongside one produces a session that cannot be observed, so
# this refuses rather than warns.
# A failed search proves nothing, so it cannot authorize a build, a launch, or
# clearing the saved window state.
require_no_other_gitx() {
	local existing existing_status
	existing=$(pgrep -x GitX 2>/dev/null)
	existing_status=$?
	if (( existing_status == 0 )); then
		echo "GitX is already running (pid(s): $(echo "$existing" | tr '\n' ' '))." >&2
		echo "A second instance makes UI observation report an empty element list." >&2
		echo "Quit it first (or: kill $(echo "$existing" | head -1)), then re-run." >&2
		exit 2
	elif (( existing_status != 1 )); then
		echo "Cannot verify that no other GitX is running (process search failed with status $existing_status)." >&2
		echo "Saved window state was left in place; re-run once process search works." >&2
		exit 2
	fi
}

# Validate the request before it builds, clears saved window state, or
# allocates scratch, so a request that cannot launch changes nothing.
if [[ -z "$repository" ]]; then
	if [[ -z "$fixture_name" || ! "$fixture_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
		echo "Invalid fixture name '$fixture_name': use only letters, numbers, dots, underscores, and hyphens, starting with a letter or number." >&2
		exit 2
	fi
# Check with the Git configuration GitX will get. rev-parse accepts what a bare
# `.git` directory test rejects: linked worktrees and submodules keep a `.git`
# file, and GitX opens both.
elif ! ( apply_git_environment >/dev/null && git -C "$repository" rev-parse --git-dir ) >/dev/null 2>&1; then
	echo "Not a git repository: $repository" >&2
	exit 2
fi
require_no_other_gitx

mkdir -p "$session_dir"

if (( should_build )); then
	echo "Building GitX (Debug)..."
	if ! "$root/scripts/xcodebuild.sh" build --configuration Debug --stage-app; then
		echo "Build failed; not launching." >&2
		exit 1
	fi
fi

if [[ ! -d "$app_bundle" ]]; then
	echo "No app bundle at $app_bundle. Run without --no-build first." >&2
	exit 2
fi

app_binary=$app_bundle/Contents/MacOS/GitX
if [[ ! -x "$app_binary" ]]; then
	echo "No executable at $app_binary." >&2
	exit 2
fi
/usr/bin/codesign --verify --deep --strict "$app_bundle" || {
	echo "Signature blocker: rebuild the staged app before launch." >&2
	exit 3
}
python3 "$root/scripts/workflow_session.py" desktop || exit $?

bundle_identifier=$(
	/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app_bundle/Contents/Info.plist" 2>/dev/null
)
bundle_identifier=${bundle_identifier:-me.haroldmartin.HalfDark}

# A build can take minutes and GitX can be started meanwhile, so search again
# just before clearing the saved window state.
require_no_other_gitx

# -ApplePersistenceIgnoreState redirects saved window state into
# NSTemporaryDirectory() rather than disabling it, and AppKit restores windows
# from it on the next launch. On macOS that directory is the per-user confstr
# temporary directory: it ignores the TMPDIR given to the app, so the state
# outlives each run's scratch and would reopen a fixture that no longer exists.
# The search above proved no GitX is running, so nothing else can be using it.
clear_saved_window_state() {
	local user_temporary_directory saved_state
	if [[ ! "$bundle_identifier" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
		echo "Refusing to clear saved window state for unsafe bundle identifier '$bundle_identifier'." >&2
		return 1
	fi
	user_temporary_directory=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) || user_temporary_directory=
	user_temporary_directory=${user_temporary_directory%/}
	if [[ "$user_temporary_directory" != /?* ]]; then
		echo "Cannot find the per-user temporary directory that holds saved window state." >&2
		return 1
	fi
	saved_state=$user_temporary_directory/$bundle_identifier.savedState
	if ! rm -rf -- "$saved_state"; then
		echo "Could not clear saved window state at $saved_state." >&2
		return 1
	fi
	echo "Cleared saved window state at $saved_state"
}
clear_saved_window_state || exit 1

if (( reset_tcc )); then
	# Clears any previous Allow *or* Don't Allow decision for this bundle id.
	# Use this to recover from a stale "Don't Allow", which otherwise denies
	# access silently and forever. The next protected access will prompt again.
	for service in SystemPolicyRemovableVolumes SystemPolicyDocumentsFolder \
		SystemPolicyDesktopFolder SystemPolicyDownloadsFolder SystemPolicyNetworkVolumes; do
		tccutil reset "$service" "$bundle_identifier" >/dev/null 2>&1
	done
	echo "Reset TCC decisions for $bundle_identifier."
fi

apply_git_environment

make_fixture() {
	local target=$1
	mkdir -p -- "$(dirname "$target")" && mkdir -- "$target" || return 1
	(
		# Any failing command must fail the fixture: without set -e the
		# subshell's status is that of the final printf, and GitX would launch
		# on a half-built repository.
		set -e
		cd "$target"
		export GIT_AUTHOR_NAME="GitX Fixture"
		export GIT_AUTHOR_EMAIL="fixture@gitx.invalid"
		export GIT_COMMITTER_NAME="GitX Fixture"
		export GIT_COMMITTER_EMAIL="fixture@gitx.invalid"
		export GIT_AUTHOR_DATE="2026-01-01T09:00:00Z"
		export GIT_COMMITTER_DATE="2026-01-01T09:00:00Z"
		git init --quiet --initial-branch main
		printf 'GitX fixture repository\n' >README.md
		git add README.md
		git commit --quiet -m "Add the fixture readme"
		printf 'let answer = 41\n' >Answer.swift
		git add Answer.swift
		git commit --quiet -m "Add an answer that is off by one"
		git checkout --quiet -b topic
		printf 'let answer = 42\n' >Answer.swift
		git commit --quiet -am "Correct the answer"
		git checkout --quiet main
		# Leave uncommitted work so the Staging Pane has content on launch.
		printf 'let pending = true\n' >Pending.swift
		printf 'GitX fixture repository, edited\n' >README.md
	) || return 1
}

session_recorded=0
launch_finished=0
launch_armed=0
app_launch_armed=0
log_pid=
app_pid=
write_session_record() {
	{
		echo "app_pid=$app_pid"
		echo "log_pid=$log_pid"
		echo "bundle_identifier=$bundle_identifier"
		echo "repository=$repository"
		echo "isolated_home=$isolated_home"
		echo "os_log=$log_file"
		echo "stdout=$stdout_file"
	} | write_record "$session_file"
}
# shellcheck disable=SC2329 # Invoked indirectly by the EXIT trap below.
cleanup_unfinished_launch() {
	local exit_status=$?
	trap - EXIT
	if (( ! launch_finished )); then
		if [[ -n "$app_pid" ]] && (( ! session_recorded )); then
			if write_session_record; then session_recorded=1; fi
		fi
		if (( session_recorded )); then
			stop_session || echo "Launch cleanup could not verify GitX; preserving session and isolated home. Stop it, then run scripts/run_app.sh --stop." >&2
		else
			local app_stopped=1 log_stopped=1 result
			if [[ -f "$app_pid_file" ]]; then
				stop_pid_file "$app_pid_file" GitX
				result=$?
				case "$result" in
					0) ;;
					1) [[ -z "$app_pid" ]] || process_is_absent "$app_pid" || app_stopped=0 ;;
					*) app_stopped=0 ;;
				esac
			elif [[ -n "$app_pid" ]]; then
				process_is_absent "$app_pid" || app_stopped=0
			elif (( app_launch_armed )); then
				app_stopped=0
			fi
			if [[ -f "$log_pid_file" ]]; then
				stop_pid_file "$log_pid_file" log
				result=$?
				case "$result" in
					0) ;;
					1) [[ -z "$log_pid" ]] || process_is_absent "$log_pid" || log_stopped=0 ;;
					*) log_stopped=0 ;;
				esac
			elif [[ -n "$log_pid" ]] && ! process_is_absent "$log_pid"; then
				log_stopped=0
			fi
			if [[ -n "$app_pid" ]] && ! process_is_absent "$app_pid"; then
				app_stopped=0
			fi
			if [[ -n "$log_pid" ]] && ! process_is_absent "$log_pid"; then
				log_stopped=0
			fi
			if (( app_stopped && log_stopped )); then
				local retired=0
				if [[ -n "$log_pid" ]]; then
					runtime_scratch retire --verified && retired=1
				elif (( ! launch_armed )); then
					runtime_scratch retire && retired=1
				fi
				if (( retired )); then
					rm -f -- "$app_pid_file" "$log_pid_file"
				else
					echo "Preserving runtime scratch and process records; run scripts/run_app.sh --stop to retire them." >&2
				fi
			else
				echo "Launch cleanup could not verify both processes stopped; preserving isolated home: $isolated_home" >&2
				echo "Stop them, then run scripts/run_app.sh --stop." >&2
			fi
		fi
	fi
	exit "$exit_status"
}
trap cleanup_unfinished_launch EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
isolated_home=$(runtime_scratch create) || exit $?
app_temporary_directory=$isolated_home/Temporary
mkdir -p -- "$isolated_home/Library/Preferences" "$app_temporary_directory" || exit 1

if [[ -z "$repository" ]]; then
	# The fixture name was validated with the rest of the request.
	repository=$isolated_home/Repositories/$fixture_name
	echo "Creating fixture repository at $repository"
	if ! make_fixture "$repository"; then
		echo "Could not create the fixture repository." >&2
		exit 1
	fi
fi

environment=(
	"TMPDIR=$app_temporary_directory/"
	"CFFIXED_USER_HOME=$isolated_home"
	"CFPREFERENCES_AVOID_DAEMON=1"
	"GITX_UITEST_FORGE_STORAGE_ROOT=$isolated_home/Library/Application Support/GitX/Forge"
	"GITX_UITEST_REPO=$repository"
)

if [[ -n "$milestone2_scenario" ]]; then
	environment+=("GITX_M2_UITEST=1" "GITX_M2_SCENARIO=$milestone2_scenario")
fi
if [[ -n "$milestone3_scenario" ]]; then
	environment+=("GITX_M3_UITEST=1" "GITX_M3_SCENARIO=$milestone3_scenario")
fi

arguments=(
	-ApplePersistenceIgnoreState YES
	-AppleLanguages "(en)"
	-AppleLocale en_US_POSIX
	-NSAutomaticWindowAnimationsEnabled NO
	-PBAutoFetchScope 0
	"-Suppressed Dialog Warnings" "()"
)

# Start streaming before launch so application startup logging is captured.
run_identifier="$(date +%Y%m%d%H%M%S)-$$"
log_file=$session_dir/gitx-oslog-$run_identifier.txt
stdout_file=$session_dir/gitx-stdout-$run_identifier.txt
printf 'os_log=%s\nstdout=%s\n' "$log_file" "$stdout_file" | write_record "$last_session_file" ||
	echo "Continuing without $last_session_file; the summary below lists the same logs." >&2
: >"$log_file"
runtime_scratch arm || exit $?
launch_armed=1
log stream \
	--predicate "$log_stream_predicate" \
	--style compact \
	--level "$log_level" \
	>>"$log_file" 2>&1 9>&- &
log_pid=$!
if ! write_pid_file "$log_pid_file" "$log_pid"; then
	echo "Could not record the log stream process identity." >&2
	exit 1
fi

: >"$stdout_file"
runtime_scratch arm-app || exit $?
app_launch_armed=1
env "${environment[@]}" "$app_binary" "${arguments[@]}" >>"$stdout_file" 2>&1 9>&- &
app_pid=$!
if ! write_session_record; then
	echo "Could not record the GitX session." >&2
	exit 1
fi
session_recorded=1
if ! write_pid_file "$app_pid_file" "$app_pid"; then
	echo "Could not record the GitX process identity." >&2
	exit 1
fi

# Wait for the repository window rather than sleeping a fixed interval. Any
# window is not good enough: GitX activates before the deferred document open
# runs, so the Welcome window can appear first and would satisfy a loose check.
# Without peekaboo the window cannot be verified at all; watch liveness briefly
# to catch an immediate crash, then report the uncertainty instead of success.
repository_name=$(basename "$repository")
ready=0
can_observe=1
if ! command -v peekaboo >/dev/null 2>&1; then
	can_observe=0
fi
if (( can_observe )); then
	deadline=$(( SECONDS + ready_timeout ))
else
	deadline=$(( SECONDS + 3 ))
fi
while (( SECONDS < deadline )); do
	if ! kill -0 "$app_pid" 2>/dev/null; then
		echo "GitX exited during launch. See $stdout_file" >&2
		exit 1
	fi
	if (( can_observe )) && windows=$(peekaboo list windows --app "PID:$app_pid" 2>/dev/null) \
		&& grep -qF -- "$repository_name" <<<"$windows"; then
		ready=1
		break
	fi
	sleep 0.5
done

launch_status=0
if (( ready )); then
	echo "GitX is running (pid $app_pid) with the repository window open."
elif (( ! can_observe )); then
	echo "GitX is running (pid $app_pid). peekaboo is not installed, so the"
	echo "repository window cannot be verified; check $stdout_file if it is missing."
else
	echo "GitX started (pid $app_pid) but no window titled '$repository_name'" >&2
	echo "appeared within ${ready_timeout}s. Check $stdout_file and $log_file." >&2
	launch_status=1
fi
launch_finished=1

cat <<-SUMMARY

	Repository : $repository
	os_log     : $log_file
	stdout     : $stdout_file
	Session    : $session_file

	Observe : scripts/observe_app.sh see
	Screens : scripts/observe_app.sh image
	Tree    : scripts/observe_app.sh tree [pattern]
	Logs    : scripts/observe_app.sh logs [pattern]
	Stop    : scripts/run_app.sh --stop
SUMMARY

exit "$launch_status"
