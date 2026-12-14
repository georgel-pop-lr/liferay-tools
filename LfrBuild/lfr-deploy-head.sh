# lfr-deploy-head.sh - record each deploy into a stamped bundle, and put the jar of
# the build back.
#
# lfrAntAll stamps a bundle with its build commit (.lfr-build-head). A deploy after
# that writes over a jar of the build, and the stamp does not show it. Two hooks
# record each deploy into a bundle that has a stamp:
#
# - Gradle: LfrBuild/lfr-deploy-head.gradle, copied into <repo>/.gradle/init.d,
#   because the Liferay gradlew uses <repo>/.gradle as its Gradle home.
# - Ant (the portal core): LfrBuild/ant-deploy-head, built into
#   ~/.ant/lib/lfr-deploy-head.jar and added by a line in ~/.antrc.
#
# Each hook saves the jar of the build in <bundle>/.lfr-deploy-orig before the first
# deploy writes over it, and adds a line to <bundle>/.lfr-deploy-head after it:
#
#   <HEAD> <clean|dirty> <time> <module> <path in the bundle>
#
# lfrDeployHead shows that log. lfrUndeploy puts the jar of the build back. A new
# copy (lfrWorktreeCopyBundle) or build (lfrAntAll) starts the log again.

_lfrDeployHeadDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_LFR_DEPLOY_LOG=".lfr-deploy-head"
_LFR_DEPLOY_ORIG=".lfr-deploy-orig"
_LFR_DEPLOY_ANT_LIB="${HOME}/.ant/lib/lfr-deploy-head.jar"
_LFR_DEPLOY_ANTRC_LINE='[ -f "${HOME}/.ant/lib/lfr-deploy-head.jar" ] && ANT_ARGS="${ANT_ARGS} -lib ${HOME}/.ant/lib/lfr-deploy-head.jar -listener LfrDeployHeadListener" # lfrTools: lfr-deploy-head'

# Install the Gradle hook into the repo $1 (default: the repo of the current
# directory), and the Ant hook into the home folder. Quiet when each is current.
_lfrDeployHeadInstall() {
	local repo="${1-}"

	if [ -z "${repo}" ]; then
		repo="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
	fi

	local init="${repo}/.gradle/init.d/lfr-deploy-head.gradle"
	local src="${_lfrDeployHeadDir}/lfr-deploy-head.gradle"

	if ! cmp -s "${src}" "${init}"; then
		mkdir -p "${repo}/.gradle/init.d" && cp "${src}" "${init}" || return 1
		echo "lfrDeployHead: installed the Gradle hook in ${repo}" >&2
	fi

	_lfrDeployHeadInstallAnt
}

# Build the Ant listener into ~/.ant/lib when the jar is missing or older than its
# source, and add its line to ~/.antrc once.
_lfrDeployHeadInstallAnt() {
	local java_src="${_lfrDeployHeadDir}/ant-deploy-head/LfrDeployHeadListener.java"
	local ant_jar tmp

	if [ ! -f "${_LFR_DEPLOY_ANT_LIB}" ] || [ "${java_src}" -nt "${_LFR_DEPLOY_ANT_LIB}" ]; then
		ant_jar="$(ls "${ANT_HOME:-$(dirname "$(dirname "$(readlink -f "$(command -v ant)")")")}"/lib/ant.jar 2>/dev/null)"

		if [ -z "${ant_jar}" ]; then
			echo "lfrDeployHead: ant.jar not found; the Ant hook is not installed" >&2

			return 1
		fi

		tmp="$(mktemp -d)" || return 1

		if ! javac -nowarn --release 11 -cp "${ant_jar}" -d "${tmp}" "${java_src}" >/dev/null ||
				! mkdir -p "$(dirname "${_LFR_DEPLOY_ANT_LIB}")" ||
				! jar cf "${_LFR_DEPLOY_ANT_LIB}" -C "${tmp}" . ; then
			rm -rf "${tmp}"
			echo "lfrDeployHead: the build of the Ant hook failed" >&2

			return 1
		fi

		rm -rf "${tmp}"
		echo "lfrDeployHead: installed the Ant hook ${_LFR_DEPLOY_ANT_LIB}" >&2
	fi

	if ! grep -qF '# lfrTools: lfr-deploy-head' "${HOME}/.antrc" 2>/dev/null; then
		printf '%s\n' "${_LFR_DEPLOY_ANTRC_LINE}" >>"${HOME}/.antrc"
		echo "lfrDeployHead: added the Ant hook to ${HOME}/.antrc" >&2
	fi
}

# Start the deploy log of the bundle $1 again: a new build or copy holds no deploy.
_lfrDeployHeadReset() {
	local bundle="${1}"

	[ -n "${bundle}" ] && [ -d "${bundle}" ] || return 0

	rm -rf "${bundle:?}/${_LFR_DEPLOY_LOG}" "${bundle:?}/${_LFR_DEPLOY_ORIG}"
}

# The files that no deployed jar holds: the tests of a module and of the portal core.
_LFR_DEPLOY_TEST_FILES='/src/test[^/]*/|^[^/]+/test/'

# Echo "<state> <detail>" for the module $3 of the checkout $2 in the bundle $1, from
# the last deploy of the module in the deploy log, against the commit $4 (default
# HEAD). Local changes of the checkout do not count. Return 0 only for "current": the
# deploy was clean, no jar of it changed after it, and no file of the module that a
# jar holds differs between the commit of the deploy and $4. A content compare, so a
# rebase that keeps the content keeps the state.
_lfrDeployHeadState() {
	local bundle="${1}" root="${2}" module="${3}" commit="${4:-HEAD}"
	local log="${bundle}/${_LFR_DEPLOY_LOG}"
	local at="" changed epoch path state time

	[ -f "${log}" ] &&
		read -r at state time < <(awk -v m="${module}" '$4 == m { a = $1; s = $2; t = $3 } END { if (a != "") print a, s, t }' "${log}")

	if [ -z "${at}" ]; then
		echo "none no deploy recorded"

		return 1
	fi

	if [ "${state}" != clean ]; then
		echo "dirty deployed at ${at:0:13} with local changes; use the time check"

		return 1
	fi

	epoch="$(date -d "${time}" +%s 2>/dev/null)" || {
		echo "unknown the deploy time ${time} is not valid"

		return 1
	}

	while IFS= read -r path; do
		if [ ! -f "${bundle}/${path}" ] || [ "$(stat -c %Y "${bundle}/${path}")" -gt "$((epoch + 1))" ]; then
			echo "later ${path##*/} changed after the deploy at ${at:0:13}, with no log line"

			return 1
		fi
	done < <(awk -v m="${module}" -v t="${time}" '$4 == m && $3 == t { print $5 }' "${log}")

	if ! changed="$(git -C "${root}" diff --name-only "${at}" "${commit}" -- "${module}" 2>/dev/null)"; then
		echo "unknown the commit ${at:0:13} of the deploy is not in this repo"

		return 1
	fi

	changed="$(printf '%s\n' "${changed}" | command grep -vE "${_LFR_DEPLOY_TEST_FILES}" | command grep -v '^$' | head -1)"

	if [ -n "${changed}" ]; then
		echo "stale deployed at ${at:0:13}, changed since: ${changed}"

		return 1
	fi

	echo "current deployed at ${at:0:13}"
}

# Echo each module of the checkout $1 that the tree changes since the commit $2
# (committed, staged, unstaged, or untracked), except tests.
_lfrDeployHeadChangedModules() {
	local root="${1}" build="${2}"
	local file m
	declare -A seen=()

	while IFS= read -r file; do
		m="$(_lfrWorktreeFileModule "${root}" "${file}")" || continue
		[ -n "${seen[${m}]-}" ] && continue
		seen[${m}]=1
		printf '%s\n' "${m}"
	done < <(cd "${root}" && { git diff --name-only "${build}"; git ls-files --others --exclude-standard; } |
		sort -u | command grep -vE "${_LFR_DEPLOY_TEST_FILES}")
}

# Print the state of each module $3... in the bundle $1 of the checkout $2, and
# return 0 only when each one is current.
_lfrDeployHeadCheckModules() {
	local bundle="${1}" root="${2}"
	shift 2

	local local_change m rc=0 result

	for m in "$@"; do
		m="${m%/}"
		local_change="$(git -C "${root}" status --porcelain -- "${m}" | cut -c4- | command grep -vE "${_LFR_DEPLOY_TEST_FILES}" | head -1)"

		if [ -n "${local_change}" ]; then
			result="local has local changes (${local_change##*/}); use the time check"
		else
			result="$(_lfrDeployHeadState "${bundle}" "${root}" "${m}")"
		fi

		[ "${result%% *}" = current ] || rc=1
		printf '%-8s %s  %s\n' "${result%% *}" "${m}" "${result#* }"
	done

	return "${rc}"
}

# Print the state of each module (default: each module that the tree changes since
# the build commit, except tests) in the bundle $1 of the checkout $2, and return 0
# only when each one is current. Each slow part shows a spinner (_lfrStep).
_lfrDeployHeadCheck() {
	local bundle="${1}" root="${2}"
	shift 2

	local build list
	local -a modules=("$@")

	build="$(sed -n 's/^commit=//p' "${bundle}/.lfr-build-head" | head -1)"

	if [ "${#modules[@]}" = 0 ]; then
		if ! declare -F _lfrWorktreeFileModule >/dev/null; then
			echo "lfrDeployHead: load lfrTools.sh, or name the modules" >&2

			return 1
		fi

		list="$(_lfrStep "Find the modules that the tree changes since the build ${build:0:13}" \
			_lfrDeployHeadChangedModules "${root}" "${build}")"

		[ -n "${list}" ] && mapfile -t modules <<<"${list}"

		if [ "${#modules[@]}" = 0 ]; then
			echo "No module changed since the build ${build:0:13}."

			return 0
		fi
	fi

	_lfrStep "Check the deploy of ${#modules[@]} module(s)" _lfrDeployHeadCheckModules "${bundle}" "${root}" "${modules[@]}"
}

# lfrDeployHead [install [repo...] | check [module...]] - show the build commit and the
# deploys of the bundle of this repo, check the modules, or install the hooks.
lfrDeployHead() {
	case "${1-}" in
	-h | --help)
		cat <<-'EOF'
			Usage: lfrDeployHead            show the build and the deploys of this bundle
			       lfrDeployHead check [module...]
			                                show if the bundle holds the code of HEAD for
			                                each module (default: each module that the
			                                tree changes since the build, except tests)
			       lfrDeployHead install [repo...]
			                                install the Gradle hook in each repo (default:
			                                this repo) and the Ant hook in the home folder

			Each deploy into a bundle with a build stamp (.lfr-build-head) adds a line to
			<bundle>/.lfr-deploy-head: <HEAD> <clean|dirty> <time> <module> <jar>.
			lfrUndeploy puts the jar of the build back.

			check prints one state for each module, and returns 0 only if each one is
			current:
			  current  the last deploy was clean, and HEAD has the same content
			  stale    a commit after the deploy changes the module
			  local    the module has local changes: compare the file times
			  dirty    the last deploy had local changes: compare the file times
			  later    the jar changed after the deploy, with no log line
			  none     no deploy recorded (or it was before the hooks)
		EOF

		return 0
		;;
	install)
		shift

		local repo rc=0

		if [ "$#" = 0 ]; then
			_lfrDeployHeadInstall || rc=1
		fi

		for repo in "$@"; do
			_lfrDeployHeadInstall "${repo}" || rc=1
		done

		return "${rc}"
		;;
	esac

	local bundle

	bundle="$(_lfrRepoBundleDir)" || {
		echo "lfrDeployHead: cannot resolve the bundle of this repo" >&2

		return 1
	}

	if [ ! -f "${bundle}/.lfr-build-head" ]; then
		echo "lfrDeployHead: ${bundle} has no build stamp" >&2

		return 1
	fi

	if [ "${1-}" = check ]; then
		shift
		_lfrDeployHeadCheck "${bundle}" "$(git rev-parse --show-toplevel)" "$@"

		return
	fi

	echo "Bundle : ${bundle}"
	echo "Build  : $(sed -n 's/^commit=//p' "${bundle}/.lfr-build-head" | head -1) ($(sed -n 's/^built=//p' "${bundle}/.lfr-build-head" | head -1))"

	if [ ! -s "${bundle}/${_LFR_DEPLOY_LOG}" ]; then
		echo "Deploys: none recorded"

		return 0
	fi

	echo "Deploys:"
	sed 's/^\([0-9a-f]\{13\}\)[0-9a-f]*/\1/; s/^/  /' "${bundle}/${_LFR_DEPLOY_LOG}"
}

# Echo the jar of the build for the path $2 of the bundle $1, from the bundle that it
# was copied from, when that bundle still holds the same build and has not changed
# that jar since. Return 1 otherwise.
_lfrUndeploySourceJar() {
	local bundle="${1}" path="${2}"
	local commit src src_stamp

	commit="$(sed -n 's/^commit=//p' "${bundle}/.lfr-build-head" | head -1)"
	src="$(sed -n 's/^copied_from=//p' "${bundle}/.lfr-build-head" | tail -1)"
	src_stamp="${src}/.lfr-build-head"

	[ -n "${src}" ] && [ -f "${src_stamp}" ] || return 1
	[ "$(sed -n 's/^commit=//p' "${src_stamp}" | head -1)" = "${commit}" ] || return 1
	[ -f "${src}/${path}" ] || return 1
	[ "${src}/${path}" -nt "${src_stamp}" ] && return 1

	printf '%s\n' "${src}/${path}"
}

# lfrUndeploy [-n] <module|jar> ... - put the jar of the build back for each
# deployed module or jar of the bundle of this repo.
lfrUndeploy() {
	local dry=0

	case "${1-}" in
	-h | --help | "")
		cat <<-'EOF'
			Usage: lfrUndeploy [-n] <module|jar>...

			Put the jar of the build back in the bundle of this repo, for each module
			(its path, as lfrDeployHead shows it, or its folder name) or jar (its file
			name or its path in the bundle) that was deployed after the build.

			The jar of the build comes from <bundle>/.lfr-deploy-orig, which the deploy
			hooks fill before the first deploy. For a deploy from before the hooks, it
			comes from the bundle in copied_from= of the stamp, if that bundle still
			holds the same build. If the build had no such jar (a new module), the
			deployed jar is deleted. Then the lines of that jar leave the deploy log.

			A running bundle picks up a module jar. A core jar (portal-kernel,
			portal-impl, util-*) needs a restart.

			-n  show what it does, and change nothing
		EOF

		[ -n "${1-}" ]

		return
		;;
	-n)
		dry=1
		shift
		;;
	esac

	local bundle log

	bundle="$(_lfrRepoBundleDir)" || {
		echo "lfrUndeploy: cannot resolve the bundle of this repo" >&2

		return 1
	}

	log="${bundle}/${_LFR_DEPLOY_LOG}"

	if [ ! -f "${bundle}/.lfr-build-head" ]; then
		echo "lfrUndeploy: ${bundle} has no build stamp" >&2

		return 1
	fi

	local arg path rc=0 src
	local -a paths

	for arg in "$@"; do
		arg="${arg%/}"

		mapfile -t paths < <(
			[ -f "${log}" ] && awk -v a="${arg}" '
				{
					n = split($4, m, "/")
					k = split($5, j, "/")

					if ($4 == a || m[n] == a || $5 == a || j[k] == a) {
						print $5
					}
				}' "${log}" | sort -u
		)

		if [ "${#paths[@]}" = 0 ]; then
			echo "lfrUndeploy: ${arg}: no deploy recorded in ${log}" >&2
			rc=1

			continue
		fi

		for path in "${paths[@]}"; do
			if [ -f "${bundle}/${_LFR_DEPLOY_ORIG}/${path}" ]; then
				src="${bundle}/${_LFR_DEPLOY_ORIG}/${path}"
			elif [ -f "${bundle}/${_LFR_DEPLOY_ORIG}/${path}.absent" ]; then
				src=""
			elif ! src="$(_lfrUndeploySourceJar "${bundle}" "${path}")"; then
				echo "lfrUndeploy: ${path}: no jar of the build was saved, and the source bundle no longer holds it; deploy the module from the build commit" >&2
				rc=1

				continue
			fi

			if [ "${dry}" = 1 ]; then
				if [ -n "${src}" ]; then
					echo "would restore ${path} from ${src}"
				else
					echo "would delete ${path} (the build has no such jar)"
				fi

				continue
			fi

			if [ -n "${src}" ]; then
				cp -p "${src}" "${bundle}/${path}" || { rc=1; continue; }
				echo "restored ${path} from ${src}"
			else
				rm -f "${bundle:?}/${path}" || { rc=1; continue; }
				echo "deleted ${path} (the build has no such jar)"
			fi

			rm -f "${bundle:?}/${_LFR_DEPLOY_ORIG}/${path}" "${bundle:?}/${_LFR_DEPLOY_ORIG}/${path}.absent"
			awk -v p="${path}" '$5 != p' "${log}" >"${log}.tmp" && mv "${log}.tmp" "${log}"

			case "${path}" in
			*/shielded-container-lib/* | */WEB-INF/lib/* | tomcat-*/lib/*)
				echo "  ${path##*/} is a core jar: restart the bundle"
				;;
			esac
		done
	done

	[ -f "${log}" ] && [ ! -s "${log}" ] && rm -f "${log}"
	[ -d "${bundle}/${_LFR_DEPLOY_ORIG}" ] && [ "${dry}" = 0 ] &&
		find "${bundle}/${_LFR_DEPLOY_ORIG}" -depth -type d -empty -delete

	return "${rc}"
}
