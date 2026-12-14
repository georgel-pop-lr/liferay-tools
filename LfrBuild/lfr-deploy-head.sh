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

# lfrDeployHead [install [repo...]] - show the build commit and the deploys of the
# bundle of this repo, or install the hooks.
lfrDeployHead() {
	case "${1-}" in
	-h | --help)
		cat <<-'EOF'
			Usage: lfrDeployHead            show the build and the deploys of this bundle
			       lfrDeployHead install [repo...]
			                                install the Gradle hook in each repo (default:
			                                this repo) and the Ant hook in the home folder

			Each deploy into a bundle with a build stamp (.lfr-build-head) adds a line to
			<bundle>/.lfr-deploy-head: <HEAD> <clean|dirty> <time> <module> <jar>.
			lfrUndeploy puts the jar of the build back.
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
