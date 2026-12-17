# lfr-bundle.sh - manage Liferay bundles (the lfrBundles command): toggle
# start/stop, cd to one, or run its database upgrade tool.
#
# Loaded via the root lfrTools.sh. Defines lfrBundles (short alias lfrb):
#   lfrBundles [<bundle>] [start-flags]  toggle a bundle: start it if stopped
#                                        (forwarding start-flags to start-liferay.sh),
#                                        stop it if running. With no <bundle> a
#                                        picker shows every bundle's state; Esc cancels.
#   lfrBundles status                    list the running bundles, their ports, and how each was launched
#   lfrBundles stop-all                  stop every running bundle (confirms)
#   lfrBundles cd [<bundle>]             jump to a bundle's Liferay home, no start
#   lfrBundles upgrade [<bundle>]        run the bundle's database upgrade tool
#   lfrBundles wait <bundle>             wait until a starting bundle is ready
#   lfrBundles watch <bundle>            watch a running bundle, one line per problem
#
# It also defines lfrBundlesLog (aliases lfrBundleLog and lfrbl):
#   lfrBundlesLog [<bundle>] [-n N]      follow the newest liferay log of a bundle
#
# A running bundle is a java process started by `catalina.sh run`, so it carries
# -Dcatalina.base=<bundle>/tomcat-x.y.z; that is how we find them. Ports come
# from ss, so auto-picked ports show their real value. A bundle cannot run twice
# safely (a second instance shares the same catalina.base, database, and OSGi
# state), so there is only a toggle, never a blind second start.
#
# lfrRunBundle / lfrrb remain as back-compat aliases for lfrBundles.

_lfrBundleDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Echo "<pid>\t<catalina.base>" for every running Liferay/Tomcat process.
_lfrBundleProcs() {
	local pid base
	for pid in $(pgrep -f -- '-Dcatalina.base=' 2>/dev/null); do
		base="$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null |
			grep -oE -- '-Dcatalina.base=[^ ]+' | head -1 | cut -d= -f2-)"
		[ -n "${base}" ] && printf '%s\t%s\n' "${pid}" "${base}"
	done
}

# Echo the sorted TCP ports a pid is listening on (space separated).
_lfrBundlePorts() {
	command -v ss >/dev/null 2>&1 || return 0
	ss -ltnpH 2>/dev/null |
		awk -v p="pid=${1}," '$0 ~ p { n = split($4, a, ":"); print a[n] }' |
		sort -nu | paste -sd' ' -
}

# Echo how the bundle running as pid <1> was launched: the flags, the JDK it resolved
# to, and how long it has been up. Nothing is echoed when it was not started by
# start-liferay.sh.
#
# Read from the launcher shell rather than from a file it writes, because there is
# nothing to keep in step and it works for bundles already running. catalina.sh execs
# java, so the JVM keeps the pid the launcher backgrounded and the launcher stays its
# parent for the life of the bundle, still carrying the arguments in its own command
# line. Only --debug survives into the JVM itself, as -agentlib:jdwp, so the parent is
# the only place the rest of them exist.
#
# Absolute paths are dropped from the flags: the bundle path is already on the line
# above, and --jdk's path is shown resolved instead.
_lfrBundleLaunchLabel() {
	local pid="${1}" brief="${2:-}"
	local args java jdk launcher parent uptime

	parent="$(awk '/^PPid:/ { print $2 }' "/proc/${pid}/status" 2>/dev/null)"
	[ -r "/proc/${parent}/cmdline" ] || return 0

	launcher="$(tr '\0' '\n' <"/proc/${parent}/cmdline" 2>/dev/null |
		grep -m1 -- 'start-liferay\.sh$')"
	[ -n "${launcher}" ] || return 0

	args="$(tr '\0' '\n' <"/proc/${parent}/cmdline" 2>/dev/null |
		awk -v launcher="${launcher}" '
			found && $0 !~ /^\// && $0 != "--jdk" && $0 != "-j" {
				printf "%s%s", separator, $0
				separator = " "
			}
			$0 == launcher { found = 1 }
			END { print "" }')"

	java="$(tr '\0' '\n' <"/proc/${pid}/cmdline" 2>/dev/null | head -1)"
	jdk="$(basename "$(dirname "$(dirname "${java}")")" 2>/dev/null)"
	uptime="$(ps -o etime= -p "${pid}" 2>/dev/null | tr -d ' ')"

	printf '%s' "${args:-no flags}"

	# The picker asks for the brief form: its line already carries the name, the pid,
	# the ports and the checkouts, and the JDK is the same for every bundle anyway.
	if [ -z "${brief}" ]; then
		[ -n "${jdk}" ] && [ "${jdk}" != "/" ] && printf ', jdk %s' "${jdk}"
	fi

	[ -n "${uptime}" ] && printf ', up %s' "${uptime}"
	printf '\n'
}

# Echo "<repo>@<branch>" for every repo pointing at the bundle <1>, comma
# separated, marking the ones lfrShare repointed. <2> is the map from
# _lfrBundleRepoBranches, passed in so a whole list costs one pass over the
# repos. <3> set to "branch" echoes only the branches, "repo" the full path of
# each repo (two clones can share a name, so the name alone does not say which),
# and "branch-repo" each branch followed by its repo name, so a caller can lead
# with the branch. Nothing is echoed when no repo deploys into that
# bundle.
_lfrBundleRepoLabel() {
	printf '%s\n' "${2}" | awk -F'\t' -v bundle="$(readlink -m "${1}" 2>/dev/null)" -v mode="${3-}" '
		$1 == bundle {
			shared = ($4 == "" ? "" : " (" $4 ")")
			if (mode == "branch") {
				printf "%s%s", separator, $3
			}
			else if (mode == "branch-repo") {
				printf "%s%s (%s%s)", separator, $3, $2, shared
			}
			else if (mode == "repo") {
				printf "%s%s%s", separator, $5, shared
			}
			else {
				printf "%s%s@%s%s", separator, $2, $3, shared
			}
			separator = ", "
		}
		END { if (separator != "") print "" }'
}

# Print the status table; sets the global _lfrBundleCount. Shows the full bundle
# path so bundles that share a name across roots stay distinguishable, and the
# checkouts that deploy into it, so it is clear what the server is running.
_lfrBundleList() {
	local pid base dir launch ports repos map="" n=0
	declare -F _lfrBundleRepoBranches >/dev/null 2>&1 && map="$(_lfrBundleRepoBranches)"
	while IFS=$'\t' read -r pid base; do
		[ -n "${pid}" ] || continue
		dir="$(dirname "${base}")"
		ports="$(_lfrBundlePorts "${pid}")"
		repos="$(_lfrBundleRepoLabel "${dir}" "${map}")"
		launch="$(_lfrBundleLaunchLabel "${pid}")"
		printf '  PID %-7s ports: %-22s %s\n' "${pid}" "${ports:-?}" "${dir}"
		[ -n "${repos}" ] && printf '      < %s\n' "${repos}"
		[ -n "${launch}" ] && printf '      run %s\n' "${launch}"
		n=$((n + 1))
	done < <(_lfrBundleProcs)
	_lfrBundleCount="${n}"
}

# SIGTERM, wait up to 10s for a clean shutdown, then SIGKILL if still alive.
_lfrBundleKill() {
	local pid="${1}" name="${2}" i
	echo "Stopping ${name} (PID ${pid})..."
	kill "${pid}" 2>/dev/null || { echo "  could not signal ${pid}" >&2; return 1; }
	for i in $(seq 1 10); do
		kill -0 "${pid}" 2>/dev/null || { echo "  stopped cleanly."; return 0; }
		sleep 1
	done
	echo "  still alive after 10s, forcing (SIGKILL)..."
	kill -9 "${pid}" 2>/dev/null && echo "  killed."
}

# Stop the given "<pid>\t<base>" lines.
_lfrBundleStopLines() {
	local pid base name
	while IFS=$'\t' read -r pid base; do
		[ -n "${pid}" ] || continue
		name="$(_lfrBundleDisplayName "$(dirname "${base}")")"
		_lfrBundleKill "${pid}" "${name}"
	done
}

# Stop every running bundle, after confirming.
_lfrBundleStopAll() {
	local procs
	procs="$(_lfrBundleProcs)"
	if [ -z "${procs}" ]; then
		echo "No running Liferay bundles."
		return 0
	fi
	echo "Running Liferay bundles:"
	_lfrBundleList
	if ! _lfrConfirm "Stop all ${_lfrBundleCount}?"; then
		echo "cancelled."
		return 0
	fi
	printf '%s\n' "${procs}" | _lfrBundleStopLines
}

# Echo the pid of the bundle running from <dir> (parent of its catalina.base),
# or nothing if that bundle is not running.
_lfrBundlePidForDir() {
	local want="${1}" pid base
	while IFS=$'\t' read -r pid base; do
		[ "$(dirname "${base}")" = "${want}" ] && { printf '%s\n' "${pid}"; return 0; }
	done < <(_lfrBundleProcs)
	return 1
}

# Toggle one bundle by path: stop it if running, otherwise start it. Any extra
# args are start-liferay.sh flags, forwarded only on the start path.
_lfrBundleToggleOne() {
	local path="${1}" pid
	shift
	pid="$(_lfrBundlePidForDir "${path}")"
	if [ -n "${pid}" ]; then
		_lfrBundleKill "${pid}" "$(_lfrBundleDisplayName "${path}")"
	else
		"${_lfrBundleDir}/start-liferay.sh" "$@" "${path}"
	fi
}

# Resolve a bundle argument to a path: an existing dir is used directly, a bare
# name is matched against the discovered bundles.
_lfrBundleResolve() {
	local arg="${1}" matches=() path name
	[ -d "${arg}" ] && { (cd "${arg}" && pwd); return 0; }
	while IFS=$'\t' read -r path name; do
		# The name, not the folder: the bundle of a nested worktree is a folder named
		# bundles, and it goes by the name of the worktree around it.
		[ "${name%%  (*}" = "${arg}" ] && matches+=("${path}")
	done < <(_lfrBundleEntries)
	case "${#matches[@]}" in
	1) printf '%s\n' "${matches[0]}" ;;
	0) echo "lfrBundles: bundle '${arg}' not found under: ${LFR_BUNDLES_DIRS[*]}" >&2; return 1 ;;
	*) echo "lfrBundles: '${arg}' matches multiple, pass a path:" >&2
		printf '  %s\n' "${matches[@]}" >&2; return 1 ;;
	esac
}

# Picker over every known bundle, each labelled with its current state; $1 is
# the prompt. Echoes the chosen bundle path.
_lfrBundlePickWithState() {
	local prompt="${1}" running pid base entries epath ename launch pidfor state stateColor branches repos map=""
	if ! declare -F _lfrBundleEntries >/dev/null 2>&1; then
		echo "lfrBundles: bundle list needs LfrCommon loaded; pass a bundle name." >&2
		return 1
	fi
	map="$(_lfrBundleRepoBranches)"
	running=""
	while IFS=$'\t' read -r pid base; do
		[ -n "${pid}" ] && running+="$(dirname "${base}")"$'\t'"${pid}"$'\n'
	done < <(_lfrBundleProcs)
	entries=""
	while IFS=$'\t' read -r epath ename; do
		[ -n "${epath}" ] || continue
		pidfor="$(printf '%s' "${running}" | awk -F'\t' -v p="${epath}" '$1==p{print $2; exit}')"
		if [ -n "${pidfor}" ]; then
			state="RUNNING pid ${pidfor}, ports: $(_lfrBundlePorts "${pidfor}")"

			# The flags say what the running server actually is, which is the thing
			# worth knowing before picking one to stop: -c wiped its database, -t made
			# it a testIntegration target.
			launch="$(_lfrBundleLaunchLabel "${pidfor}" brief)"
			[ -n "${launch}" ] && state="${state}, ${launch}"
		else
			state="stopped"
		fi
		# Name the checkouts that deploy into this bundle, and the branch each one
		# is on, since that is what says which ticket a bundle is for. A repo
		# marked (shared) got here through lfrShare, so it is a deploy target of
		# someone else's worktree before you stop it.
		# The branch leads the line, since it is what tells the bundles apart at a
		# glance. When more than one checkout deploys into the bundle, each branch
		# carries its repo, so the list does not read as one branch rebased on
		# another. A running bundle also says so next to its branch, because on a
		# narrow screen the state at the end of the line is cut off.
		branches="$(_lfrBundleRepoLabel "${epath}" "${map}" branch)"
		repos="$(_lfrBundleRepoLabel "${epath}" "${map}" repo)"
		case "${branches}" in
			*", "*) branches="$(_lfrBundleRepoLabel "${epath}" "${map}" branch-repo)" ;;
		esac
		stateColor="${LFR_PICK_COLOR_STATE}"
		[ -n "${pidfor}" ] && stateColor="${LFR_PICK_COLOR_ON}"
		entries+="${epath}"$'\t'"${branches:--}"$'\t'"${pidfor:+${LFR_PICK_COLOR_ON} RUNNING${LFR_PICK_COLOR_OFF}}"
		entries+=$'\t'"$(_lfrPickPath "${LFR_PICK_COLOR_PATH}" "${epath}")  ${stateColor}[${state}]${LFR_PICK_COLOR_OFF}"
		[ -n "${repos}" ] &&
			entries+="  ${LFR_PICK_COLOR_ARROW}<${LFR_PICK_COLOR_OFF} $(_lfrPickPath "${LFR_PICK_COLOR_PATH}" "${repos}")"
		entries+=$'\n'
	done < <(_lfrBundleEntries)
	[ -z "${entries}" ] && { echo "lfrBundles: no bundles found under: ${LFR_BUNDLES_DIRS[*]}" >&2; return 1; }

	printf '%s' "${entries}" | _lfrPickAlign | LFR_PICK_TOOLTIP=1 _lfrPick "${prompt}"
}

# Resolve an optional bundle name/path ($1), opening the picker with prompt $2
# when it is empty. Echoes the bundle path.
_lfrBundleNameOrPick() {
	if [ -n "${1}" ]; then
		_lfrBundleResolve "${1}"
	else
		_lfrBundlePickWithState "${2}"
	fi
}

# Toggle a bundle. $1 is an optional bundle name/path (empty opens the picker);
# the rest are start-liferay.sh flags forwarded when starting a stopped bundle.
_lfrBundleToggle() {
	local name="${1-}"
	shift 2>/dev/null
	local path
	path="$(_lfrBundleNameOrPick "${name}" 'toggle bundle> ')" || return 1
	_lfrBundleToggleOne "${path}" "$@"
}

# Echo a bundle's Liferay home: the bundle dir itself, or liferay-dxp/ inside
# it when a packaged DXP bundle nests its Tomcat and portal-ext there.
_lfrBundleHome() {
	if [ -d "${1}/liferay-dxp" ]; then
		printf '%s\n' "${1}/liferay-dxp"
	else
		printf '%s\n' "${1}"
	fi
}

# Jump (cd) to a bundle's Liferay home without starting anything, to edit its
# portal-ext.properties, poke its logs, or run a tool by hand.
_lfrBundleCd() {
	local path
	path="$(_lfrBundleNameOrPick "${1-}" 'cd bundle> ')" || return 1
	cd "$(_lfrBundleHome "${path}")" || return 1
}

# Run the database upgrade tool of a bundle. $1 is an optional bundle
# name/path; the rest go to db_upgrade_client.sh. Refuses while the bundle is
# running, since the upgrade needs the database to itself.
_lfrBundleUpgrade() {
	local name=""
	if [ "$#" -gt 0 ] && [ "${1#-}" = "${1}" ]; then
		name="${1}"
		shift
	fi
	local path pid dir
	path="$(_lfrBundleNameOrPick "${name}" 'upgrade bundle> ')" || return 1
	pid="$(_lfrBundlePidForDir "${path}")"
	if [ -n "${pid}" ]; then
		echo "lfrBundles: $(_lfrBundleDisplayName "${path}") is running (PID ${pid}); stop it before upgrading." >&2
		return 1
	fi
	dir="$(_lfrBundleHome "${path}")/tools/portal-tools-db-upgrade-client"
	if [ ! -x "${dir}/db_upgrade_client.sh" ]; then
		echo "lfrBundles: no upgrade client at ${dir}" >&2
		return 1
	fi
	(cd "${dir}" && ./db_upgrade_client.sh "$@")
}

# Wait until the running bundle $1 is ready, and print one line for each gate it
# passes, so a Monitor shows the progress. The gates, in order:
#   1. its JVM runs (the launcher gets up to 120 s to start it),
#   2. HTTP 200 on its own port, read from portal.instance.inet.socket.address, which
#      the launcher writes on each launch (never 8080 by default: another bundle can
#      answer there first; a first boot blocks HTTP until the site initializers end),
#   3. the Arquillian connector listens, only when the bundle runs with -t
#      (osgi/test in module.framework.auto.deploy.dirs),
#   4. the newest liferay.*.log has not moved for --quiet seconds (default 20).
# It does not look for "Server startup in": a launcher bundle has no catalina.out,
# and liferay.log never gets that line. Exit 0 when ready, 1 on a timeout (--timeout
# seconds, default 1800), when the JVM exits, or when the bundle is not known.
_lfrBundleWait() {
	local name="" timeout=1800 quiet=20 broken=120

	while [ "$#" -gt 0 ]; do
		case "${1}" in
		--broken) broken="${2:?}"; shift 2 ;;
		--timeout) timeout="${2:?}"; shift 2 ;;
		--quiet) quiet="${2:?}"; shift 2 ;;
		*) name="${1}"; shift ;;
		esac
	done

	if [ -z "${name}" ]; then
		echo "lfrBundles wait: name the bundle (a path or a name); there is no picker here" >&2
		return 1
	fi

	local path home
	path="$(_lfrBundleResolve "${name}")" || return 1
	home="$(_lfrBundleHome "${path}")"

	local start pid="" port="" connector="" test_run="" http_ok="" log age now
	local code="" error="" error_since="" reported
	start="$(date +%s)"
	reported="${start}"

	while :; do
		now="$(date +%s)"

		if [ $((now - start)) -ge "${timeout}" ]; then
			echo "lfrBundles wait: FAILED, not ready after ${timeout} s (${path})"
			return 1
		fi

		if [ -z "${pid}" ]; then
			pid="$(_lfrBundlePidForDir "${path}")"

			if [ -z "${pid}" ]; then
				if [ $((now - start)) -ge 120 ]; then
					echo "lfrBundles wait: FAILED, no JVM runs for ${path}"
					return 1
				fi

				sleep 5
				continue
			fi

			echo "lfrBundles wait: JVM ${pid} runs"
		elif ! kill -0 "${pid}" 2>/dev/null; then
			echo "lfrBundles wait: FAILED, the JVM ${pid} exited"
			return 1
		fi

		if [ -z "${port}" ]; then
			port="$(sed -n 's/^[[:space:]]*portal\.instance\.inet\.socket\.address[[:space:]]*=[[:space:]]*[^:]*:\([0-9]\{1,\}\).*/\1/p' \
				"${home}/portal-ext.properties" 2>/dev/null | tail -1)"

			if command grep -q '^[[:space:]]*module\.framework\.auto\.deploy\.dirs[[:space:]]*=.*/test\b' \
				"${home}/portal-ext.properties" 2>/dev/null; then
				test_run=yes
				connector="$(command grep -oE 'port="?[0-9]+' \
					"${home}/osgi/configs/com.liferay.arquillian.extension.junit.bridge.connector.ArquillianConnector.config" \
					2>/dev/null | command grep -oE '[0-9]+' | head -1)"
			fi

			if [ -z "${port}" ]; then
				echo "lfrBundles wait: FAILED, no portal.instance.inet.socket.address in ${home}/portal-ext.properties"
				return 1
			fi
		fi

		if [ -z "${http_ok}" ]; then
			code="$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://localhost:${port}/" 2>/dev/null)"

			if [ "${code}" != 200 ]; then
				if [ "${code}" -ge 500 ] 2>/dev/null; then
					[ -z "${error_since}" ] && error_since="${now}"

					log="$(ls -t "${home}"/logs/liferay.*.log 2>/dev/null | head -1)"
					error="$(command grep -m 1 -E '^[0-9-]+ [0-9:.]+ ERROR +\[http-nio' "${log}" 2>/dev/null)"

					if [ -n "${error}" ] && [ $((now - error_since)) -ge "${broken}" ]; then
						echo "lfrBundles wait: FAILED, HTTP ${code} on port ${port} for $((now - error_since)) s, first request ERROR: ${error:0:300}"
						return 1
					fi
				else
					error_since=""
				fi

				if [ $((now - reported)) -ge 300 ]; then
					reported="${now}"
					echo "lfrBundles wait: still waiting, HTTP ${code:-000} on port ${port} after $((now - start)) s"
				fi

				sleep 10
				continue
			fi

			http_ok=yes
			echo "lfrBundles wait: HTTP 200 on port ${port}"
		fi

		if [ -n "${test_run}" ] && [ -n "${connector}" ] &&
			! ss -ltnH 2>/dev/null | awk '{ print $4 }' | command grep -qE ":${connector}\$"; then
			sleep 5
			continue
		fi

		log="$(ls -t "${home}"/logs/liferay.*.log 2>/dev/null | head -1)"

		if [ -n "${log}" ]; then
			age=$((now - $(stat -c %Y "${log}")))

			# Short steps, so the loop sees a JVM that exits in the meantime.
			if [ "${age}" -lt "${quiet}" ]; then
				sleep 5
				continue
			fi
		fi

		echo "lfrBundles wait: READY, HTTP ${port}${connector:+, connector ${connector}}, log quiet ${quiet} s, after $((now - start)) s (${path})"
		return 0
	done
}

# Watch a running bundle in a loop. Silent while it is healthy; one line for
# each change: the JVM exits, HTTP is not 200 two checks in a row, the old
# generation stays above 90% while full GCs go up, or the log gets an
# OutOfMemoryError or a FATAL. One check costs about 0.2 s, so the default
# interval is 30 s. Run it in a Monitor.
_lfrBundleWatch() {
	local name="" interval=30

	while [ "$#" -gt 0 ]; do
		case "${1}" in
		--interval) interval="${2:?}"; shift 2 ;;
		*) name="${1}"; shift ;;
		esac
	done

	if [ -z "${name}" ]; then
		echo "lfrBundles watch: name the bundle (a path or a name); there is no picker here" >&2
		return 1
	fi

	local path home pid port jstat
	path="$(_lfrBundleResolve "${name}")" || return 1
	home="$(_lfrBundleHome "${path}")"
	pid="$(_lfrBundlePidForDir "${path}")"

	if [ -z "${pid}" ]; then
		echo "lfrBundles watch: FAILED, no JVM runs for ${path}"
		return 1
	fi

	port="$(sed -n 's/^[[:space:]]*portal\.instance\.inet\.socket\.address[[:space:]]*=[[:space:]]*[^:]*:\([0-9]\{1,\}\).*/\1/p' \
		"${home}/portal-ext.properties" 2>/dev/null | tail -1)"
	jstat="$(dirname "$(readlink "/proc/${pid}/exe")")/jstat"

	[ -x "${jstat}" ] || jstat=""

	echo "lfrBundles watch: JVM ${pid}, HTTP ${port:-?}, every ${interval} s${jstat:+, heap by jstat} (${path})"

	local bad_http=0 code fgc gc heap="" http="" log="" new old old_fgc="" size start=0

	while :; do
		if ! kill -0 "${pid}" 2>/dev/null; then
			echo "lfrBundles watch: FAILED, the JVM ${pid} exited"
			return 1
		fi

		if [ -n "${port}" ]; then
			# /robots.txt, not /: a page that fails to render logs an ERROR on
			# each check, and LogAssertionTestRule fails the test that runs.
			code="$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://localhost:${port}/robots.txt" 2>/dev/null)"

			if [ "${code}" = 200 ]; then
				bad_http=0

				if [ -n "${http}" ]; then
					http=""
					echo "lfrBundles watch: OK, HTTP 200 again"
				fi
			else
				bad_http=$((bad_http + 1))

				if [ "${bad_http}" -ge 2 ] && [ -z "${http}" ]; then
					http=bad
					echo "lfrBundles watch: WARN, HTTP ${code:-000} on port ${port} for ${bad_http} checks"
				fi
			fi
		fi

		if [ -n "${jstat}" ]; then
			gc="$("${jstat}" -gcutil "${pid}" 2>/dev/null | awk 'NR == 2 { print $4, $9 }')"
			old="${gc%% *}"
			fgc="${gc##* }"

			if [ -n "${old}" ] && [ -n "${old_fgc}" ] && [ "${fgc}" -gt "${old_fgc}" ] 2>/dev/null &&
				awk -v o="${old}" 'BEGIN { exit !(o > 90) }'; then
				if [ -z "${heap}" ]; then
					heap=full
					echo "lfrBundles watch: WARN, heap old generation ${old}%, full GC ${old_fgc} -> ${fgc}: restart the bundle before the next run"
				fi
			elif [ -n "${heap}" ] && [ -n "${old}" ] && awk -v o="${old}" 'BEGIN { exit !(o < 80) }'; then
				heap=""
				echo "lfrBundles watch: OK, heap old generation ${old}%"
			fi

			[ -n "${fgc}" ] && old_fgc="${fgc}"
		fi

		new="$(ls -t "${home}"/logs/liferay.*.log 2>/dev/null | head -1)"

		if [ "${new}" != "${log}" ]; then
			log="${new}"
			start="$(stat -c %s "${log}" 2>/dev/null || echo 0)"
		elif [ -n "${log}" ]; then
			size="$(stat -c %s "${log}" 2>/dev/null || echo 0)"

			if [ "${size}" -gt "${start}" ]; then
				tail -c +"$((start + 1))" "${log}" | head -c "$((size - start))" |
					command grep -m 3 -E 'OutOfMemoryError|^[0-9-]+ [0-9:.]+ FATAL ' |
					while IFS= read -r line; do
						echo "lfrBundles watch: FAILED, log: ${line:0:300}"
					done
			fi

			start="${size}"
		fi

		sleep "${interval}"
	done
}

# Follow the newest liferay.*.log of a bundle. $1 is an optional bundle
# name/path (empty opens the picker); -n N sets how many old lines to show
# first (default 100). The daily log changes its name at midnight, so run it
# again on the next day.
_lfrBundleLog() {
	local name="" lines=100 path log

	while [ "$#" -gt 0 ]; do
		case "${1}" in
		-h | --help)
			cat <<-'EOF'
				lfrBundlesLog - follow the liferay log of a bundle.

				Usage:
				  lfrBundlesLog              pick a bundle from a list, then follow its log
				  lfrBundlesLog <bundle>     follow the log of the named bundle (by name or path)
				  lfrBundlesLog ... -n N     show the last N lines first (default 100)

				It follows the newest logs/liferay.*.log of the bundle with tail -F.
				Press Ctrl+C to stop, or Esc to cancel the picker.
				lfrBundleLog and lfrbl are the same command.
			EOF
			return 0
			;;
		-n) lines="${2:?}"; shift 2 ;;
		*) name="${1}"; shift ;;
		esac
	done

	path="$(_lfrBundleNameOrPick "${name}" 'log of bundle> ')" || return 1
	log="$(ls -t "$(_lfrBundleHome "${path}")"/logs/liferay.*.log 2>/dev/null | head -1)"

	if [ -z "${log}" ]; then
		echo "lfrBundlesLog: no liferay.*.log in $(_lfrBundleHome "${path}")/logs" >&2
		return 1
	fi

	echo "Log: ${log}"
	tail -n "${lines}" -F "${log}"
}

lfrBundles() {
	case "${1-}" in
	wait)
		shift
		_lfrBundleWait "$@"
		return
		;;
	watch)
		shift
		_lfrBundleWatch "$@"
		return
		;;
	status | ls)
		if [ -z "$(_lfrBundleProcs)" ]; then
			echo "No running Liferay bundles."
			return 0
		fi
		echo "Running Liferay bundles:"
		_lfrBundleList
		echo "  (${_lfrBundleCount} running)"
		return 0
		;;
	stop-all | stopall)
		_lfrBundleStopAll
		return 0
		;;
	cd)
		shift
		_lfrBundleCd "${1-}"
		return
		;;
	upgrade)
		shift
		_lfrBundleUpgrade "$@"
		return
		;;
	help | -h | --help)
		cat <<-'EOF'
			lfrBundles - Liferay server bundles: toggle start/stop, jump to one,
			or run its database upgrade.

			Usage:
			  lfrBundles                    pick a bundle from a list, then toggle it
			  lfrBundles <bundle>           toggle the named bundle (by name or path)
			  lfrBundles <bundle> -d        start it with the flags below
			  lfrBundles status             list the running bundles, their ports, and
			                                the flags each was launched with
			  lfrBundles stop-all           stop every running bundle (asks first)
			  lfrBundles cd [<bundle>]      cd to a bundle's Liferay home; never
			                                starts or stops anything
			  lfrBundles upgrade [<bundle>] run a stopped bundle's database upgrade
			                                tool (extra args go to db_upgrade_client.sh)
			  lfrBundles wait <bundle> [--timeout S] [--quiet S] [--broken S]
			                                wait until a starting bundle is ready: its
			                                JVM runs, HTTP 200 on its own port, the
			                                Arquillian connector listens (with -t), and
			                                its liferay log is quiet for S s (default
			                                20). One line per gate, and a "still
			                                waiting" line with the HTTP code every
			                                5 min; exit 0 when ready, 1 on a timeout
			                                (default 1800 s), when the JVM exits, or
			                                when HTTP answers 5xx for --broken S
			                                (default 120) while the log has an ERROR
			                                on an http-nio thread (a broken bundle,
			                                not a slow boot). Run it in a Monitor.
			  lfrBundles watch <bundle> [--interval S]
			                                watch a running bundle every S s (default
			                                30): silent while healthy, one line when
			                                the JVM exits (exit 1), HTTP is not 200
			                                two checks in a row, the heap old
			                                generation is above 90% while full GCs go
			                                up, or the log gets an OutOfMemoryError
			                                or a FATAL. Run it in a Monitor.

			Toggle means a stopped bundle is started and a running one is stopped.
			Press Esc to cancel the picker.

			Start flags (forwarded to start-liferay.sh, and only when starting):
			  -d,  --debug        run so a remote debugger can attach
			  -s,  --suspend      debug, but wait for the debugger before starting
			  -c,  --clean        wipe the bundle's runtime state AND reset its DB
			  -cc, --clean-cache  clear only the OSGi/work caches (keeps the DB)
			  -y,  --yes          with --clean, skip the confirmation prompt
			  -dbd,--db-docker N  with --clean, reset the DB in docker container N
			  -t,  --test         deploy the osgi/test bundles (Arquillian/DataGuard
			                      connectors included), so testIntegration can run
			                      against the live bundle
			  -nc, --no-clear     leave the terminal as it is; by default it is
			                      wiped at launch so only this boot's log is there
			  --skip-memory-check start also when less than MIN_AVAILABLE_MEM_GB
			                      (default 8) of RAM is available; without it the
			                      launcher refuses and lists the running bundles
		EOF
		return 0
		;;
	esac

	# Toggle: an optional leading bundle name (first non-flag arg), then flags
	# forwarded to start-liferay.sh when starting a stopped bundle.
	local name=""
	if [ "$#" -gt 0 ] && [ "${1#-}" = "${1}" ]; then
		name="${1}"
		shift
	fi
	_lfrBundleToggle "${name}" "$@"
}

# Short alias, plus back-compat aliases: lfrBundle is the name before the
# plural, and lfrRunBundle / lfrrb predate the toggle.
lfrb() { lfrBundles "$@"; }
lfrBundle() { lfrBundles "$@"; }
lfrRunBundle() { lfrBundles "$@"; }
lfrrb() { lfrBundles "$@"; }

# The log command on its own, under the plural and the singular name.
lfrBundlesLog() { _lfrBundleLog "$@"; }
lfrBundleLog() { _lfrBundleLog "$@"; }
lfrbl() { _lfrBundleLog "$@"; }
