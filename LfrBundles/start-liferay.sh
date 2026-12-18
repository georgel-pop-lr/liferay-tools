#!/usr/bin/env bash
#
# Starts a Liferay bundle, picking free ports if the defaults are taken.
# Modifies tomcat/conf/server.xml in place (with backup) so the bundle's
# stored config matches the running ports - useful for parallel bundles.
# Refuses a bundle that already runs, before it writes any file.
#
# Usage:
#   start-liferay.sh                              # opens the bundle picker (fzf)
#   start-liferay.sh /path/to/bundle              # explicit bundle path, skips the picker
#   start-liferay.sh --debug (-d)                 # picker, then debug mode
#   start-liferay.sh --debug /path/to/bundle      # explicit bundle, debug mode
#   start-liferay.sh --suspend (-s)               # debug mode, wait for the debugger to attach
#   start-liferay.sh --pick (-p)                  # force the picker (same as no argument)
#   start-liferay.sh --jdk (-j) /path/to/jdk      # override the JDK
#   start-liferay.sh --clean (-c)                 # picker, then wipe state + reset DB
#   start-liferay.sh --clean --yes (-y)           # picker, clean without prompting, start
#   start-liferay.sh --clean --db-docker (-dbd) pg-db  # reset DB via docker exec, then start
#   start-liferay.sh --clean-cache (-cc)          # picker, then clear caches only (no DB)
#   start-liferay.sh --test (-t)                  # scan osgi/test so the bundle is a testIntegration target (Arquillian/DataGuard + test-support)
#   start-liferay.sh --no-clear (-nc)             # leave the terminal as it is instead of wiping it at launch
#
# DEBUG mode runs Tomcat via 'catalina.sh jpda run' so a remote debugger can
# attach. The JPDA port defaults to 8000, with the same auto-bump behaviour as
# the other ports if it's already in use. --suspend (or JPDA_SUSPEND=y in the
# conf) makes the JVM wait for the debugger before starting; the default is to
# start without waiting.
#
# The picker is the lfrBundles picker of LfrCommon: the same bundles, in the same
# order, under LFR_BUNDLES_DIRS and then BUNDLES_DIRS (fzf when available,
# numbered menu otherwise). It
# runs whenever no bundle path is given on the command line; --pick forces it.
#
# CLEAN mode (--clean / -c) wipes the resolved bundle's runtime state before
# starting: data, work, elasticsearch, logs, osgi/state, and tomcat
# logs/work/temp, then drops and recreates the database configured in the
# bundle's portal-ext.properties (PostgreSQL and MySQL/MariaDB). It prompts for
# confirmation first; pass --yes / -y to skip the prompt. Make sure the bundle
# is stopped, or the database drop will fail on active connections. The database
# is reset before any folder is deleted, so a failed reset aborts cleanly.
#
# CACHE-CLEAN mode (--clean-cache / -cc) is the light version: it removes only
# the OSGi state and the work/temp caches (osgi/state, work, tomcat work/temp)
# so the next boot rebuilds the module cache and recompiles JSPs. It keeps data,
# logs, the search index, and the database. When both flags are given, --clean
# (the full wipe) wins.
#
# TEST mode (--test / -t) makes the bundle a target for testIntegration against a
# live server: it adds osgi/test to module.framework.auto.deploy.dirs so the whole
# test-support set (com.liferay.portal.test, the *.test.util jars, and the
# Arquillian/DataGuard connectors) is scanned in place. Without it the bundle stays
# lean (the scan override is removed). Run tests with
# -Dliferay.arquillian.port=<the printed port>.
#
# The terminal is wiped, screen and scrollback both, once the bundle and its
# Tomcat are resolved and before this launch prints anything of its own. So the
# window holds this launch and nothing before it: the resolved bundle, the clean,
# the port table and then the whole boot log, with nothing from the previous run
# left to scroll into. Its own lines bank in the now-empty scrollback as they
# scroll off, so the start stays a PageUp away. Pass --no-clear (-nc), or set
# CLEAR_SCREEN=0 in start-liferay.conf, to keep the terminal as it is.
#
# Each connector's per-instance port, from the HTTP offset (8080 -> 32763, 8081 ->
# 32804, ...), is pinned on EVERY launch, with or without --test, so parallel test
# bundles never clash and a connector left installed by an earlier --test run can
# never fall back onto the default port.
#
# Database location is handled in this order: a Docker DB that publishes its
# port to the host is reached by the normal host:port path; if that host reset
# fails, the script prints what portal-ext.properties expects plus the running
# containers and their ports, and lets you pick one to retry the reset inside
# via `docker exec`. Pass --db-docker <container> to target a container directly
# (and skip the prompt, e.g. together with --yes).
#
# JDK selection: by default the script picks a JDK based on the bundle name
# (Liferay version family) from the JDK_* paths in start-liferay.conf.
# Override per-run with --jdk <path> or by exporting JAVA_HOME before
# invoking the script.
#
# Configuration: machine-specific settings (bundle locations, default bundle,
# JDK paths) live in start-liferay.conf next to this script. The file is
# gitignored; copy start-liferay.conf.example to create yours.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The step spinner of the lfr tools (_lfrStep). Without the file, each step runs
# with no spinner.
. "$SCRIPT_DIR/../LfrCommon/lfr-term.sh" 2>/dev/null ||
	_lfrStep() { shift; "$@"; }

# Machine-specific defaults. Override them in start-liferay.conf next to this
# script (gitignored - copy start-liferay.conf.example to get started).
BUNDLES_DIRS=(
	"$HOME/liferay/bundles"
)
BUNDLE_DEFAULT=""

# Path to the JDK roots on this machine. Set them in start-liferay.conf.
JDK_8=""
JDK_11=""
JDK_17=""
JDK_21=""

CONF_FILE="$SCRIPT_DIR/start-liferay.conf"
if [ -f "$CONF_FILE" ]; then
	# shellcheck source=start-liferay.conf.example
	. "$CONF_FILE"
else
	echo "Note: no $CONF_FILE - using built-in defaults." >&2
	echo "      Copy start-liferay.conf.example to start-liferay.conf to configure bundle and JDK locations." >&2
fi

BUNDLE_DEFAULT="${BUNDLE_DEFAULT:-${BUNDLES_DIRS[0]}/liferay-bundle-master}"

DEBUG=0
JPDA_SUSPEND="${JPDA_SUSPEND:-n}"
PICK=0
CLEAN=0
CLEAN_CACHE=0
ASSUME_YES=0
TEST=0
CLEAR_SCREEN="${CLEAR_SCREEN:-1}"
BUNDLE=""
JDK_OVERRIDE=""
DB_DOCKER=""
SKIP_MEMORY_CHECK=0
MIN_AVAILABLE_MEM_GB="${MIN_AVAILABLE_MEM_GB:-8}"
HEAP_DUMP_DIR="${HEAP_DUMP_DIR:-$HOME/liferay/heapdumps}"
HEAP_MAX_MB="${HEAP_MAX_MB:-6144}"

# Manual two-pass parser so we can consume --jdk's value.
args=("$@")
i=0
while [ $i -lt ${#args[@]} ]; do
	arg="${args[$i]}"
	case "$arg" in
		--debug|-d)
			DEBUG=1
			;;
		--suspend|-s)
			DEBUG=1
			JPDA_SUSPEND=y
			;;
		--pick|--list|-p)
			PICK=1
			;;
		--clean|-c)
			CLEAN=1
			;;
		--clean-cache|-cc)
			CLEAN_CACHE=1
			;;
		--test|-t)
			TEST=1
			;;
		--no-clear|-nc)
			CLEAR_SCREEN=0
			;;
		--yes|-y)
			ASSUME_YES=1
			;;
		--skip-memory-check)
			SKIP_MEMORY_CHECK=1
			;;
		--db-docker|-dbd)
			i=$((i + 1))
			DB_DOCKER="${args[$i]:-}"
			if [ -z "$DB_DOCKER" ]; then
				echo "--db-docker requires a container name" >&2
				exit 1
			fi
			;;
		--db-docker=*|-dbd=*)
			DB_DOCKER="${arg#*=}"
			;;
		--jdk|-j)
			i=$((i + 1))
			JDK_OVERRIDE="${args[$i]:-}"
			if [ -z "$JDK_OVERRIDE" ]; then
				echo "--jdk requires a path argument" >&2
				exit 1
			fi
			;;
		--jdk=*|-j=*)
			JDK_OVERRIDE="${arg#*=}"
			;;
		*)
			if [ -z "$BUNDLE" ]; then
				BUNDLE="$arg"
			fi
			;;
	esac
	i=$((i + 1))
done

# The flags this launch was invoked with, kept for the status bar. Worth having on
# screen because they decide what the running server actually is: -c wiped its
# database, -t made it a testIntegration target, -d opened a debug port. An hour later
# the log tells you none of that, and neither does the JVM, which only carries --debug
# as -agentlib:jdwp.
#
# Absolute paths are dropped: the bundle path is on the same row already, and --jdk's
# path would push everything else off a narrow terminal while the JDK is named in the
# summary above anyway.
LAUNCH_FLAGS=""
for arg in "${args[@]}"; do
	case "$arg" in
		/*|--jdk|-j) continue ;;
	esac
	LAUNCH_FLAGS="${LAUNCH_FLAGS:+$LAUNCH_FLAGS }$arg"
done

# Wipe the terminal, screen and scrollback both, so this launch starts on an
# empty window and nothing from the run before it is left anywhere. Called once
# the bundle and its Tomcat are resolved, which is where this launch's own output
# begins: wiping any later would take that output with it, and the resolved
# bundle, the ports and the log paths are the half of the screen worth keeping.
#
# `clear` is the whole clear (\033[2J for the screen, \033[3J for the
# scrollback; `clear -x` keeps the scrollback, which leaves the previous run one
# PageUp away and reads as no clear at all), and going through the command rather
# than writing the escapes by hand lets terminfo answer for whatever TERM is in
# play.
#
# Nothing of this launch is lost to it: the lines that later scroll off the top
# land in the now-empty scrollback, even though the status bar keeps a scroll
# region set for as long as the bundle runs. Measured on VTE 2.91 (Terminator):
# of 60 lines pushed through a 24-row window with the region in place, all 60
# were still in the buffer, the first one included.
_clear_screen() {
	[ "$CLEAR_SCREEN" = 1 ] && [ -t 1 ] || return 0
	clear 2>/dev/null || printf '\033[H\033[2J\033[3J'
}

# Open the picker by default: with no bundle named on the command line, there
# is nothing to launch, so fall into selection rather than a hardcoded default.
if [ -z "$BUNDLE" ]; then
	PICK=1
fi

# Picker: the lfrBundles list and picker from LfrCommon, so every bundle picker
# shows the same bundles in the same order. The roots are LFR_BUNDLES_DIRS
# (LfrCommon/repos.local.conf), then each BUNDLES_DIRS entry that it does not
# have. A subshell, so the helpers and their settings stay out of this script.
if [ "$PICK" = "1" ]; then
	BUNDLE="$(
		set +eu
		. "$SCRIPT_DIR/../LfrCommon/lfr-repo-list.sh"
		. "$SCRIPT_DIR/../LfrCommon/lfr-bundle-list.sh"
		for dir in "${BUNDLES_DIRS[@]}"; do
			case " ${LFR_BUNDLES_DIRS[*]} " in
			*" $dir "*) ;;
			*) LFR_BUNDLES_DIRS+=("$dir") ;;
			esac
		done
		entries="$(_lfrBundleEntries)"
		if [ -z "$entries" ]; then
			echo "No Liferay bundles found under:" >&2
			printf "  %s\n" "${LFR_BUNDLES_DIRS[@]}" >&2
			exit 1
		fi
		# The label is the bundle's path. The bundles/ folder of a nested worktree
		# shows as its worktree folder.
		while IFS=$'\t' read -r path _; do
			printf '%s\t%s\n' "$path" "$(_lfrPickPath "$LFR_PICK_COLOR_PATH" "${path%/bundles}")"
		done <<<"$entries" | LFR_PICK_TOOLTIP=1 _lfrPick 'bundle> '
	)" || exit 1
fi

BUNDLE="${BUNDLE:-$BUNDLE_DEFAULT}"

if [ ! -d "$BUNDLE" ]; then
	echo "Bundle directory not found: $BUNDLE" >&2
	exit 1
fi

# Liferay bundles have either tomcat/ or tomcat-9.x.y/ - collect every match
# so we can prompt if a bundle has more than one (e.g. after an upgrade left
# the old tomcat-9.0.50 next to the new tomcat-9.0.60).
TOMCAT_CANDIDATES=()
seen_tomcat() {
	local t
	for t in "${TOMCAT_CANDIDATES[@]:-}"; do
		[ "$t" = "$1" ] && return 0
	done
	return 1
}
for candidate in "$BUNDLE/tomcat" $BUNDLE/tomcat-* "$BUNDLE/liferay-dxp/tomcat" $BUNDLE/liferay-dxp/tomcat-*; do
	if [ -d "$candidate" ] && ! seen_tomcat "$candidate"; then
		TOMCAT_CANDIDATES+=("$candidate")
	fi
done

if [ "${#TOMCAT_CANDIDATES[@]}" -eq 0 ]; then
	echo "No tomcat directory found under $BUNDLE" >&2
	exit 1
elif [ "${#TOMCAT_CANDIDATES[@]}" -eq 1 ]; then
	TOMCAT_DIR="${TOMCAT_CANDIDATES[0]}"
else
	echo "Multiple tomcat directories found under $BUNDLE:"
	TOMCAT_LABELS=()
	for t in "${TOMCAT_CANDIDATES[@]}"; do
		mtime=$(stat -c '%y' "$t" 2>/dev/null | cut -d'.' -f1 || echo "unknown")
		TOMCAT_LABELS+=("$t  (modified $mtime)")
	done
	PS3=$'\nPick a tomcat (number, or Ctrl+C to abort): '
	select choice in "${TOMCAT_LABELS[@]}"; do
		if [ -n "$choice" ]; then
			TOMCAT_DIR="${TOMCAT_CANDIDATES[$((REPLY - 1))]}"
			break
		fi
		echo "Invalid selection - try again." >&2
	done
	echo
fi

# Refuse a bundle that already runs. A second launch rewrites server.xml,
# portal-ext.properties, and the Elasticsearch and Glowroot configs under the
# live JVM, then boots a second JVM on the same database. Set on 2026-12-10,
# after a second launch on a running bundle did exactly that.
_bundle_real="$(realpath -- "$BUNDLE" 2>/dev/null || printf '%s' "$BUNDLE")"
for _pid in $(pgrep -f -- '-Dcatalina.base=' 2>/dev/null); do
	_base="$(tr '\0' '\n' <"/proc/$_pid/cmdline" 2>/dev/null |
		sed -n 's/^-Dcatalina\.base=//p' | head -1)"
	[ -n "$_base" ] || continue
	_base="$(realpath -- "$_base" 2>/dev/null || printf '%s' "$_base")"
	case "$_base/" in
	"$_bundle_real"/*)
		echo "This bundle already runs (PID $_pid): $BUNDLE" >&2
		echo "Nothing was changed. Stop it first (lfrBundles <path> toggles), or use it as it is." >&2
		exit 1
		;;
	esac
done
unset _bundle_real _pid _base

# Refuse a start when the machine has too little memory left for one more bundle,
# and say why: the free RAM and swap, and the bundles that run now, so the caller
# can stop one that nothing needs. A bundle takes about 4 GB, and up to 8 GB when
# its heap grows to HEAP_MAX_MB (the heap, the metaspace, and the Elasticsearch
# sidecar). Set MIN_AVAILABLE_MEM_GB in
# start-liferay.conf, or pass --skip-memory-check. Set on 2026-12-16, after a
# bundle filled its heap while 14 GB of swap was in use.
# The tests set _LFR_MEMINFO to a fake file.
_mem_kb() { sed -n "s/^$1: *\([0-9]*\) kB/\1/p" "${_LFR_MEMINFO:-/proc/meminfo}"; }
_mem_gb() { LC_ALL=C awk -v k="$1" 'BEGIN { printf "%.1f", k / 1048576 }'; }
MEM_AVAILABLE_GB="$(_mem_gb "$(_mem_kb MemAvailable)")"
MEM_SWAP_FREE_GB="$(_mem_gb "$(_mem_kb SwapFree)")"
MEM_SWAP_TOTAL_GB="$(_mem_gb "$(_mem_kb SwapTotal)")"
if [ "$SKIP_MEMORY_CHECK" != 1 ] &&
	LC_ALL=C awk -v a="$MEM_AVAILABLE_GB" -v m="$MIN_AVAILABLE_MEM_GB" 'BEGIN { exit !(a < m) }'; then
	echo "Not started: only $MEM_AVAILABLE_GB GB of RAM is available, and a start needs $MIN_AVAILABLE_MEM_GB GB." >&2
	echo "Swap: $MEM_SWAP_FREE_GB GB free of $MEM_SWAP_TOTAL_GB GB." >&2
	echo "The bundles that run now:" >&2
	# Say if a build or a test of the worktree of a bundle runs now. A bundle with
	# work must not stop, and its session decides. Set on 2026-12-16.
	_work() {
		local _w _c
		for _w in $(pgrep -f -- 'GradleWrapperMain|org\.apache\.tools\.ant\.launch|playwright' 2>/dev/null); do
			case "$(readlink "/proc/$_w/cwd" 2>/dev/null)/" in
				"$1"/*)
					_c="$(tr '\0' ' ' <"/proc/$_w/cmdline" 2>/dev/null)"
					case "$_c" in
						*GradleWrapperMain*) echo "busy, gradlew" ;;
						*org.apache.tools.ant.launch*) echo "busy, ant" ;;
						*) echo "busy, playwright" ;;
					esac
					return ;;
			esac
		done
		echo "no build or test"
	}
	_any=0
	for _pid in $(pgrep -f -- '-Dcatalina.base=' 2>/dev/null); do
		_base="$(tr '\0' '\n' <"/proc/$_pid/cmdline" 2>/dev/null |
			sed -n 's/^-Dcatalina\.base=//p' | head -1)"
		[ -n "$_base" ] || continue
		_root="$(dirname -- "$(dirname -- "$_base")")"
		_key="$(basename -- "$_root" | grep -oE '[A-Z]+-[0-9]+' | head -1 || true)"
		printf '  PID %s, %s GB, up %s, %s, %s: %s\n' "$_pid" \
			"$(_mem_gb "$(ps -o rss= -p "$_pid" | tr -d ' ')")" \
			"$(ps -o etime= -p "$_pid" | tr -d ' ')" "${_key:-no ticket}" \
			"$(_work "$_root")" "$(dirname -- "$_base")" >&2
		_any=1
	done
	[ "$_any" = 1 ] || echo "  none: other processes use the memory" >&2
	echo "Nothing was changed. Stop a bundle that nothing needs, or pass --skip-memory-check." >&2
	exit 1
fi
unset _any _pid _base _root _key
unset -f _work

# Write a heap dump to one folder, with the PID in its name. A relative
# HeapDumpPath (as in an old CATALINA_OPTS) puts a dump of 4 GB in the folder of
# the caller, often a repo root, and each new dump overwrites the last one. The
# last flag wins, and setenv.sh does not set these flags. Set on 2026-12-16.
mkdir -p -- "$HEAP_DUMP_DIR"
export CATALINA_OPTS="${CATALINA_OPTS:-} -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=${HEAP_DUMP_DIR%/}/"

# When a bundle carries more than one tomcat (an upgrade often leaves the old
# version beside the new one), offer to delete the version(s) you did not pick,
# plus any matching tomcat zip, since the old ones are usually dead weight. Only
# asks interactively and defaults to keeping them; skipped under --yes, because
# removing a whole tomcat install should be a deliberate choice, not automatic.
TOMCAT_REMOVE=()
for _t in "${TOMCAT_CANDIDATES[@]}"; do
	[ "$_t" = "$TOMCAT_DIR" ] || TOMCAT_REMOVE+=("$_t")
done
if [ "${#TOMCAT_REMOVE[@]}" -gt 0 ] && [ -t 0 ] && [ "$ASSUME_YES" != "1" ]; then
	echo "Keeping $TOMCAT_DIR"
	echo "Other tomcat version(s) still in this bundle:"
	for _t in "${TOMCAT_REMOVE[@]}"; do
		echo "  $_t  ($(_lfrStep "Measure $_t" du -sh "$_t" 2>/dev/null | cut -f1))"
		for _z in "$_t".zip "$_t"-*.zip; do
			if [ -f "$_z" ]; then echo "  $_z  ($(du -h "$_z" 2>/dev/null | cut -f1))"; fi
		done
	done
	_del_reply=""
	while true; do
		if ! read -r -p "Delete the tomcat version(s) you did not pick (and their zips)? [y/n] " _del_reply; then
			_del_reply=n; echo; break
		fi
		case "$_del_reply" in
		y | Y | yes | YES) _del_reply=y; break ;;
		n | N | no | NO) _del_reply=n; break ;;
		*) echo "Please answer y or n." >&2 ;;
		esac
	done
	if [ "$_del_reply" = y ]; then
		for _t in "${TOMCAT_REMOVE[@]}"; do
			if _lfrStep "Delete $_t" rm -rf "$_t"; then echo "  removed $_t"; else echo "  could not remove $_t" >&2; fi
			for _z in "$_t".zip "$_t"-*.zip; do
				if [ -f "$_z" ] && rm -f "$_z"; then echo "  removed $_z"; fi
			done
		done
	else
		echo "  Keeping the other tomcat version(s)."
	fi
	echo
fi

SERVER_XML="$TOMCAT_DIR/conf/server.xml"
CATALINA="$TOMCAT_DIR/bin/catalina.sh"

if [ ! -f "$SERVER_XML" ] || [ ! -x "$CATALINA" ]; then
	echo "Tomcat layout looks wrong:" >&2
	echo "  server.xml : $SERVER_XML" >&2
	echo "  catalina.sh: $CATALINA" >&2
	exit 1
fi

_clear_screen

echo "Bundle : $BUNDLE"
echo "Tomcat : $TOMCAT_DIR"
echo

# --clean: wipe runtime state (data, work, logs, elasticsearch, osgi/state,
# tomcat logs/work/temp) and reset the database read from portal-ext.properties.
# Runs only after the bundle and tomcat are resolved so we know exactly what to
# wipe, and prompts for confirmation unless --yes was passed.
confirm() {
	[ "$ASSUME_YES" = "1" ] && return 0
	# Accept only an explicit y/yes or n/no; anything else (including a bare
	# Enter) re-asks, so we never act on an ambiguous answer. Returns 0 for yes,
	# 1 for no. --yes/-y answers yes; a non-interactive run with no input answers
	# no rather than looping forever.
	local reply
	while true; do
		if ! read -r -p "$1 [y/n] " reply; then
			echo "No input; skipping." >&2
			return 1
		fi
		case "$reply" in
		y | Y | yes | YES) return 0 ;;
		n | N | no | NO) return 1 ;;
		*) echo "Please answer y or n." >&2 ;;
		esac
	done
}

# Give up: print likely causes and abort. $1 is an optional context line.
_db_reset_failed() {
	[ -n "${1:-}" ] && echo "  $1" >&2
	echo "  Database reset FAILED. Check that the server is running, the bundle" >&2
	echo "  is stopped, and the credentials in portal-ext.properties are correct." >&2
	exit 1
}

# Run the drop/create. Uses engine/host/port/db/user/pass from the caller's
# scope (bash dynamic scoping). $1 empty = host client against host:port;
# otherwise a Docker container name to run the client inside via docker exec.
_run_reset() {
	local container="${1:-}"

	if [ "$engine" = postgres ]; then
		local terminate="SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$db' AND pid <> pg_backend_pid();"
		if [ -n "$container" ]; then
			docker exec -i -e PGPASSWORD="$pass" "$container" psql -U "$user" -d postgres -q -c "$terminate" >/dev/null 2>&1 || true
			docker exec -i -e PGPASSWORD="$pass" "$container" psql -U "$user" -d postgres -q -v ON_ERROR_STOP=1 \
				-c "DROP DATABASE IF EXISTS \"$db\";" -c "CREATE DATABASE \"$db\";"
		else
			PGPASSWORD="$pass" psql -h "$host" -p "$port" -U "$user" -d postgres -q -c "$terminate" >/dev/null 2>&1 || true
			PGPASSWORD="$pass" psql -h "$host" -p "$port" -U "$user" -d postgres -q -v ON_ERROR_STOP=1 \
				-c "DROP DATABASE IF EXISTS \"$db\";" -c "CREATE DATABASE \"$db\";"
		fi
	else
		local sql="DROP DATABASE IF EXISTS \`$db\`; CREATE DATABASE \`$db\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;"
		if [ -n "$container" ]; then
			docker exec -i "$container" mysql -u "$user" ${pass:+-p"$pass"} -e "$sql"
		else
			mysql -h "$host" -P "$port" -u "$user" ${pass:+-p"$pass"} -e "$sql"
		fi
	fi
}

# Host reset failed: show what portal-ext.properties expects and the running
# containers with their ports, then let the user pick one to retry the reset
# inside via docker exec.
_recover_via_docker() {
	echo >&2
	echo "  Could not reach the database directly." >&2
	echo "  portal-ext.properties expects: $engine \"$db\" at $host:$port (user $user)." >&2

	if ! command -v docker >/dev/null 2>&1; then
		echo "  Docker is not available to try a container." >&2
		_db_reset_failed
	fi

	local lines=()
	mapfile -t lines < <(docker ps --format '{{.Names}}\t{{.Ports}}' 2>/dev/null || true)
	if [ "${#lines[@]}" -eq 0 ]; then
		echo "  No running Docker containers to try." >&2
		_db_reset_failed
	fi

	echo "  Running Docker containers (the DB is usually the one publishing $port):" >&2
	local names=() i=1 line name ports
	for line in "${lines[@]}"; do
		name="${line%%$'\t'*}"
		ports="${line#*$'\t'}"
		names+=("$name")
		printf "    %2d) %-28s %s\n" "$i" "$name" "$ports" >&2
		i=$((i + 1))
	done

	if [ "$ASSUME_YES" = "1" ]; then
		echo "  (--yes given - not prompting. Re-run with --db-docker <container> to target one.)" >&2
		_db_reset_failed
	fi

	local choice
	while true; do
		if ! read -r -p "  Reset the DB inside which container? (number, or q to abort): " choice; then
			choice=q
		fi
		if [ "$choice" = q ] || [ "$choice" = Q ]; then
			echo "  Aborted - nothing was deleted." >&2
			exit 1
		fi
		if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#names[@]}" ]; then
			break
		fi
		echo "  Invalid selection - try again." >&2
	done

	local chosen="${names[$((choice - 1))]}"
	echo "  Retrying via docker exec $chosen ..."
	_lfrStep "Reset the database $db in $chosen" _run_reset "$chosen" || _db_reset_failed "Reset inside container $chosen failed."
	echo "  Database reset succeeded via container $chosen."
}

reset_database() {
	local portal_ext="$1"

	if [ ! -f "$portal_ext" ]; then
		echo "  No portal-ext.properties at $portal_ext - skipping database reset." >&2
		return 0
	fi

	local url user pass
	url="$(sed -nE 's/^[[:space:]]*jdbc\.default\.url=//p' "$portal_ext" | tail -n 1)"
	user="$(sed -nE 's/^[[:space:]]*jdbc\.default\.username=//p' "$portal_ext" | tail -n 1)"
	pass="$(sed -nE 's/^[[:space:]]*jdbc\.default\.password=//p' "$portal_ext" | tail -n 1)"

	if [ -z "$url" ]; then
		echo "  No jdbc.default.url in portal-ext.properties - skipping (data/ removal clears embedded DBs)." >&2
		return 0
	fi

	local base="${url%%\?*}"
	local engine hostport host rest port db

	if [[ "$base" == jdbc:postgresql://* ]]; then
		engine=postgres
		hostport="${base#jdbc:postgresql://}"
		port=5432
	elif [[ "$base" == jdbc:mysql://* || "$base" == jdbc:mariadb://* ]]; then
		engine=mysql
		hostport="${base#jdbc:*://}"
		port=3306
	else
		echo "  Unrecognized JDBC URL ($base) - skipping DB reset; data/ removal handles embedded DBs." >&2
		return 0
	fi

	host="${hostport%%[:/]*}"
	rest="${hostport#"$host"}"
	[[ "$rest" == :* ]] && { port="${rest#:}"; port="${port%%/*}"; }
	db="${base##*/}"

	# --db-docker forces the reset inside the named container.
	if [ -n "$DB_DOCKER" ]; then
		echo "  $engine via docker exec $DB_DOCKER: dropping and recreating \"$db\" (user $user)"
		_lfrStep "Reset the database $db in $DB_DOCKER" _run_reset "$DB_DOCKER" || _db_reset_failed "Reset inside container $DB_DOCKER failed."
		return 0
	fi

	# Otherwise try the host client (also reaches a Docker DB that publishes its
	# port); on failure, fall into the interactive container picker.
	echo "  $engine: dropping and recreating \"$db\" on $host:$port (user $user)"
	if ! _lfrStep "Reset the database $db" _run_reset ""; then
		_recover_via_docker
	fi
}

# Remove each existing path in the argument list, logging what went.
_remove_paths() {
	local target
	for target in "$@"; do
		if [ -e "$target" ]; then
			_lfrStep "Delete $target" rm -rf "$target"
			echo "  removed $target"
		fi
	done
}

# Full clean: reset the database and wipe all runtime state.
clean_bundle() {
	local liferay_home
	liferay_home="$(dirname "$TOMCAT_DIR")"

	echo "About to CLEAN this bundle (full):"
	echo "  Liferay home : $liferay_home"
	echo "  Tomcat       : $TOMCAT_DIR"
	echo "  Removes      : data work elasticsearch logs osgi/state, tomcat logs/work/temp"
	echo "  Database     : reset from $liferay_home/portal-ext.properties"
	echo
	confirm "This deletes data and DROPs the database. Proceed?" || {
		echo "Not confirmed; skipping the clean and starting the bundle as-is."
		echo
		return 0
	}

	# Reset the database first: it is the step most likely to fail (bad
	# credentials, server down, Docker-only network), and it exits on failure.
	# Doing it before the folder wipe avoids leaving wiped folders next to an
	# un-reset database.
	echo "Resetting database:"
	reset_database "$liferay_home/portal-ext.properties"

	echo "Cleaning bundle state:"
	_remove_paths \
		"$liferay_home/data" \
		"$liferay_home/work" \
		"$liferay_home/elasticsearch" \
		"$liferay_home/logs" \
		"$liferay_home/osgi/state" \
		"$TOMCAT_DIR/logs" \
		"$TOMCAT_DIR/work" \
		"$TOMCAT_DIR/temp"
	echo
}

# Cache clean: drop the OSGi state and work/temp caches so the next boot
# rebuilds the module cache and recompiles JSPs. Keeps data, logs, the search
# index, and the database.
clean_cache() {
	local liferay_home
	liferay_home="$(dirname "$TOMCAT_DIR")"

	echo "About to CLEAN CACHE for this bundle:"
	echo "  Liferay home : $liferay_home"
	echo "  Tomcat       : $TOMCAT_DIR"
	echo "  Removes      : osgi/state work, tomcat work/temp"
	echo "  Keeps        : data, logs, search index, database"
	echo
	confirm "Clear the OSGi state and work/temp caches?" || {
		echo "Not confirmed; skipping the cache clean and starting the bundle as-is."
		echo
		return 0
	}

	echo "Cleaning caches:"
	_remove_paths \
		"$liferay_home/osgi/state" \
		"$liferay_home/work" \
		"$TOMCAT_DIR/work" \
		"$TOMCAT_DIR/temp"
	echo
}

# --clean (full wipe) takes precedence over --clean-cache when both are given.
if [ "$CLEAN" = "1" ]; then
	clean_bundle
elif [ "$CLEAN_CACHE" = "1" ]; then
	clean_cache
fi

# Write the Elasticsearch sidecar configuration into the bundle's osgi/configs
# so parallel bundles don't fight over its ports. The HTTP port stays
# sidecarHttpPort="AUTO" (Liferay finds a free one on boot); the transport port
# is a fixed default that ES itself will auto-increment, so it is pinned below
# to a free, per-instance value (like the shutdown/arquillian ports) and bound
# to loopback. The file is rewritten every run, so a reused bundle always gets
# current ports. The source file names next to this script only supply the PID
# (config filename).
#
# The PID must match the Elasticsearch module the bundle ships. Older bundles
# carry com.liferay.portal.search.elasticsearch7.impl.jar; newer ones (master,
# 2025.q1+) carry elasticsearch8. On an ES8 bundle the ES7 PID is only read by
# a one-shot migration upgrade step, so injecting the ES7 file there
# re-triggers that migration on every start and races the search components
# into "Elasticsearch connection not found" errors during startup - remove a
# previously injected ES7 copy and install the ES8 file instead.
ELASTIC_SOURCE_ES7="$SCRIPT_DIR/com.liferay.portal.search.elasticsearch7.configuration.ElasticsearchConfiguration.config"
ELASTIC_SOURCE_ES8="$SCRIPT_DIR/com.liferay.portal.search.elasticsearch8.configuration.ElasticsearchConfiguration.config"

# osgi/ lives directly under the Liferay home (the tomcat's parent), whichever
# bundle layout we resolved. Neither osgi/ nor its configs/ subdir is guaranteed
# to exist yet on a fresh bundle - the portal only creates configs/ on first
# boot - so create the path ourselves. Skipping it would silently drop the
# connector configs (Arquillian, DataGuard, Elasticsearch) and let the
# fixed-port clash they guard against fire.
LIFERAY_HOME="$(dirname "$TOMCAT_DIR")"
LIFERAY_OSGI_DIR="$LIFERAY_HOME/osgi"
ELASTIC_TARGET_DIR="$LIFERAY_OSGI_DIR/configs"
mkdir -p "$ELASTIC_TARGET_DIR"

# Liferay's WabGenerator toRealPath()s osgi/war and osgi/portal-war at portal init
# (WabGenerator.activate -> _getRequiredForStartupContextPaths) to scan them for
# startup-ordered WARs. On a bundle where no WAR was ever deployed, osgi/war does
# not exist, so boot logs a NoSuchFileException (harmless but noisy, and it recurs
# after every --clean since these dirs are never recreated). Pre-create both as
# empty dirs so the scan finds nothing instead of throwing.
mkdir -p "$LIFERAY_OSGI_DIR/war" "$LIFERAY_OSGI_DIR/portal-war"

bundle_has_elasticsearch7() {
	compgen -G "$LIFERAY_OSGI_DIR/portal/com.liferay.portal.search.elasticsearch7.impl.jar" >/dev/null 2>&1 ||
		compgen -G "$LIFERAY_OSGI_DIR/modules/com.liferay.portal.search.elasticsearch7.impl.jar" >/dev/null 2>&1
}

if [ -n "$ELASTIC_TARGET_DIR" ]; then
	if bundle_has_elasticsearch7; then
		ELASTIC_SOURCE="$ELASTIC_SOURCE_ES7"
	else
		ELASTIC_SOURCE="$ELASTIC_SOURCE_ES8"

		# A leftover ES7 config on an ES8 bundle causes the startup noise
		# described above - drop it before installing the right one.
		ELASTIC_STALE="$ELASTIC_TARGET_DIR/$(basename "$ELASTIC_SOURCE_ES7")"
		if [ -f "$ELASTIC_STALE" ]; then
			rm "$ELASTIC_STALE"
			echo "Stale Elasticsearch 7 config removed (bundle uses Elasticsearch 8): $ELASTIC_STALE"
		fi
	fi

	# Only the filename (the PID) is taken from the source path; the contents
	# are generated after the ports are chosen (see write_elasticsearch_config).
	ELASTIC_TARGET="$ELASTIC_TARGET_DIR/$(basename "$ELASTIC_SOURCE")"
fi

HTTP_DEFAULT=8080
SHUTDOWN_DEFAULT=8005
AJP_DEFAULT=8009
HTTPS_DEFAULT=8443
JPDA_DEFAULT=8000
OSGI_CONSOLE_DEFAULT=11311
ES_TRANSPORT_DEFAULT=9301
GLOWROOT_DEFAULT=4000
ARQUILLIAN_DEFAULT=32763
DATA_GUARD_DEFAULT=42763

# How far above its default a non-8080 bundle's test connector is seeded, so it
# clears the ports the test JVM itself listens on (default+1 upwards).
TEST_CONNECTOR_BLOCK=40

is_port_free() {
	local port=$1
	if command -v ss >/dev/null 2>&1; then
		! ss -lnt "sport = :$port" 2>/dev/null | tail -n +2 | grep -q LISTEN
	elif command -v lsof >/dev/null 2>&1; then
		! lsof -i ":$port" -sTCP:LISTEN >/dev/null 2>&1
	else
		! netstat -lnt 2>/dev/null | awk '{print $4}' | grep -q ":$port$"
	fi
}

USED=()
already_chosen() {
	local port=$1
	local u
	for u in "${USED[@]:-}"; do
		[ "$u" = "$port" ] && return 0
	done
	return 1
}

choose_port() {
	local port=$1
	while already_chosen "$port" || ! is_port_free "$port"; do
		port=$((port + 1))
	done
	USED+=("$port")
	echo "$port"
}

HTTP_PORT=$(choose_port "$HTTP_DEFAULT")
# Tomcat's shutdown port (<Server port="...">) is bound only at the very END of
# startup, in StandardServer.await() - unlike the connectors, which bind
# immediately and stay bound. So when a sibling bundle is mid-boot, is_port_free
# reports 8005 as free even though that sibling will claim it seconds later, once
# both reach await(); the loser then dies with "Failed to create server shutdown
# socket ... Address already in use". The HTTP connector binds early and is a
# reliable per-instance discriminator, so derive the shutdown port's starting
# candidate from the HTTP offset instead of scanning 8005 independently. (Still
# run it through choose_port to handle a genuine, already-bound clash.)
SHUTDOWN_PORT=$(choose_port $((SHUTDOWN_DEFAULT + HTTP_PORT - HTTP_DEFAULT)))
AJP_PORT=$(choose_port "$AJP_DEFAULT")
HTTPS_PORT=$(choose_port "$HTTPS_DEFAULT")

JPDA_PORT=""
if [ "$DEBUG" = "1" ]; then
	JPDA_PORT=$(choose_port "$JPDA_DEFAULT")
fi

# Developer mode (portal-developer.properties) opens the OSGi Gogo telnet
# console on module.framework.properties.osgi.console=localhost:11311. A
# second bundle would fail to bind it ("Port 11311 already in use"), so pick a
# free port and override the portal property through Liferay's env-var
# mechanism. Harmless on bundles that don't run in developer mode.
OSGI_CONSOLE_PORT=$(choose_port "$OSGI_CONSOLE_DEFAULT")
export LIFERAY_MODULE_PERIOD_FRAMEWORK_PERIOD_PROPERTIES_PERIOD_OSGI_PERIOD_CONSOLE="localhost:$OSGI_CONSOLE_PORT"

# The Arquillian and DataGuard test connectors let a testIntegration run connect
# to a LIVE launcher bundle instead of a managed one. Together with the rest of
# the test-support bundles (com.liferay.portal.test, which exports
# com.liferay.portal.kernel.test, and the *.test.util jars) they ship in
# osgi/test, which a launcher boot never scans (osgi/test is not in
# module.framework.auto.deploy.dirs), so they are off by default and dev bundles
# stay lean. Pass --test/-t to make a bundle a test target: osgi/test is added to
# the scan (see the deploy-dirs override further below) so every test-support
# bundle resolves in place, and each connector's .config is seeded with a
# per-instance port from the HTTP offset.
#
# We do NOT copy the connectors into osgi/modules: with osgi/test scanned, a
# second copy of the same bundle in another scanned dir is a duplicate (same
# symbolic name + version) that fails Declarative Services with "Component
# descriptor entry not found". Seeding the .config is enough, since osgi/configs
# is always scanned.
#
# The offset keeps the default 8080 bundle on the default 32763 (so a managed
# testIntegration, which targets 32763 unless -Dliferay.arquillian.port is passed,
# still connects) while any parallel bundle lands a whole block higher, so two live
# test bundles never clash on the fixed ports (the old System.exit(-10) failure).
#
# The block matters: the ports just above the default belong to the CLIENT side of
# a run, not to us. The test JVM listens for results on <default>+1 upwards
# (SocketState._START_PORT = 32764), so seeding a parallel bundle's connector to
# <default>+1 made it fight the client of a run against the default bundle:
# "Encountered a problem while using 127.0.0.1:32764 ... Address already in use",
# and that bundle's connector then shut itself down.

# Seed one connector's per-instance port (its .config lives in osgi/configs, an
# always-scanned dir), on EVERY launch, whether or not --test was passed.
#
# A plain launch used to delete the seeded config instead, on the premise that
# without the osgi/test scan the connector never starts anyway. It does start: once
# --test has installed it, the connector stays installed in the framework state
# cache (osgi/state) and comes up on later boots even though its dir is no longer
# scanned - File Install only uninstalls a bundle whose FILE went away, and the jar
# is still sitting in osgi/test. With the config deleted, DS then activated it with
# no properties, i.e. on the hardcoded ArquillianConnector._DEFAULT_PORT (32763),
# which the 8080 bundle already holds - and its catch does System.exit(-10), so a
# forgotten --test killed the whole JVM on boot. Keeping the port pinned makes that
# leftover connector bind harmlessly on this bundle's own port.
#
# $1 label, $2 jar name, $3 config PID (filename), $4 default port, $5 out-var name.
seed_test_connector() {
	local label="$1" jar="$2" pid="$3" default="$4" outvar="$5" port
	local src="$LIFERAY_OSGI_DIR/test/$jar"
	local config="$LIFERAY_OSGI_DIR/configs/$pid.config"

	[ -f "$src" ] || return 0

	# Deterministic offset from the (already de-conflicted) HTTP port, NOT
	# choose_port: distinct HTTP ports already give distinct connector ports, and
	# a fixed mapping keeps the default 8080 bundle on the default port so a managed
	# testIntegration still connects. choose_port would bump it whenever a sibling
	# transiently holds the port, desyncing exactly that case. Every other bundle
	# starts a block above the default, leaving <default>+1 upwards to the test
	# JVM's own result listener (see the note above).
	if [ "$HTTP_PORT" = "$HTTP_DEFAULT" ]; then
		port="$default"
	else
		port=$((default + TEST_CONNECTOR_BLOCK + HTTP_PORT - HTTP_DEFAULT))
	fi
	printf 'port="%s"\n' "$port" >"$config"
	printf -v "$outvar" '%s' "$port"
	echo "$label connector pinned to port $port (default $default)"
}

ARQUILLIAN_PORT=""
DATA_GUARD_PORT=""
seed_test_connector "Arquillian" \
	"com.liferay.arquillian.extension.junit.bridge.connector.jar" \
	"com.liferay.arquillian.extension.junit.bridge.connector.ArquillianConnector" \
	"$ARQUILLIAN_DEFAULT" ARQUILLIAN_PORT
seed_test_connector "DataGuard" \
	"com.liferay.data.guard.connector.jar" \
	"com.liferay.data.guard.connector.DataGuardConnector" \
	"$DATA_GUARD_DEFAULT" DATA_GUARD_PORT
[ -n "$ARQUILLIAN_PORT$DATA_GUARD_PORT" ] && echo

# The embedded Elasticsearch sidecar binds a transport port (default 9300) late
# in OSGi startup, so - like the shutdown/arquillian ports - scanning it
# independently races a still-booting sibling. Seed from the HTTP offset only
# when we have an osgi/configs dir to write the value into.
ES_TRANSPORT_PORT=""
if [ -n "${ELASTIC_TARGET:-}" ]; then
	ES_TRANSPORT_PORT=$(choose_port $((ES_TRANSPORT_DEFAULT + HTTP_PORT - HTTP_DEFAULT)))
fi

# Glowroot's embedded UI binds its web port (default 4000) when the agent is
# present. Only bundles that actually ship glowroot/admin.json need remapping;
# skip the rest so we don't reserve a port for nothing.
GLOWROOT_ADMIN="$LIFERAY_HOME/glowroot/admin.json"
GLOWROOT_PORT=""
if [ -f "$GLOWROOT_ADMIN" ]; then
	GLOWROOT_PORT=$(choose_port $((GLOWROOT_DEFAULT + HTTP_PORT - HTTP_DEFAULT)))
fi

# (Re)write the Elasticsearch sidecar config with the chosen transport port,
# every run, so a reused bundle never keeps a stale or colliding value.
if [ -n "$ES_TRANSPORT_PORT" ]; then
	cat >"$ELASTIC_TARGET" <<EOF
sidecarHttpPort="AUTO"
transportTcpPort="$ES_TRANSPORT_PORT"
networkBindHost="127.0.0.1"
networkPublishHost="127.0.0.1"
EOF
	echo "Elasticsearch config written: $ELASTIC_TARGET (http AUTO, transport $ES_TRANSPORT_PORT)"
	echo
fi

# Remap the Glowroot web port in place (jq only; skip with a note otherwise).
if [ -n "$GLOWROOT_PORT" ]; then
	if command -v jq >/dev/null 2>&1; then
		_gr_tmp="$GLOWROOT_ADMIN.tmp"
		if jq ".web.port = $GLOWROOT_PORT" "$GLOWROOT_ADMIN" >"$_gr_tmp"; then
			mv "$_gr_tmp" "$GLOWROOT_ADMIN"
			echo "Glowroot web port set to $GLOWROOT_PORT in $GLOWROOT_ADMIN"
			echo
		else
			rm -f "$_gr_tmp"
			echo "Could not rewrite $GLOWROOT_ADMIN - leaving Glowroot port unchanged." >&2
		fi
	else
		echo "glowroot/admin.json present but jq is not installed - leaving Glowroot port unchanged." >&2
	fi
fi

# The portal's own inet socket address defaults to :8080; on a non-default HTTP
# port that mismatch breaks features that resolve the instance's web address.
# Pin it to the resolved port every run - always, not just when non-default -
# so a run that lands back on 8080 overwrites a stale value from an earlier run.
set_portal_ext_prop() {
	local file=$1 key=$2 value=$3
	touch "$file"
	local escaped="${key//./\\.}"
	sed -i -E "/^[[:space:]]*${escaped}=/d" "$file"
	[ -s "$file" ] && [ -n "$(tail -c1 "$file")" ] && echo "" >>"$file"
	echo "${key}=${value}" >>"$file"
}

set_portal_ext_prop "$LIFERAY_HOME/portal-ext.properties" \
	portal.instance.inet.socket.address "localhost:$HTTP_PORT"
echo "portal.instance.inet.socket.address set to localhost:$HTTP_PORT"
echo

# Test mode (--test) needs the test-support bundles - com.liferay.portal.test
# (exports com.liferay.portal.kernel.test), the *.test.util jars, and the
# Arquillian/DataGuard connectors - on the module path so a testIntegration run
# against this live bundle can resolve their imports. They ship in osgi/test,
# which a launcher boot never scans. Rather than copy ~70 jars into osgi/modules
# (stale copies, and a duplicate of anything already there fails DS with
# "Component descriptor entry not found"), scan osgi/test in place - exactly like a
# managed testIntegration boot - by adding it to module.framework.auto.deploy.dirs.
# Without --test we remove the override so a plain boot stays lean.
portal_ext="$LIFERAY_HOME/portal-ext.properties"
if [ "$TEST" = 1 ]; then
	set_portal_ext_prop "$portal_ext" module.framework.auto.deploy.dirs \
		'${module.framework.client.extensions.dir},${module.framework.configs.dir},${module.framework.marketplace.dir},${module.framework.modules.dir},${module.framework.portal.dir},${module.framework.portal.war.dir},${module.framework.base.dir}/test'
	echo "module.framework.auto.deploy.dirs set to scan osgi/test (--test)"

	# With osgi/test scanned, any copy of an osgi/test jar left in osgi/modules is a
	# duplicate bundle (same symbolic name + version) that fails DS with "Component
	# descriptor entry not found". Remove those copies; the originals stay in
	# osgi/test. This also cleans up jars a prior copy-based --test, or a manual
	# copy, left behind.
	cleared=0
	for src in "$LIFERAY_OSGI_DIR"/test/*.jar; do
		[ -f "$src" ] || continue
		dup="$LIFERAY_OSGI_DIR/modules/$(basename "$src")"
		if [ -f "$dup" ]; then
			rm -f "$dup"
			cleared=$((cleared + 1))
		fi
	done
	[ "$cleared" -gt 0 ] && echo "Cleared $cleared duplicate test jar(s) from osgi/modules (kept in osgi/test)"
	echo
elif [ -f "$portal_ext" ]; then
	# Lean launch: stop scanning osgi/test.
	sed -i -E '/^[[:space:]]*module\.framework\.auto\.deploy\.dirs=/d' "$portal_ext"
fi

print_port() {
	local label=$1
	local resolved=$2
	local default=$3
	if [ "$resolved" = "$default" ]; then
		printf "  %-10s %s\n" "$label" "$resolved"
	else
		printf "  %-10s %s   (default %s was busy)\n" "$label" "$resolved" "$default"
	fi
}

# Print the resolved ports. Called at the very end, right before Tomcat's log
# stream starts, so the table stays on screen as the last thing the user sees.
print_selected_ports() {
	echo "Selected ports:"
	print_port "HTTP" "$HTTP_PORT" "$HTTP_DEFAULT"
	print_port "SHUTDOWN" "$SHUTDOWN_PORT" "$SHUTDOWN_DEFAULT"
	print_port "AJP" "$AJP_PORT" "$AJP_DEFAULT"
	print_port "HTTPS" "$HTTPS_PORT" "$HTTPS_DEFAULT"
	print_port "OSGI" "$OSGI_CONSOLE_PORT" "$OSGI_CONSOLE_DEFAULT"
	if [ -n "$ES_TRANSPORT_PORT" ]; then
		print_port "ES-TRANS" "$ES_TRANSPORT_PORT" "$ES_TRANSPORT_DEFAULT"
	fi
	if [ -n "$GLOWROOT_PORT" ]; then
		print_port "GLOWROOT" "$GLOWROOT_PORT" "$GLOWROOT_DEFAULT"
	fi
	if [ -n "$ARQUILLIAN_PORT" ]; then
		print_port "ARQUILLIAN" "$ARQUILLIAN_PORT" "$ARQUILLIAN_DEFAULT"
	fi
	if [ -n "$DATA_GUARD_PORT" ]; then
		print_port "DATAGUARD" "$DATA_GUARD_PORT" "$DATA_GUARD_DEFAULT"
	fi
	if [ -n "$JPDA_PORT" ]; then
		print_port "JPDA" "$JPDA_PORT" "$JPDA_DEFAULT"
	fi
}

# Pin a compact port summary to the terminal title/tab (OSC) so it stays visible
# while Tomcat's log stream scrolls. TTY-only, so no escapes leak into a pipe.
set_terminal_title() {
	[ -t 1 ] || return 0
	printf '\033]0;%s\007' "$*"
}

# The status-bar lines, all ASCII so the field width stays byte-accurate. Each one is
# the whole of its text, never cut to the terminal: _status_bar_wrap breaks a line that
# does not fit into more rows, so the panel grows instead of losing text.
# First line: the branch of each checkout that deploys into the bundle, then the
# bundle path.
_status_bar_path_line() {
	printf ' %s%s' "${BUNDLE_BRANCHES:+$BUNDLE_BRANCHES > }" "$BUNDLE"
}

# Line the "p" key opens: the ports.
_status_bar_ports_line() {
	printf ' HTTP %s  HTTPS %s  OSGI %s%s%s%s%s' "$HTTP_PORT" "$HTTPS_PORT" "$OSGI_CONSOLE_PORT" \
		"${ES_TRANSPORT_PORT:+  ES $ES_TRANSPORT_PORT}" \
		"${GLOWROOT_PORT:+  GR $GLOWROOT_PORT}" \
		"${ARQUILLIAN_PORT:+  ARQ $ARQUILLIAN_PORT}" \
		"${JPDA_PORT:+  DBG $JPDA_PORT}"
}

# Second line: the editor URL, the flags this launch was given, then the key hint. The
# URL uses the LAN IP (so it works both on this machine and from another device on the
# same network) and falls back to localhost when the IP cannot be resolved.
_status_bar_url_line() {
	printf ' http://%s:%s/%s | Ctrl+C stop then f to force, p - ports%s' "${LAN_IP:-localhost}" "$HTTP_PORT" \
		"${LAUNCH_FLAGS:+ | $LAUNCH_FLAGS}" "${BUNDLE_WORKTREES:+, w - worktree}"
}

# Line the "w" key opens: the worktree of every checkout that deploys into the bundle,
# its own first and the ones lfrShare repointed at it after.
_status_bar_worktrees_line() {
	printf ' %s' "$BUNDLE_WORKTREES"
}

# The panel's colours, the ones the lfrTools pickers use, on a dark grey band rather
# than reverse video so they read. Only foreground codes are set inside a row, so the
# band's background carries through to the reset at its end.
STATUS_BAR_BG=$'\033[48;5;236m'
STATUS_BAR_BLUE=$'\033[34m'         # the URL, the link blue of the Claude Code status line
STATUS_BAR_YELLOW=$'\033[38;5;229m' # the bundle folder
STATUS_BAR_BRANCH=$'\033[38;5;117m' # the branches, light blue like the URL and the pickers' branch
STATUS_BAR_PINK=$'\033[38;5;218m'   # the port numbers
STATUS_BAR_LGREY=$'\033[38;5;250m'  # the first folder of the path, the port labels, the stop hint
STATUS_BAR_KEY=$'\033[38;5;254m'    # the keys in the hint, lighter than the text around them
STATUS_BAR_GREEN=$'\033[38;5;157m'  # the launch flags
STATUS_BAR_GREY=$'\033[38;5;245m'   # the parent folders, the | separators
STATUS_BAR_OFF=$'\033[0m'

# Colour one line, whole and before it is wrapped ($1 names it, $2 is the text), so
# the colours follow its fields wherever the rows break: each branch in light blue, with
# its repo in brackets coloured like the bundle path, then the > in grey, then the
# path's first folder in light grey, its other parent folders in grey and the bundle
# folder in light yellow; each port label in
# light grey and its number in light pink; the URL in the status line blue, the
# flags in light green, the hint in light grey with its keys lighter, the worktrees
# coloured like the bundle path and the | between them in grey. The checkouts are split off before
# the path's sed, and each branch before its repo's, since a branch can hold a "/"
# that the sed would read as a path.
_status_bar_color() {
	local text="$2" segment first=1 out="" checkouts="" item branch

	case "$1" in
		path)
			if [ "${text#* > }" != "$text" ]; then
				checkouts="${text%% > *}"
				checkouts="${checkouts# }"
				text="${text#* > }"
				out=" "
			fi
			while [ -n "$checkouts" ]; do
				item="${checkouts%%, *}"
				branch="${item%% *}"
				out+="${STATUS_BAR_BRANCH}${branch}$(printf '%s' "${item#"$branch"}" | sed -E \
					"s#^ \\((/[^/]+)?(.*/)?([^/ )]+)# ${STATUS_BAR_GREY}(${STATUS_BAR_LGREY}\\1${STATUS_BAR_GREY}\\2${STATUS_BAR_YELLOW}\\3${STATUS_BAR_GREY}#")"
				if [ "$item" = "$checkouts" ]; then
					out+="${STATUS_BAR_GREY} > "
					break
				fi
				out+="${STATUS_BAR_GREY}, "
				checkouts="${checkouts#*, }"
			done
			out+="$(printf '%s' "$text" | sed -E \
				"s#^( ?)(/[^/]+)?(.*/)([^/ ]+)#\\1${STATUS_BAR_LGREY}\\2${STATUS_BAR_GREY}\\3${STATUS_BAR_YELLOW}\\4#")"
			;;
		ports)
			out="$(printf '%s' "$text" | sed -E \
				"s#([A-Z]+) ([0-9]+)#${STATUS_BAR_LGREY}\\1 ${STATUS_BAR_PINK}\\2#g")"
			;;
		url)
			while [ -n "$text" ]; do
				segment="${text%% | *}"
				[ "$first" = 1 ] || out+="${STATUS_BAR_GREY} | "
				case "$first:$segment" in
					1:*) out+="${STATUS_BAR_BLUE}$segment" ;;
					*:Ctrl+C*)
						out+="${STATUS_BAR_KEY}$(printf '%s' "$segment" | sed -E \
							-e "s#^Ctrl\\+C#&${STATUS_BAR_LGREY}#" \
							-e "s# then f # then ${STATUS_BAR_KEY}f${STATUS_BAR_LGREY} #" \
							-e "s#, ([pw]) - #, ${STATUS_BAR_KEY}\\1${STATUS_BAR_LGREY} - #g")"
						;;
					*) out+="${STATUS_BAR_GREEN}$segment" ;;
				esac
				first=0
				[ "$segment" = "$text" ] && break
				text="${text#* | }"
			done
			;;
		worktrees)
			out="$(printf '%s' "$text" | sed -E \
				"s#(/[^/ ,]+)(/[^ ,]*/)([^/ ,]+)#${STATUS_BAR_LGREY}\\1${STATUS_BAR_GREY}\\2${STATUS_BAR_YELLOW}\\3${STATUS_BAR_GREY}#g")"
			;;
	esac

	printf '%s%s%s' "$STATUS_BAR_BG" "$out" "$STATUS_BAR_OFF"
}

# Break a coloured line (on stdin) into rows of at most $1 columns, one per output line.
# A row breaks at its last place a break is allowed: before a word, or after a "/" inside
# a path, so a path wraps between folders and a field is not cut in two. Not inside the
# URL's http://, not after the "/" that opens a path, not between a port label and its
# number (ES 9303), and not on either side of a " - " or before a flag (p - ports, -t),
# so a key stays with what it does. Only a word wider than the whole row is broken
# mid-word, and a space that falls on a break is dropped. Each row opens with the band's
# background and the colour in effect where it starts, and is padded to the full width
# before its reset, so the band spans the row.
_status_bar_wrap() {
	awk -v cols="$1" -v bg="$STATUS_BAR_BG" -v off="$STATUS_BAR_OFF" '
		function emit(text, width) {
			printf "%s%" (cols - width) "s%s\n", text, "", off
		}
		{
			line = $0
			row = bg
			width = 0
			color = ""
			cut = 0
			last = ""
			beforeLast = ""
			while (line != "") {
				if (match(line, /^\033\[[0-9;]*m/)) {
					code = substr(line, 1, RLENGTH)
					line = substr(line, RLENGTH + 1)
					if (code != bg && code != off) {
						row = row code
						color = code
					}
					continue
				}
				char = substr(line, 1, 1)
				line = substr(line, 2)
				if (width > 1 && ((last == " " && char != " " && char != "-" && beforeLast != "-" && !(char ~ /[0-9]/ && beforeLast ~ /[A-Z]/)) || (last == "/" && beforeLast !~ /[ (:\/]/ && char != ")"))) {
					cut = length(row)
					cutWidth = width
					cutColor = color
				}
				if (width == cols) {
					if (char == " ") {
						emit(row, width)
						row = bg color
						width = 0
						cut = 0
						last = ""
						beforeLast = ""
						continue
					}
					if (cut) {
						emit(substr(row, 1, cut), cutWidth)
						line = substr(row, cut + 1) char line
						row = bg cutColor
						color = cutColor
						width = 0
						cut = 0
						last = ""
						beforeLast = ""
						continue
					}
					emit(row, width)
					row = bg color
					width = 0
				}
				row = row char
				width++
				beforeLast = last
				last = char
			}
			emit(row, width)
		}'
}

# The rows of one panel line ($1 names it) at $2 columns, coloured and wrapped.
_status_bar_rows() {
	_status_bar_color "$1" "$("_status_bar_${1}_line")" | _status_bar_wrap "$2"
}

_STATUS_BAR_ON=0
_STATUS_BAR_ROWS=0
_STATUS_BAR_PORTS=0
_STATUS_BAR_WORKTREES=0

# Echo the row the cursor is on, asked of the terminal itself: DSR (\033[6n) is
# answered with ESC[<row>;<col>R on the terminal's input, so it is read back from
# /dev/tty rather than from stdin, which a background Tomcat has taken over.
# Echoes nothing when there is no terminal to ask or the reply does not arrive,
# leaving the caller to fall back to a fixed row.
_cursor_row() {
	local row=""
	# The braces matter: on `exec` itself a failing redirect still reports through
	# the shell's own stderr, so the 2>/dev/null has to wrap the command, not ride
	# on it, or a run without a terminal prints "/dev/tty: No such device".
	{ exec 3<>/dev/tty; } 2>/dev/null || return 0
	printf '\033[6n' >&3
	IFS='[;' read -rsd R -t 0.3 -u 3 _ row _ 2>/dev/null || row=""
	exec 3<&- 3>&- 2>/dev/null
	case "$row" in "" | *[!0-9]*) return 0 ;; esac
	printf '%s' "$row"
}

# Reserve the bottom rows (a DECSTBM scroll region over the rest of the screen) and
# draw the status panel there, coloured by _status_bar_color, so Tomcat's logs scroll
# above it while the bundle and the URL stay pinned. The panel is the path and the URL
# lines, plus the ports line while "p" has it open and the worktrees line while "w" has
# it open, each wrapped by _status_bar_wrap into as many rows as its text needs. It
# keeps at least three rows of log above it, and gives up its last rows only past that.
# No-op on short terminals, where the reserved rows would leave too little to read.
#
# Setting the region homes the cursor (DECSTBM does that by definition), so the
# row the output had reached has to be put back afterwards, or the log would
# either overwrite this launch's own header from the top or, with a fixed jump to
# the region's last row, open a screenful of blank lines and start at the bottom.
# The row is clamped into the region, since a cursor left on one of the panel rows
# would write over the panel and never scroll (it sits outside the region).
#
# When the panel grows, the log is scrolled up first by the rows it gains, so the
# new rows cover blank lines and not the last lines of the log. When it shrinks, the
# rows it gives back are cleared, since they join the region still showing the
# panel rows they held.
_setup_status_bar() {
	local rows cols row text line i previous="$_STATUS_BAR_ROWS"
	local lines=(path url) panel=()
	[ "$_STATUS_BAR_PORTS" = 1 ] && lines+=(ports)
	[ "$_STATUS_BAR_WORKTREES" = 1 ] && [ -n "$BUNDLE_WORKTREES" ] && lines+=(worktrees)
	rows=$(tput lines 2>/dev/null || echo 24)
	cols=$(tput cols 2>/dev/null || echo 80)
	[ "$rows" -ge 10 ] 2>/dev/null || return 0
	for line in "${lines[@]}"; do
		mapfile -t -O "${#panel[@]}" panel < <(_status_bar_rows "$line" "$cols")
	done
	[ "${#panel[@]}" -le "$((rows - 3))" ] || panel=("${panel[@]:0:rows - 3}")
	row="$(_cursor_row)"
	if [ "$previous" -gt 0 ] && [ "${#panel[@]}" -gt "$previous" ]; then
		printf '\033[%d;1H' "$((rows - previous))"
		for ((i = previous; i < ${#panel[@]}; i++)); do
			printf '\n'
		done
		[ -n "$row" ] && row=$((row - ${#panel[@]} + previous))
		[ -n "$row" ] && [ "$row" -lt 1 ] && row=1
	fi
	if [ -z "$row" ] || [ "$row" -gt "$((rows - ${#panel[@]}))" ]; then
		row=$((rows - ${#panel[@]}))
	fi
	printf '\033[1;%dr' "$((rows - ${#panel[@]}))"               # scroll region = all but the panel rows
	for ((i = rows - previous + 1; i <= rows - ${#panel[@]}; i++)); do
		printf '\033[%d;1H\033[2K' "$i"                          # rows the panel gave back
	done
	i=$((rows - ${#panel[@]} + 1))
	for text in "${panel[@]}"; do
		printf '\033[%d;1H%s' "$i" "$text"
		i=$((i + 1))
	done
	printf '\033[%d;1H' "$row"                                   # cursor back where the output was
	_STATUS_BAR_ON=1
	_STATUS_BAR_ROWS="${#panel[@]}"
}

# Undo _setup_status_bar: restore the full-screen scroll region and clear the
# panel rows so the returning shell prompt sees a clean terminal.
_teardown_status_bar() {
	[ "$_STATUS_BAR_ON" = 1 ] || return 0
	local rows
	rows=$(tput lines 2>/dev/null || echo 24)
	printf '\033[r\033[%d;1H\033[J\n' "$((rows - _STATUS_BAR_ROWS + 1))"
}

# Read current ports out of server.xml so we know whether we need to write.
read_port() {
	local pattern=$1
	grep -oE "$pattern" "$SERVER_XML" | head -n 1 | grep -oE 'port="[0-9]+"' | grep -oE '[0-9]+' || true
}

CURRENT_SHUTDOWN=$(grep -oE '<Server port="[0-9]+"' "$SERVER_XML" | head -n 1 | grep -oE '[0-9]+' || true)
CURRENT_HTTP=$(read_port '<Connector[^>]*port="[0-9]+"[^>]*protocol="HTTP/1\.1"')
CURRENT_AJP=$(read_port '<Connector[^>]*port="[0-9]+"[^>]*protocol="AJP/1\.3"')
CURRENT_AJP_ALT=$(read_port 'protocol="AJP/1\.3"[^>]*port="[0-9]+"')
CURRENT_HTTPS=$(grep -oE 'redirectPort="[0-9]+"' "$SERVER_XML" | head -n 1 | grep -oE '[0-9]+' || true)

# AJP block in Liferay can have port="" before or after protocol="" - try both.
if [ -z "$CURRENT_AJP" ] && [ -n "$CURRENT_AJP_ALT" ]; then
	CURRENT_AJP="$CURRENT_AJP_ALT"
fi

needs_update=false
[ "$CURRENT_SHUTDOWN" != "$SHUTDOWN_PORT" ] && needs_update=true
[ "$CURRENT_HTTP" != "$HTTP_PORT" ] && needs_update=true
[ "$CURRENT_AJP" != "$AJP_PORT" ] && needs_update=true
[ "$CURRENT_HTTPS" != "$HTTPS_PORT" ] && needs_update=true

if $needs_update; then
	BACKUP="$SERVER_XML.bak.$(date +%Y%m%d-%H%M%S)"
	cp "$SERVER_XML" "$BACKUP"
	echo "server.xml backed up to $BACKUP"

	# Shutdown port - <Server port="..."
	if [ -n "$CURRENT_SHUTDOWN" ]; then
		sed -i -E "s|(<Server[[:space:]]+port=\")[0-9]+(\")|\1$SHUTDOWN_PORT\2|" "$SERVER_XML"
	fi

	# HTTP port - Connector with protocol="HTTP/1.1"
	if [ -n "$CURRENT_HTTP" ]; then
		# Replace every Connector that declares protocol="HTTP/1.1"
		# in case there are two (Liferay sometimes ships a commented-out
		# alternative with the same port).
		sed -i -E "/protocol=\"HTTP\/1\.1\"/{s|port=\"$CURRENT_HTTP\"|port=\"$HTTP_PORT\"|}" "$SERVER_XML"
	fi

	# AJP port - Connector with protocol="AJP/1.3"
	if [ -n "$CURRENT_AJP" ]; then
		sed -i -E "/protocol=\"AJP\/1\.3\"/{s|port=\"$CURRENT_AJP\"|port=\"$AJP_PORT\"|}" "$SERVER_XML"
	fi

	# HTTPS / redirectPort - referenced from HTTP and AJP connectors.
	if [ -n "$CURRENT_HTTPS" ]; then
		sed -i -E "s|redirectPort=\"$CURRENT_HTTPS\"|redirectPort=\"$HTTPS_PORT\"|g" "$SERVER_XML"
		# Also patch the HTTPS connector(s) themselves if their port differed.
		sed -i -E "/protocol=\"org\.apache\.coyote\.http11\.Http11(Nio|Apr)Protocol\"/{s|port=\"$CURRENT_HTTPS\"|port=\"$HTTPS_PORT\"|}" "$SERVER_XML"
	fi

	echo "server.xml updated."
fi

# Decide which JDK to run with - explicit --jdk wins, then JAVA_HOME from the
# shell, then a heuristic based on the bundle name.
choose_jdk() {
	local bundle_name
	bundle_name="$(basename "$BUNDLE")"

	# Strip a trailing /liferay-dxp on inner-folder calls.
	if [ "$bundle_name" = "liferay-dxp" ]; then
		bundle_name="$(basename "$(dirname "$BUNDLE")")"
	fi

	case "$bundle_name" in
		liferay-portal-6.*|liferay-dxp-digital-enterprise-7.0.*|liferay-dxp-7.0.*|liferay-dxp-7.1.*)
			echo "$JDK_8"
			;;
		liferay-dxp-7.2.*|liferay-dxp-7.3.*|liferay-dxp-tomcat-7.3.*)
			echo "$JDK_11"
			;;
		liferay-dxp-7.4.*|liferay-dxp-tomcat-7.4.*|liferay-dxp-tomcat-2023.*|liferay-dxp-tomcat-2024.*)
			echo "$JDK_11"
			;;
		liferay-dxp-tomcat-2025.*|liferay-dxp-tomcat-2026.*)
			echo "$JDK_17"
			;;
		*)
			# Unknown (dev bundles built from master) - fall back to JDK 21.
			echo "$JDK_21"
			;;
	esac
}

if [ -n "$JDK_OVERRIDE" ]; then
	JDK_PATH="$JDK_OVERRIDE"
	JDK_SOURCE="(--jdk override)"
elif [ -n "${JAVA_HOME:-}" ]; then
	JDK_PATH="$JAVA_HOME"
	JDK_SOURCE="(JAVA_HOME)"
else
	JDK_PATH="$(choose_jdk)"
	JDK_SOURCE="(auto-detected for $(basename "$BUNDLE"))"
fi

if [ ! -x "$JDK_PATH/bin/java" ]; then
	echo "Selected JDK has no bin/java: $JDK_PATH" >&2
	echo "Pass --jdk /path/to/jdk or export JAVA_HOME to choose another." >&2
	exit 1
fi

export JAVA_HOME="$JDK_PATH"
export JRE_HOME="$JDK_PATH"
export PATH="$JDK_PATH/bin:$PATH"

# The primary LAN IP, so the portal can be reached from another device on the
# same network. Prefer the source address the kernel uses to reach outside (the
# real outbound interface); fall back to the first hostname -I address.
LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
[ -z "$LAN_IP" ] && LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"

# The checkouts that deploy into this bundle, for the status bar, read once at launch
# through the helpers lfrBundles labels its list with. BUNDLE_BRANCHES is the branch
# alone, or, when more than one checkout deploys into the bundle, each branch with its
# repo name, as in that list. BUNDLE_WORKTREES is the full path of each checkout,
# with "(shared)" on the ones lfrShare repointed at this bundle. Both list the
# bundle's own checkouts first, since the shared column sorts empty first, and keep
# the repo order within each group, since the sort is stable. A subshell, so the
# helpers and their settings stay out of this script.
BUNDLE_CHECKOUTS="$(
	set +eu
	. "$SCRIPT_DIR/../LfrCommon/lfr-repo-list.sh"
	. "$SCRIPT_DIR/../LfrCommon/lfr-bundle-list.sh"
	. "$SCRIPT_DIR/lfr-bundle.sh"
	map="$(_lfrBundleRepoBranches | sort -s -t$'\t' -k4,4)"
	branches="$(_lfrBundleRepoLabel "$BUNDLE" "$map" branch)"
	case "$branches" in
		*", "*) branches="$(_lfrBundleRepoLabel "$BUNDLE" "$map" branch-repo)" ;;
	esac
	printf '%s\n%s' "$(_lfrBundleRepoLabel "$BUNDLE" "$map" repo)" "$branches"
)" || BUNDLE_CHECKOUTS=""
BUNDLE_WORKTREES="${BUNDLE_CHECKOUTS%%$'\n'*}"
BUNDLE_BRANCHES="${BUNDLE_CHECKOUTS#*$'\n'}"

# The build writes -Xmx2560m into setenv.sh (app.server.jvm.mem), and setenv.sh
# adds it to CATALINA_OPTS after our environment, so it wins over JAVA_OPTS and
# over each flag that we export. An upgrade test ran out of that heap on
# 2026-12-16 and 2026-12-18. Raise a smaller -Xmx in setenv.sh to HEAP_MAX_MB.
# Keep a larger one. Set on 2026-12-18.
HEAP_LINE="${HEAP_MAX_MB} MB"
_setenv="$TOMCAT_DIR/bin/setenv.sh"
_xmx=""
[ -f "$_setenv" ] && _xmx="$(grep -oE -- '-Xmx[0-9]+[mMgG]' "$_setenv" | tail -1 || true)"
if [ -n "$_xmx" ]; then
	_xmx_mb="${_xmx#-Xmx}"
	case "$_xmx_mb" in
	*[gG]) _xmx_mb=$(( ${_xmx_mb%?} * 1024 )) ;;
	*) _xmx_mb="${_xmx_mb%?}" ;;
	esac
	if [ "$_xmx_mb" -lt "$HEAP_MAX_MB" ]; then
		sed -i -E "s/-Xmx[0-9]+[mMgG]/-Xmx${HEAP_MAX_MB}m/g" "$_setenv"
		HEAP_LINE="${HEAP_MAX_MB} MB (raised in setenv.sh from ${_xmx#-Xmx})"
	else
		HEAP_LINE="${_xmx_mb} MB (from setenv.sh)"
	fi
else
	export CATALINA_OPTS="${CATALINA_OPTS:-} -Xmx${HEAP_MAX_MB}m"
fi
unset _setenv _xmx _xmx_mb

echo
echo "Starting Liferay (Ctrl+C to stop; then press f to force-kill if it hangs)."
echo "  Editor / portal: http://${LAN_IP:-localhost}:$HTTP_PORT/ (reachable from this machine and other devices on the network)"
echo "  Logs           : $TOMCAT_DIR/logs/catalina.out"
echo "  JDK            : $JDK_PATH $JDK_SOURCE"
echo "  Memory         : $MEM_AVAILABLE_GB GB RAM and $MEM_SWAP_FREE_GB GB swap free before this start (a bundle takes about 4 GB)"
echo "  Heap           : $HEAP_LINE"
echo "  Heap dumps     : $HEAP_DUMP_DIR"
if [ "$TEST" = 1 ] && [ -n "$ARQUILLIAN_PORT" ]; then
	echo "  Arquillian     : port $ARQUILLIAN_PORT (binds late in boot; run testIntegration with -Dliferay.arquillian.port=$ARQUILLIAN_PORT)"
fi

if [ "$DEBUG" = "1" ]; then
	# Bind the JPDA listener to all interfaces (the asterisk) so a remote
	# debugger can attach. JPDA_SUSPEND=y makes the JVM wait for a debugger
	# before continuing startup; n (the default) starts without waiting.
	#
	# Export the full JPDA_OPTS rather than JPDA_ADDRESS: catalina.sh sources
	# the bundle's setenv.sh after our environment, and Liferay setenv.sh
	# files hardcode JPDA_ADDRESS="8000" - which would override our chosen
	# port and collide with an already-running bundle. catalina.sh leaves a
	# non-empty JPDA_OPTS untouched.
	export JPDA_OPTS="-agentlib:jdwp=transport=dt_socket,address=*:$JPDA_PORT,server=y,suspend=$JPDA_SUSPEND"

	echo "  Debug attach   : localhost:$JPDA_PORT (transport=dt_socket, suspend=$JPDA_SUSPEND)"
fi

# Pin the key ports to the terminal title, and print the full table as the last
# thing before Tomcat's log stream buries the earlier output.
term_title="Liferay $(basename "$BUNDLE") http:$HTTP_PORT"
[ -n "$JPDA_PORT" ] && term_title="$term_title dbg:$JPDA_PORT"
set_terminal_title "$term_title"

echo
print_selected_ports
echo

# Kill a process and all its descendants (children first) with the given signal.
# Force-stop uses this so the whole Tomcat tree dies, including the Elasticsearch
# sidecar child process, not just the top JVM.
_kill_tree() {
	local pid="$1" sig="$2" child
	for child in $(pgrep -P "$pid" 2>/dev/null); do
		_kill_tree "$child" "$sig"
	done
	kill -"$sig" "$pid" 2>/dev/null || true
}

# Ctrl+C handler, in effect only while the bundle runs in this terminal
# (installed just before the wait loop, gone when the script exits): it stops
# Tomcat gracefully with SIGTERM. This is the normal Ctrl+C behavior; repeated
# presses just re-send SIGTERM and never force-kill, so an accidental double-tap
# can't hard-kill a still-shutting-down JVM. To force-kill a hung Tomcat, press
# the "f" key (handled in the wait loop below), a deliberate separate action.
_stopping=0
_on_sigint() {
	_trap_log "INT start"
	if [ "$_stopping" = 1 ]; then
		echo "Still stopping (SIGTERM already sent). Press f to force-kill if it hangs." >&2
		_trap_log "INT end, already stopping"
		return
	fi
	_stopping=1
	echo "Stopping Tomcat (SIGTERM). If it hangs, press f to force-kill." >&2
	kill -TERM "$_catalina_pid" 2>/dev/null || true
	_trap_log "INT end, SIGTERM sent to $_catalina_pid"
}

# TEMPORARY trace: a launcher stopped running its traps (Ctrl+C and the redraw did
# nothing) and it does not reproduce yet. Each trap, each key and a heartbeat go to a
# file in the bundle, with no fork, so the log shows when the traps stop. Remove it
# when the cause is found.
_TRAP_LOG="$BUNDLE/start-liferay-traps.log"
_trap_log() {
	printf '%(%F %T)T.%s pid=%s stopping=%s %s\n' -1 "${EPOCHREALTIME#*[.,]}" "$$" \
		"$_stopping" "$*" >> "$_TRAP_LOG" 2>/dev/null || true
}

# The heartbeat line of the trace: the signals Tomcat ignores and catches (SIGINT
# is the 0x2 bit), and the terminal's foreground process group next to this
# shell's, read from /proc with no fork.
_trap_log_state() {
	local key value ignored="" caught="" stat="" pgrp="" tpgid=""
	if [ -r "/proc/$_catalina_pid/status" ]; then
		while read -r key value; do
			case "$key" in
				SigIgn:) ignored="$value" ;;
				SigCgt:) caught="$value" ;;
			esac
		done < "/proc/$_catalina_pid/status"
	fi
	[ -r "/proc/$$/stat" ] && read -r stat < "/proc/$$/stat"
	read -r _ _ pgrp _ _ tpgid _ <<< "${stat##*) }"
	_trap_log "heartbeat tomcat SigIgn=$ignored SigCgt=$caught pgrp=$pgrp tpgid=$tpgid"
}

# Announce when the Arquillian connector's socket is actually up. It binds late
# in OSGi startup (long after the HTTP port), with no other ready signal, so a
# testIntegration run started too early hits "connection refused". Poll in the
# background and print one plain line when it is listening; the line scrolls with
# Tomcat's logs and never moves the cursor, so it is safe under the status bar.
# It stops on its own when Tomcat exits, when the port comes up, or after a
# boot-length cap, so it never lingers.
_watch_connector_ready() {
	local port="$1" i
	for i in $(seq 1 900); do
		kill -0 "$_catalina_pid" 2>/dev/null || return 0
		if ! is_port_free "$port"; then
			echo ">>> Arquillian connector listening on port $port (testIntegration can connect now)"
			return 0
		fi
		sleep 1
	done
}

catalina_args=(run)
[ "$DEBUG" = "1" ] && catalina_args=(jpda run)

# On a TTY, pin the status panel to the bottom while Tomcat's logs scroll
# above it. Tomcat runs in the background (not exec) so this shell stays alive
# to (a) redraw the bar on window resize via SIGWINCH and (b) restore the
# terminal through the EXIT trap, leaving the prompt clean even after Ctrl+C.
# A foreground/exec'd Tomcat would block both. On a pipe/redirect, just exec.
if [ -t 1 ]; then
	trap _teardown_status_bar EXIT
	_setup_status_bar

	"$CATALINA" "${catalina_args[@]}" &
	_catalina_pid=$!

	# Under --test the Arquillian connector will come up; announce readiness in the
	# background (self-terminates when Tomcat exits, so no cleanup needed). A plain
	# launch has a pinned port too, but only a bundle already carrying the connector
	# in its state cache brings it up, so there is nothing to wait for.
	if [ "$TEST" = 1 ] && [ -n "$ARQUILLIAN_PORT" ]; then
		_watch_connector_ready "$ARQUILLIAN_PORT" &
	fi

	# Redraw the bar on resize. The WINCH trap only flags the redraw and the wait
	# loop below does it, since a redraw run inside the trap forks and asks the
	# terminal for the cursor row: a suspend in the middle of it (the screen going
	# off is itself a resize) let the read's timeout cut the trap short, and from
	# then on bash ran no trap at all, Ctrl+C included. Handle Ctrl+C ourselves:
	# bash makes a background command started without job control ignore SIGINT,
	# so the terminal's Ctrl+C never reaches Tomcat; our INT trap (which does fire
	# in this foreground shell) stops it gracefully with SIGTERM. Forwarding rather
	# than exiting keeps the EXIT trap running so the terminal is restored.
	_redraw=0
	trap '_trap_log WINCH; _redraw=1' WINCH
	trap _on_sigint INT
	trap '_trap_log TERM; kill -TERM "$_catalina_pid" 2>/dev/null || true' TERM
	trap '_trap_log EXIT; _teardown_status_bar' EXIT
	_trap_log "start bash=$BASH_VERSION catalina=$_catalina_pid tty=$(tty 2>/dev/null)"
	_next_heartbeat=0

	# Wait for Tomcat to exit. While it runs normally, block in wait (a SIGWINCH or
	# SIGINT trap makes wait return >128, so loop until Tomcat actually exits).
	# Once Ctrl+C has asked it to stop, poll stdin instead so pressing "f"
	# force-kills a hung JVM (a deliberate key, never a double Ctrl+C). Before that,
	# poll stdin too, so "p" opens or closes the ports row and "w" the worktrees row.
	# The poll is short, since a resize is redrawn only when it returns.
	while kill -0 "$_catalina_pid" 2>/dev/null; do
		if [ "$SECONDS" -ge "$_next_heartbeat" ]; then
			_trap_log_state
			_next_heartbeat=$((SECONDS + 60))
		fi
		if [ "$_redraw" = 1 ]; then
			_redraw=0
			_trap_log "redraw start"
			_setup_status_bar
			_trap_log "redraw end"
		fi
		if [ "$_stopping" = 1 ] && [ -t 0 ]; then
			if read -rsn1 -t 0.2 _key; then
				printf -v _key_quoted '%q' "$_key"
				_trap_log "key $_key_quoted"
				if [ "$_key" = "f" ]; then
					echo "Force-stopping (SIGKILL) the Tomcat process tree..." >&2
					_kill_tree "$_catalina_pid" KILL
					break
				fi
			else
				_read_status=$?
				[ "$_read_status" = 142 ] || _trap_log "read status $_read_status"
			fi
		elif [ -t 0 ]; then
			if read -rsn1 -t 0.2 _key; then
				printf -v _key_quoted '%q' "$_key"
				_trap_log "key $_key_quoted"
				case "$_key" in
					p) _STATUS_BAR_PORTS=$((1 - _STATUS_BAR_PORTS)) ;;
					w) _STATUS_BAR_WORKTREES=$((1 - _STATUS_BAR_WORKTREES)) ;;
					"") echo; continue ;; # Enter, echoed as before the keys were read
					*) continue ;;
				esac
				_setup_status_bar
			else
				_read_status=$?
				[ "$_read_status" = 142 ] || _trap_log "read status $_read_status"
			fi
		else
			wait "$_catalina_pid" && break
		fi
	done
	_tomcat_status=0
	wait "$_catalina_pid" 2>/dev/null || _tomcat_status=$?
	_trap_log "tomcat exit status $_tomcat_status"
else
	exec "$CATALINA" "${catalina_args[@]}"
fi
