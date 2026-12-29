# lfr-worktree.sh - create, rename and remove Liferay git worktrees (the lfrWorktree,
# lfrWorktreeRename, lfrWorktreeRemove, lfrWorktreeIdeaClean and lfrWorktreeIdeaInit
# commands).
#
# Worktree root and base ref come from the shared per-user config
# (LFR_WORKTREE_ROOT, LFR_WORKTREE_BASE), owned by LfrCommon/lfr-repo-list.sh.
#
# Usage:
#     lfrWorktree LPD-12345        # NEW worktree + branch LPD-12345 off upstream/master
#     lfrWorktree LPD-12345 hotfix # NEW branch off the given base ref (branch/remote/sha)
#     lfrWorktree hotfix           # branch hotfix EXISTS -> check it out in the worktree
#
# Run it from inside any liferay-portal clone; the worktree is created under
# LFR_WORKTREE_ROOT as one folder named liferay-portal-<branch>, which holds the
# checkout (portal/) and its bundle (bundles/). Whether the branch is new or existing,
# the invoking clone's per-user *.${USER}.properties (which are gitignored, so a fresh
# worktree has none) are copied into the checkout, pointed at that bundles/ folder, so
# this worktree deploys to / tests against its own bundle instead of clobbering the
# default one.
#
# That bundle dir is created too, with the invoking bundle's portal-ext.properties
# copied in and its JDBC URL pointed at a database of its own, which is created for
# you, so the two bundles never share one database. A bundle already sitting there,
# which is what an lfrWorktreeRemove --keep-bundle leaves behind, is reported and you
# are asked whether to reuse it rather than adopted in silence.
#
# When a clean source clone in LFR_WORKTREE_SOURCES has a stamped build in the base
# (lfrAntAll), the branch is cut from that commit and the built bundle and the build state
# of the clone are copied in, so the worktree needs no `ant all`. lfrWorktreeCopyBundle
# does the same for an existing worktree.
#
# When the invoking clone shares the Gradle build cache (lfrCache on), the worktree
# shares it too, so its first build reuses what the clones built.
#
# Last, it offers to run lfrWorktreeIdeaInit, since a fresh worktree has no IntelliJ
# project of its own. Set LFR_WORKTREE_IDEA to answer that in advance (1 runs it, 0
# skips it).

# The PostgreSQL connection in $1's jdbc.default.url, as "host<TAB>port<TAB>user<TAB>
# password". The two database helpers below both need it before they can run a psql of
# their own, and neither can do anything with another engine, so a URL that is not
# PostgreSQL returns 1 and each of them says so in its own words.
_lfrWorktreeConnection() {
	local properties_file="${1}"
	local host password port url user

	url="$(sed -nE 's/^[[:space:]]*jdbc\.default\.url=(.*)$/\1/p' "${properties_file}" | head -1)"

	case "${url}" in
	jdbc:postgresql://*) ;;
	*) return 1 ;;
	esac

	host="$(printf '%s' "${url}" | sed -E 's#^jdbc:postgresql://([^:/]+).*#\1#')"
	port="$(printf '%s' "${url}" | sed -E 's#^jdbc:postgresql://[^:/]+:([0-9]+)/.*#\1#')"

	# The URL names no port, so the sed above matched nothing and echoed it back whole.
	if [ "${port}" = "${url}" ]; then
		port=5432
	fi

	user="$(sed -nE 's/^[[:space:]]*jdbc\.default\.username=(.*)$/\1/p' "${properties_file}" | head -1)"
	password="$(sed -nE 's/^[[:space:]]*jdbc\.default\.password=(.*)$/\1/p' "${properties_file}" | head -1)"

	printf '%s\t%s\t%s\t%s\n' "${host}" "${port}" "${user}" "${password}"
}

# Create the bundle's database when it is not there yet. Pointing jdbc.default.url at
# a name does not bring the database into being, so without this the first boot dies
# with `FATAL: database "portal-<suffix>" does not exist`. $1 is the properties file to
# read the connection from, $2 the database name, $3 the calling command, used only to
# prefix the messages, since lfrWorktreeRename creates one here too.
#
# Soft-fails on purpose: no psql, an unreachable server, or a non-PostgreSQL URL must
# report and move on rather than abort a worktree that is otherwise fine.
_lfrWorktreeCreateDatabase() {
	local properties_file="${1}" db_name="${2}"
	local caller="${3:-lfrWorktree}"
	local host password port user

	if ! IFS=$'\t' read -r host port user password < <(_lfrWorktreeConnection "${properties_file}"); then
		echo "${caller}: ${db_name} is not on PostgreSQL; create it yourself" >&2
		return 0
	fi

	if ! command -v psql >/dev/null 2>&1; then
		echo "${caller}: psql not found; create ${db_name} yourself" >&2
		return 0
	fi

	if PGPASSWORD="${password}" _lfrStep "Check the database ${db_name}" psql -h "${host}" -p "${port}" -U "${user}" -tAc \
			"select 1 from pg_database where datname = '${db_name}'" 2>/dev/null |
			grep -q 1; then
		echo "${caller}: database ${db_name} already exists" >&2

		return 0
	fi

	# template0 with an explicit encoding, so the new database does not inherit whatever
	# the cluster's template1 happens to carry.
	if PGPASSWORD="${password}" _lfrStep "Create the database ${db_name}" psql -h "${host}" -p "${port}" -U "${user}" -q -c \
			"create database \"${db_name}\" with encoding 'UTF8' lc_collate 'en_US.UTF-8' lc_ctype 'en_US.UTF-8' template template0" \
			2>/dev/null; then
		echo "${caller}: created database ${db_name}" >&2
	else
		echo "${caller}: could not create database ${db_name}; create it yourself" >&2
	fi
}

# The database name in a bundle's portal-ext.properties, read out of jdbc.default.url.
_lfrWorktreeBundleDatabase() {
	sed -nE 's#^[[:space:]]*jdbc\.default\.url=jdbc:[a-z]+://[^/]+/([^?[:space:]]+).*#\1#p' \
		"${1}" | head -1
}

# A bundle directory outlives its worktree after an lfrWorktreeRemove --keep-bundle, and
# recreating the worktree used to adopt it in silence: its portal-ext.properties was left
# alone however stale it had become, and its database was reused with the previous
# incarnation's data in it, so the fresh checkout booted on old data. Say what was found
# and let the answer decide. Returns 0 when the bundle is kept, 1 once it has been moved
# aside for a fresh one to take its place.
_lfrWorktreeKeepSurvivingBundle() {
	local src_bundle="${1}" dst_bundle="${2}"
	local aside database db_name drift properties size tomcat written

	db_name="$(_lfrWorktreeBundleDatabase "${dst_bundle}/portal-ext.properties")"

	# Counted by property rather than by diff line, so a property whose value changed
	# counts once instead of twice.
	drift="$(diff <(_lfrWorktreeBundleComparable "${src_bundle}/portal-ext.properties") \
		<(_lfrWorktreeBundleComparable "${dst_bundle}/portal-ext.properties") |
		sed -nE 's/^[<>][[:space:]]*([^=]+)=.*/\1/p' | sort -u | wc -l)"

	size="$(du -sh "${dst_bundle}" 2>/dev/null | cut -f1)"
	tomcat="$(ls -d "${dst_bundle}"/tomcat-* 2>/dev/null | head -1)"
	tomcat="${tomcat##*/}"
	written="$(date -r "${dst_bundle}/portal-ext.properties" '+%Y-%m-%d %H:%M' 2>/dev/null)"

	properties="properties"

	if [ "${drift}" = 1 ]; then
		properties="property"
	fi

	database="none named in its config"

	if [ -n "${db_name}" ]; then
		database="${db_name}, still holding that bundle's data"
	fi

	echo "lfrWorktree: ${dst_bundle} already holds a bundle from an earlier worktree" >&2
	echo "  Size     : ${size:-unknown}${tomcat:+, built (${tomcat})}" >&2
	echo "  Config   : portal-ext.properties written ${written:-unknown}, differs from ${src_bundle} in ${drift} ${properties}" >&2
	echo "  Database : ${database}" >&2

	# No terminal to ask at (a script, a pipe), so keep it, which is what every run before
	# this prompt existed did. The lines above are the warning that used to be missing.
	if [ ! -t 0 ]; then
		echo "lfrWorktree: keeping it, since there is no terminal to ask at" >&2

		return 0
	fi

	if _lfrConfirm "lfrWorktree: reuse it as it is? (n moves it aside and wires a fresh one)"; then
		return 0
	fi

	aside="${dst_bundle}.old-$(date '+%Y%m%d-%H%M%S')"

	# Keep it rather than delete it: it is only here because --keep-bundle asked for it,
	# and a failed move means the directory is still in place, so reuse is the answer.
	if ! mv "${dst_bundle}" "${aside}"; then
		echo "lfrWorktree: cannot move ${dst_bundle} aside; keeping it" >&2

		return 0
	fi

	echo "lfrWorktree: moved the old bundle to ${aside}" >&2

	if [ -n "${db_name}" ]; then
		echo "lfrWorktree: the ${db_name} database still holds its data; reset it with lfrBundles -c, or drop it with dropdb ${db_name}" >&2
	fi

	return 1
}

# A bundle's portal-ext.properties without the two properties that are meant to differ
# between bundles, sorted so a reordered file is not reported as drift. jdbc.default.url
# names the bundle's own database, and portal.instance.inet.socket.address is rewritten by
# start-liferay.sh on every launch with whichever port it claimed.
_lfrWorktreeBundleComparable() {
	grep -vE '^[[:space:]]*(jdbc\.default\.url|portal\.instance\.inet\.socket\.address)=' \
		"${1}" | sort
}

# Give the worktree's bundle its own portal-ext.properties on its own database.
# $1 is the invoking clone's root, $2 the new worktree, $3 the bundle suffix.
# Resolves both bundle dirs the way `ant all` does (_lfrRepoBundleDir), creates the
# new one, and copies portal-ext.properties across with jdbc.default.url pointed at
# portal-<suffix>. Leaves an existing portal-ext.properties alone.
_lfrWorktreeBundleConfig() {
	local src_root="${1}" dir="${2}" bundle_suffix="${3}"
	local src_bundle dst_bundle db_name

	src_bundle="$(cd "${src_root}" && _lfrRepoBundleDir)" || return 0
	dst_bundle="$(cd "${dir}" && _lfrRepoBundleDir)" || return 0

	if [ ! -f "${src_bundle}/portal-ext.properties" ]; then
		echo "lfrWorktree: no portal-ext.properties in ${src_bundle}; nothing to copy" >&2
		return 0
	fi

	mkdir -p "${dst_bundle}" || return 1

	# _lfrRepoBundleDir can only canonicalize a bundle dir that already exists, so
	# canonicalize here now that it does, keeping the messages below readable.
	dst_bundle="$(cd "${dst_bundle}" && pwd)" || return 1

	if [ -e "${dst_bundle}/portal-ext.properties" ] &&
			_lfrWorktreeKeepSurvivingBundle "${src_bundle}" "${dst_bundle}"; then
		# Still make sure its database is there. A bundle configured by an earlier run
		# that predates database creation would otherwise stay broken forever.
		db_name="$(_lfrWorktreeBundleDatabase "${dst_bundle}/portal-ext.properties")"

		if [ -n "${db_name}" ]; then
			_lfrWorktreeCreateDatabase "${dst_bundle}/portal-ext.properties" "${db_name}"
		fi

		return 0
	fi

	# Recreate the directory, since the path that moves a surviving bundle aside leaves
	# nothing behind. A no-op on every other path, where the mkdir above made it.
	mkdir -p "${dst_bundle}" || return 1

	# Lowercased so the database name needs no quoting outside the psql calls.
	db_name="portal-${bundle_suffix,,}"

	sed -E "s#^([[:space:]]*jdbc\.default\.url=jdbc:[a-z]+://[^/]+/)[^?[:space:]]+#\1${db_name}#" \
		"${src_bundle}/portal-ext.properties" >"${dst_bundle}/portal-ext.properties" || return 1

	echo "lfrWorktree: copied portal-ext.properties to ${dst_bundle} (database -> ${db_name})" >&2

	_lfrWorktreeCreateDatabase "${dst_bundle}/portal-ext.properties" "${db_name}"
}

# The value of key $2 in the build stamp $1 that lfrAntAll writes (_lfrAntStampBuild).
_lfrWorktreeStampValue() {
	sed -n "s/^${2}=//p" "${1}" 2>/dev/null | head -1
}

# Echo the commit that the bundle of the source clone $1 holds, when a worktree can copy
# it: lfrAntAll stamped it from a clean tree, and nothing was deployed into the bundle or
# installed into the clone's .m2 after that. Otherwise say why on stderr and return 1.
_lfrWorktreeSourceCommit() {
	local src="${1}"
	local bundle commit newer stamp

	bundle="$(cd "${src}" 2>/dev/null && _lfrRepoBundleDir)" || {
		echo "lfrWorktree: ${src}: cannot resolve its bundle" >&2
		return 1
	}

	stamp="${bundle}/${_LFR_BUILD_STAMP}"

	if [ ! -f "${stamp}" ]; then
		echo "lfrWorktree: ${src}: its bundle has no build stamp; run lfrAntAll there" >&2
		return 1
	fi

	commit="$(_lfrWorktreeStampValue "${stamp}" commit)"

	if [ "$(_lfrWorktreeStampValue "${stamp}" clean)" != 1 ]; then
		echo "lfrWorktree: ${src}: the build of ${commit:0:13} ran on a tree with local changes" >&2
		return 1
	fi

	newer="$(find "${bundle}/osgi" "${bundle}"/tomcat-*/webapps "${src}/.m2" \
		-path "${bundle}/osgi/state" -prune -o \
		-type f \( -name '*.jar' -o -name '*.war' \) -newer "${stamp}" -print -quit 2>/dev/null)"

	if [ -n "${newer}" ]; then
		echo "lfrWorktree: ${src}: changed after the build of ${commit:0:13}: ${newer}" >&2
		return 1
	fi

	printf '%s\n' "${commit}"
}

# Echo "<clone><TAB><commit>" for the build that a branch at the ref $1 can use: a source
# clone with a valid stamp (_lfrWorktreeSourceCommit) whose commit is $1 or an ancestor of
# it, in the repo of the current directory. Any source counts, not only the clone of the
# same line, so while master, brian master, and EE master are on one commit, one build
# serves them all. The newest build wins. With $2, only that clone is tried. When no build
# fits, print why for each source and return 1.
_lfrWorktreeSourcePick() {
	local target="${1}" only="${2-}"
	local best="" best_commit="" best_count="" commit count out src
	local -a reasons=() sources=("${LFR_WORKTREE_SOURCES[@]}")

	if [ -n "${only}" ]; then
		sources=("${only}")
	fi

	for src in "${sources[@]}"; do
		[ -d "${src}" ] || continue

		if ! out="$(_lfrWorktreeSourceCommit "${src}" 2>&1)"; then
			reasons+=("${out}")
			continue
		fi

		commit="${out}"

		# The commit must be in this repo too, which another clone may not share.
		if ! git cat-file -e "${commit}^{commit}" 2>/dev/null; then
			_lfrStep "Fetch the build commit from ${src}" git fetch --quiet --no-tags "${src}" "$(git -C "${src}" branch --show-current)" 2>/dev/null ||
				true
		fi

		if ! git merge-base --is-ancestor "${commit}" "${target}" 2>/dev/null; then
			reasons+=("lfrWorktree: ${src}: its build ${commit:0:13} is not in ${target}")
			continue
		fi

		count="$(git rev-list --count "${commit}..${target}")"

		if [ -z "${best}" ] || [ "${count}" -lt "${best_count}" ]; then
			best="${src}" best_commit="${commit}" best_count="${count}"
		fi
	done

	if [ -z "${best}" ]; then
		[ "${#reasons[@]}" -gt 0 ] && printf '%s\n' "${reasons[@]}" >&2

		return 1
	fi

	if [ "${best_count}" -gt 0 ]; then
		echo "lfrWorktree: the build ${best_commit:0:13} of ${best} is ${best_count} commits behind ${target}; refresh that clone and run lfrAntAll there when you need the newer code" >&2
	fi

	printf '%s\t%s\n' "${best}" "${best_commit}"
}

# Copy the built bundle of the source clone $1 into the bundle of the worktree $2, and
# the build state of the clone that a module deploy needs. The new bundle keeps its own
# portal-ext.properties and database (_lfrWorktreeBundleConfig) and gets no data, logs,
# OSGi state, or Tomcat work of the source, since those belong to the source database.
# With $3 = replace, a bundle that already holds a Tomcat gets the build of the source in
# place of its own, and keeps its data, logs, and database (lfrWorktreeCopyBundle).
_lfrWorktreeCopyBundle() {
	local src="${1}" dir="${2}" mode="${3-}"
	local commit dst_bundle es sidecar src_bundle t

	src_bundle="$(cd "${src}" && _lfrRepoBundleDir)" || return 1
	dst_bundle="$(cd "${dir}" && _lfrRepoBundleDir)" || return 1

	# Only the Tomcat that the build uses (app.server.tomcat.version at the build commit).
	# A source bundle can keep an old Tomcat after a version bump; a copy of it makes
	# lfrBundles stop at its "Multiple tomcat directories found" picker.
	local keep tomcat_version
	local -a delete=() tomcats=()

	commit="$(_lfrWorktreeStampValue "${src_bundle}/${_LFR_BUILD_STAMP}" commit)"
	tomcat_version="$({ git -C "${src}" show "${commit:-HEAD}:app.server.properties" 2>/dev/null ||
		cat "${src}/app.server.properties"; } |
		sed -n 's/^[[:space:]]*app\.server\.tomcat\.version=//p' | head -1)"

	if [ -n "${tomcat_version}" ] && [ -d "${src_bundle}/tomcat-${tomcat_version}" ]; then
		keep="tomcat-${tomcat_version}"
		tomcats=(--include="/${keep}/" --exclude='/tomcat-*/')
	fi

	if ls -d "${dst_bundle}"/tomcat-* >/dev/null 2>&1; then
		if [ "${mode}" != replace ]; then
			echo "lfrWorktree: ${dst_bundle} already holds a Tomcat; not copied" >&2
			return 0
		fi

		# The old build goes: a Tomcat of another version, the OSGi state and the JSP
		# cache of the old modules, and each file of the old build that the source has
		# not (--delete). What rsync excludes stays, so the data and the logs stay.
		for t in "${dst_bundle}"/tomcat-*/; do
			t="$(basename "${t}")"

			if [ -d "${src_bundle}/${t}" ] && { [ -z "${keep}" ] || [ "${t}" = "${keep}" ]; }; then
				rm -rf "${dst_bundle:?}/${t}/temp" "${dst_bundle:?}/${t}/work"
			else
				rm -rf "${dst_bundle:?}/${t}"
			fi
		done

		rm -rf "${dst_bundle:?}/osgi/state"
		delete=(--delete)
	fi

	echo "lfrWorktree: copying the bundle ${src_bundle} -> ${dst_bundle}..." >&2

	_lfrStep "Copy the bundle ${src_bundle}" rsync -a "${delete[@]}" \
		--include=/data/ --include='/data/license/***' --exclude='/data/*' \
		--exclude=/deploy/ --exclude=/elasticsearch-sidecar/ --exclude=/glowroot/data/ \
		--exclude=/logs/ --exclude=/osgi/state/ --exclude=/reports/ \
		--exclude=/.lfr-deploy-head --exclude=/.lfr-deploy-orig/ \
		--exclude='/tomcat-*/logs/' --exclude='/tomcat-*/temp/' --exclude='/tomcat-*/work/' \
		--exclude='/*.bak*' --exclude='/*.log' --exclude='/*.zip' \
		--exclude='/portal-ext.properties*' --exclude=/portal-setup-wizard.properties \
		"${tomcats[@]}" "${src_bundle}/" "${dst_bundle}/" || return 1

	mkdir -p "${dst_bundle}/data" "${dst_bundle}/deploy" "${dst_bundle}/logs"

	# Only the Elasticsearch sidecar that this commit runs, not each old one (about 1 GB each).
	# The impl jar of the bundle gives the version, since master keeps the module of the old one.
	es="$(find "${src_bundle}/osgi/portal" "${src_bundle}/osgi/modules" -maxdepth 1 \
		-name 'com.liferay.portal.search.elasticsearch[0-9]*.impl.jar' 2>/dev/null |
		sed -E 's/.*elasticsearch([0-9]+)\.impl\.jar$/\1/' | sort -n | head -1)"
	es="portal-search-elasticsearch${es:-8}"
	sidecar="$(git -C "${src}" show "${commit}:modules/apps/${es}/${es}-impl/src/main/resources/META-INF/sidecar/sidecar.version" 2>/dev/null | head -1)"

	if [ -n "${sidecar}" ] && [ -d "${src_bundle}/elasticsearch-sidecar/${sidecar}" ]; then
		mkdir -p "${dst_bundle}/elasticsearch-sidecar"
		_lfrStep "Copy the Elasticsearch sidecar ${sidecar}" rsync -a "${delete[@]}" --exclude=/logs/ "${src_bundle}/elasticsearch-sidecar/${sidecar}" \
			"${dst_bundle}/elasticsearch-sidecar/" || return 1
	fi

	# The build state of the clone: each file that git ignores outside modules/, such as
	# the portal snapshots (.m2), lib/development, lib/portal, tools/sdk, the Gradle
	# distribution, tmp/lib-pre, and the compiled core. Only ignored files, so a tracked
	# file of the branch is never replaced. No -t, so the copies get a new mtime, newer
	# than the files of the checkout, and a check that compares the two does not see
	# them as stale. The IDE, the per-user properties, and .gradle stay out: lfrWorktree
	# writes those itself.
	local -a tops=()

	mapfile -t tops < <(cd "${src}" && ls -A | command grep -vxE 'modules|\.git|\.gradle|\.idea|workspaces')

	(
		cd "${src}" &&
		git ls-files --others --ignored --exclude-standard --directory -- "${tops[@]}" |
		command grep -vE "^[^/]*\\.${USER}\\.properties/?$"
	) | _lfrStep "Copy the build state of ${src}" rsync -rlpD --files-from=- "${src}/" "${dir}/" || return 1

	printf 'copied_from=%s\n' "${src_bundle}" >>"${dst_bundle}/${_LFR_BUILD_STAMP}"

	# The copy holds no deploy of this worktree: its deploy log starts again.
	if declare -F _lfrDeployHeadReset >/dev/null; then
		_lfrDeployHeadReset "${dst_bundle}"
		_lfrDeployHeadInstall "${dir}" >/dev/null
	fi

	echo "lfrWorktree: copied the bundle ($(du -sh "${dst_bundle}" 2>/dev/null | cut -f1)) and the build state of ${src}" >&2

	_lfrWorktreeGradleProperties "${src}" "${dir}" "${src_bundle}" "${dst_bundle}"
}

# Echo the value of the key $2 in the properties file $1, with the escapes of ant
# (\: and \=) removed.
_lfrWorktreePropertyValue() {
	sed -n "s/^${2//./\\.}=//p" "${1}" 2>/dev/null | head -1 | sed 's/\\\([:=]\)/\1/g'
}

# Return 0 when the .gradle/gradle.properties of the worktree $1 points Gradle at the
# worktree: liferay.home is the bundle $2, and the local Maven repo, when set, is in $1.
# Otherwise say which path is wrong on stderr and return 1.
_lfrWorktreeGradlePropertiesValid() {
	local dir="${1}" bundle="${2}"
	local file="${dir}/.gradle/gradle.properties" home m2

	[ -f "${file}" ] || {
		echo "lfrWorktree: ${file} does not exist" >&2
		return 1
	}

	home="$(_lfrWorktreePropertyValue "${file}" liferay.home)"
	m2="$(_lfrWorktreePropertyValue "${file}" systemProp.maven.repo.local)"

	if [ -z "${home}" ] || [ "$(realpath -m "${home}")" != "$(realpath -m "${bundle}")" ]; then
		echo "lfrWorktree: ${file} has liferay.home=${home}, not ${bundle}" >&2
		return 1
	fi

	case "$(realpath -m "${m2:-${dir}}")" in
	"$(realpath -m "${dir}")" | "$(realpath -m "${dir}")"/*) ;;
	*)
		echo "lfrWorktree: ${file} has systemProp.maven.repo.local=${m2}, outside ${dir}" >&2
		return 1
		;;
	esac
}

# Write the .gradle/gradle.properties of the worktree $2, the source clone $1 copied
# into it. Gradle reads the bundle and the .m2 paths from that file, which ant writes
# with absolute paths. The file of the source clone can name paths that no longer
# exist: on 2026-12-11 the master clone had moved after its build, and the copy put the
# old paths in a worktree. A deploy then failed, or went to a folder outside the
# worktree with no error. So ant writes the file again in the worktree, from the paths
# of the worktree. If ant fails, the paths of the source file are rewritten: those of
# the source bundle $3 point at the bundle $4, and those of the source clone at $2. In
# both cases the result is checked, and a wrong file returns 1.
_lfrWorktreeGradleProperties() {
	local src="${1}" dir="${2}" src_bundle="${3}" dst_bundle="${4}"
	local abs key line src_real val

	if [ -f "${dir}/build.xml" ] &&
		(cd "${dir}" && ANT_OPTS="${ANT_OPTS:--Xmx2560m}" ant -q update-gradle-properties) >/dev/null 2>&1 &&
		_lfrWorktreeGradlePropertiesValid "${dir}" "${dst_bundle}" 2>/dev/null; then
		echo "lfrWorktree: ant update-gradle-properties pointed Gradle at ${dst_bundle}" >&2
		return 0
	fi

	if [ -f "${src}/.gradle/gradle.properties" ]; then
		src_real="$(cd "${src}" && pwd -P)" || return 1

		mkdir -p "${dir}/.gradle"

		while IFS= read -r line || [ -n "${line}" ]; do
			key="${line%%=*}"
			val="${line#*=}"

			if [ "${key}" != "${line}" ] && [ "${val:0:1}" = / ]; then
				abs="$(realpath -m "${val}")"

				case "${abs}" in
				"${src_bundle}" | "${src_bundle}"/*) line="${key}=${dst_bundle}${abs#"${src_bundle}"}" ;;
				"${src_real}" | "${src_real}"/*) line="${key}=${dir}${abs#"${src_real}"}" ;;
				esac
			fi

			# A path inside a value (-javaagent\:<path>, destfile\=<path>).
			line="${line//"${src_real}/"/"${dir}/"}"

			printf '%s\n' "${line}"
		done <"${src}/.gradle/gradle.properties" >"${dir}/.gradle/gradle.properties"
	fi

	_lfrWorktreeGradlePropertiesValid "${dir}" "${dst_bundle}" || {
		echo "lfrWorktree: a Gradle deploy would not go to ${dst_bundle}. Run: cd ${dir} && ant update-gradle-properties" >&2
		return 1
	}
}

# A fresh worktree has nothing for IntelliJ to open, so offer lfrWorktreeIdeaInit once
# the worktree is wired and you are standing in it. It stays a command of its own because
# the copy takes about 17 seconds, which a worktree you only build from should not pay,
# so this asks rather than deciding either way. Set LFR_WORKTREE_IDEA to answer it in
# advance for a scripted run: 1 runs it, 0 skips it.
#
# Never fails the caller. The worktree is already made by the time this runs, so an
# IntelliJ project that did not get copied is worth a line, not a failed lfrWorktree.
_lfrWorktreeIdeaInitPrompt() {
	case "${LFR_WORKTREE_IDEA-}" in
	1 | [yY] | [yY][eE][sS])
		lfrWorktreeIdeaInit

		return 0
		;;
	0 | [nN] | [nN][oO])
		return 0
		;;
	esac

	# No terminal to ask at (a script, a pipe), so name the command instead of blocking on
	# a prompt nobody can answer.
	if [ ! -t 0 ]; then
		echo "lfrWorktree: run lfrWorktreeIdeaInit here to create the IntelliJ project" >&2

		return 0
	fi

	if ! _lfrConfirm "lfrWorktree: create the IntelliJ project too, with the debug profiles (about 17s)?"; then
		echo "lfrWorktree: skipped; run lfrWorktreeIdeaInit here when you want it" >&2

		return 0
	fi

	lfrWorktreeIdeaInit

	return 0
}

# Copy the invoking clone's per-user *.${USER}.properties into the nested worktree $2,
# where the checkout is <home>/portal. Two values change, since both are relative to the
# checkout: app.server.parent.dir becomes ${project.dir}/../bundles, the bundles/ folder
# next to it, and build.binaries.cache.dir becomes ../<cache> when the cache is one of
# LFR_BINARIES_CACHES, since _lfrWorktreeCacheLinks puts a link of that name in the home
# folder. Keep it relative: util.gradle builds the path as
# new File(rootDir.parentFile, <value>), so an absolute value lands under the checkout
# and the Yarn offline cache step finds nothing (NO-SOURCE, no error). A cache with
# another name gets the absolute path it has for the clone $1. Both are written even
# when the clone does not set them, so the tools that read the per-user file
# (_lfrRepoBundleDir, _lfrBundleRepoBranches) and the build both find them.
_lfrWorktreeNestedProperties() {
	local src_root="${1}" dir="${2}"
	local f name val cache="" value="" repo_name
	local -a copied=()

	# The cache path the clone uses: its own setting, else the default of build.properties
	# (../<build.binaries.cache.repository.name>), resolved against the clone.
	val="$(sed -n 's/^[[:space:]]*build\.binaries\.cache\.dir[[:space:]]*=[[:space:]]*//p' \
		"${src_root}/build.${USER}.properties" 2>/dev/null | tail -1)"

	if [ -z "${val}" ]; then
		repo_name="$(sed -n 's/^[[:space:]]*build\.binaries\.cache\.repository\.name[[:space:]]*=[[:space:]]*//p' \
			"${src_root}/build.properties" 2>/dev/null | tail -1)"
		[ -n "${repo_name}" ] && val="../${repo_name}"
	fi

	if [ -n "${val}" ]; then
		case "${val}" in
		/*) cache="$(realpath -m "${val}")" ;;
		*) cache="$(realpath -m "${src_root}/${val}")" ;;
		esac

		value="${cache}"

		for name in "${LFR_BINARIES_CACHES[@]}"; do
			[ "${cache##*/}" = "${name}" ] && value="../${name}"
		done
	fi

	for f in "${src_root}"/*."${USER}".properties; do
		[ -f "${f}" ] || continue
		name="$(basename "${f}")"
		sed -E -e 's#^([[:space:]]*app\.server\.parent\.dir[[:space:]]*=).*#\1${project.dir}/../bundles#' \
			-e "s#^([[:space:]]*build\.binaries\.cache\.dir[[:space:]]*=).*#\1${value}#" \
			"${f}" >"${dir}/${name}" || return 1
		copied+=("${name}")
	done

	f="${dir}/app.server.${USER}.properties"

	if ! command grep -q '^[[:space:]]*app\.server\.parent\.dir[[:space:]]*=' "${f}" 2>/dev/null; then
		printf 'app.server.parent.dir=${project.dir}/../bundles\n' >>"${f}" || return 1
		[ -n "$(printf '%s\n' "${copied[@]}" | command grep -xF "app.server.${USER}.properties")" ] ||
			copied+=("app.server.${USER}.properties")
	fi

	f="${dir}/build.${USER}.properties"

	if [ -n "${cache}" ] &&
		! command grep -q '^[[:space:]]*build\.binaries\.cache\.dir[[:space:]]*=' "${f}" 2>/dev/null; then
		printf 'build.binaries.cache.dir=%s\n' "${value}" >>"${f}" || return 1
		[ -n "$(printf '%s\n' "${copied[@]}" | command grep -xF "build.${USER}.properties")" ] ||
			copied+=("build.${USER}.properties")
	fi

	echo "lfrWorktree: copied per-user config (bundle -> \${project.dir}/../bundles, binaries cache -> ${value:-not set}): ${copied[*]}" >&2

	if [ -n "${cache}" ] && [ ! -d "${cache}" ]; then
		echo "lfrWorktree: the binaries cache ${cache} does not exist; the build will not find it" >&2
	fi
}

# Write the marker of the nested worktree home $1: the clone $2 it was made from, the
# branch $3, the database its bundle names, the source clone $4 whose build was copied
# (empty when none), and the date. The commands that act on the worktree read it, so they
# need not guess any of it from the folder name.
_lfrWorktreeWriteMarker() {
	local home="${1}" src_root="${2}" branch="${3}" source="${4-}" db=""

	if [ -f "${home}/bundles/portal-ext.properties" ]; then
		db="$(_lfrWorktreeBundleDatabase "${home}/bundles/portal-ext.properties")"
	fi

	{
		printf 'repo=%s\n' "${src_root}"
		printf 'branch=%s\n' "${branch}"
		printf 'database=%s\n' "${db}"
		printf 'source=%s\n' "${source}"
		printf 'created=%s\n' "$(date -Iseconds)"
	} >"${home}/${LFR_WORKTREE_MARKER}" || return 1

	echo "lfrWorktree: wrote ${home}/${LFR_WORKTREE_MARKER}" >&2

	_lfrWorktreeCacheLinks "${home}" "${src_root}"
}

# The binaries caches that tools expect next to a checkout (../<name>): the build
# default of build.properties and liferay-intellij (intellij_common checks
# ../liferay-binaries-cache-2017 and -2020, and asks for a clone or a symbolic link).
LFR_BINARIES_CACHES=("liferay-binaries-cache-2017" "liferay-binaries-cache-2020")

# Link each binaries cache that sits next to the clone $2 into the nested worktree
# home $1, so ../<cache> from the checkout resolves to the shared cache.
# A link that exists is left alone; a cache the clone does not have is skipped.
_lfrWorktreeCacheLinks() {
	local home="${1}" src_root="${2}" name target

	for name in "${LFR_BINARIES_CACHES[@]}"; do
		[ -e "${home}/${name}" ] || [ -L "${home}/${name}" ] && continue

		target="$(realpath -e "${src_root}/../${name}" 2>/dev/null)" || continue

		ln -s "${target}" "${home}/${name}" &&
			echo "lfrWorktree: linked ${home}/${name} -> ${target}" >&2
	done
}

lfrWorktree() {
	case "${1-}" in
	-h | --help)
		cat <<-'EOF'
			lfrWorktree - create a git worktree for a branch, wired to its own bundle.

			Usage:
			  lfrWorktree <branch>          if <branch> exists, check it out; else create
			                                it off upstream/master
			  lfrWorktree <branch> <base>   create <branch> off the given base ref
			                                (a local branch, <remote>/<ref>, or a sha)

			The worktree is one folder, liferay-portal-<branch> in LFR_WORKTREE_ROOT,
			and you are moved into it. A slash in <branch> becomes a dash in the folder. It holds the checkout (portal/), its bundle
			(bundles/), and a marker (.lfr-worktree: repo, branch, database, source).
			Your per-user *.${USER}.properties are copied in, pointed at
			${project.dir}/../bundles. The bundle gets your portal-ext.properties, on a
			database of its own (portal-<branch>), which is created for you when
			PostgreSQL is reachable. The binaries cache path stays ../<cache>, through
			a link in the home folder. Run from inside any liferay-portal clone. In a
			liferay-portal-ee clone, a new branch off any master is refused: make
			it from a liferay-portal clone.

			Two questions, both answered y or n:

			A bundle dir already there (what lfrWorktreeRemove --keep-bundle leaves) is
			reported with its size, its config's age and drift, and its database, and you
			say whether to reuse it. Answer n and it is moved aside as <dir>.old-<stamp>
			and a fresh one is wired; its database is left for you to reset.

			Then whether to run lfrWorktreeIdeaInit, which gives the worktree the
			IntelliJ project and the debug profiles in about 17 seconds. Set
			LFR_WORKTREE_IDEA=1 to always run it, 0 to never ask.

			Copy of a built bundle, so the worktree needs no `ant all`:
			  The clones in LFR_WORKTREE_SOURCES stay clean on their line (master,
			  brian master, EE master), and lfrAntAll stamps their bundle with the
			  commit it built. The newest valid build whose commit is in the base is
			  taken, from any source, so one build serves all lines while they are on
			  one commit. The new branch is cut from that commit, and the bundle and
			  the build state of the clone are copied in, on the new database. With
			  no valid build (not built, a dirty tree, a deploy after the build, not
			  in the base), each reason is printed, and the worktree is made as
			  before, off the tip of the base.
			  --copy-bundle=<clone>  copy only from this clone
			  --no-copy-bundle       never copy
		EOF
		return 0
		;;
	esac

	local copy=auto a
	local -a args=()

	for a in "$@"; do
		case "${a}" in
		--copy-bundle=*) copy="${a#--copy-bundle=}" ;;
		--no-copy-bundle) copy=none ;;
		*) args+=("${a}") ;;
		esac
	done

	local branch="${args[0]-}"
	local base="${args[1]:-${LFR_WORKTREE_BASE:-upstream/master}}"

	if [ -z "${branch}" ]; then
		echo "usage: lfrWorktree <branch> [base-ref]" >&2
		return 1
	fi

	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrWorktree: not inside a git repo" >&2
		return 1
	fi

	local src_root
	src_root="$(git rev-parse --show-toplevel)" || return 1

	# The repos tree (where worktrees are created) is configurable via
	# LFR_WORKTREE_ROOT (set in LfrCommon/lfr-repo-list.sh, overridable per user);
	# create it if it does not exist so a freshly-configured tree works without a
	# manual mkdir.
	local wt_root="${LFR_WORKTREE_ROOT:-${HOME}/liferay/repos}"
	local dir home
	dir="$(_lfrWorktreeDir "${branch}" "${wt_root}")" || return 1

	# The home folder is the worktree, so it must not exist yet.
	home="${dir%/*}"

	if [ -e "${home}" ]; then
		echo "lfrWorktree: ${home} already exists" >&2
		return 1
	fi

	mkdir -p "${wt_root}" || {
		echo "lfrWorktree: cannot create worktree root ${wt_root}" >&2
		return 1
	}

	# The base must be fresh before the build to copy is picked from it. Only treat a
	# "<a>/<b>" base as a remote ref (and fetch to refresh it) when <a> is a real remote;
	# otherwise it is a local ref (e.g. a branch literally named feature/x).
	local exists=0 remote="${base%%/*}" ref="${base#*/}"

	if git show-ref --verify --quiet "refs/heads/${branch}"; then
		exists=1
	elif [ "${ref}" = master ] && [ "${remote}" != "${base}" ] &&
		git remote --verbose | command grep -Eq '[:/]liferay/liferay-portal-ee(\.git)? '; then
		# A branch on master in the EE clone gets the liferay-portal-ee settings in pr-check.
		echo "lfrWorktree: this is a liferay-portal-ee clone, so it takes no branch on ${base}; make a branch on master from a liferay-portal clone" >&2
		return 1
	elif [ "${remote}" != "${base}" ] && git remote get-url "${remote}" >/dev/null 2>&1; then
		echo "lfrWorktree: fetching ${remote} ${ref}..." >&2
		_lfrStep "Fetch ${remote} ${ref}" git fetch "${remote}" "${ref}" || return 1
	elif ! git rev-parse --verify --quiet "${base}^{commit}" >/dev/null; then
		echo "lfrWorktree: base ref '${base}' not found (not a local ref or <remote>/<ref>)" >&2
		return 1
	fi

	# The clone whose built bundle this worktree copies, and the commit it holds.
	local source="" source_commit="" pick target="${base}" only=""

	[ "${exists}" = 1 ] && target="${branch}"

	case "${copy}" in
	none | auto) ;;
	*)
		only="$(cd "${copy}" 2>/dev/null && git rev-parse --show-toplevel)" || {
			echo "lfrWorktree: --copy-bundle: ${copy} is not a git repo" >&2
			return 1
		}
		;;
	esac

	if [ "${copy}" != none ] && { [ -n "${only}" ] || [ "${#LFR_WORKTREE_SOURCES[@]}" -gt 0 ]; }; then
		if pick="$(_lfrWorktreeSourcePick "${target}" "${only}")"; then
			source="${pick%%$'\t'*}"
			source_commit="${pick#*$'\t'}"
		else
			[ -z "${only}" ] || return 1
			echo "lfrWorktree: no build of a source clone is in ${target}; the bundle is not copied, and the worktree needs lfrAntAll" >&2
		fi
	fi

	if [ "${exists}" = 1 ]; then
		# The branch already exists: check it out in the new worktree (git refuses
		# if it is already checked out elsewhere; relay that error). base is ignored.
		echo "lfrWorktree: branch ${branch} exists; checking it out in ${dir}..." >&2
		_lfrStep "Check out ${branch} in ${dir}" git worktree add "${dir}" "${branch}" || return 1
	elif [ -n "${source}" ]; then
		# Cut the branch from the commit of the copied bundle, not from the tip of the
		# base, so the worktree and its bundle hold the same code.
		echo "lfrWorktree: cutting ${branch} from ${source_commit:0:13}, the build of ${source}" >&2
		_lfrStep "Check out ${branch} in ${dir}" git worktree add -b "${branch}" "${dir}" "${source_commit}" || return 1
	else
		# New branch off the base ref, fetched above.
		_lfrStep "Check out ${branch} in ${dir}" git worktree add -b "${branch}" "${dir}" "${base}" || return 1
	fi

	# Copy the invoking clone's per-user (gitignored) *.${USER}.properties into the
	# worktree, pointed at the bundles/ folder of its home. Slashes in the branch
	# become dashes in the database name.
	local bundle_suffix="${branch//\//-}"

	_lfrWorktreeNestedProperties "${src_root}" "${dir}" || return 1

	_lfrWorktreeBundleConfig "${src_root}" "${dir}" "${bundle_suffix}"

	_lfrWorktreeWriteMarker "${home}" "${src_root}" "${branch}" "${source}"

	if [ -n "${source}" ]; then
		_lfrWorktreeCopyBundle "${source}" "${dir}" ||
			echo "lfrWorktree: the copy of the bundle failed, see above" >&2
	fi

	# Share the Gradle build cache when the invoking clone shares it, so the first
	# build of the worktree reuses the module outputs that the clones built.
	if [ -f "${src_root}/.gradle/init.d/lfr-build-cache.gradle" ] && declare -F lfrCache >/dev/null 2>&1; then
		lfrCache on "${dir}" >&2
	fi

	cd "${dir}" || return 1

	_lfrWorktreeIdeaInitPrompt
}

# Echo the path to deploy for the file $2 of the worktree $1: a module, or a portal core
# directory. Return 1 if no deploy holds the file.
_lfrWorktreeFileModule() {
	local root="${1}" file="${2}"
	local dir

	case "${file}" in
	portal-impl/* | portal-kernel/* | portal-test/* | portal-web/* | util-*/*)
		printf '%s\n' "${file%%/*}"
		;;
	modules/*)
		dir="${root}/$(dirname "${file}")"

		while [ "${dir}" != "${root}/modules" ] && [ "${dir}" != / ]; do
			[ -f "${dir}/bnd.bnd" ] && [ -f "${dir}/build.gradle" ] && break
			dir="$(dirname "${dir}")"
		done

		[ -f "${dir}/.lfrbuild-portal" ] || return 1
		printf '%s\n' "${dir#"${root}/"}"
		;;
	*)
		return 1
		;;
	esac
}

# Echo the modules of the worktree $1 that differ from commit $2 (committed, staged,
# unstaged, or untracked), as the paths to deploy: a module, or a portal core directory.
_lfrWorktreeChangedModules() {
	local root="${1}" commit="${2}"
	local file rel
	declare -A seen=()

	while IFS= read -r file; do
		rel="$(_lfrWorktreeFileModule "${root}" "${file}")" || continue
		[ -n "${seen[${rel}]-}" ] && continue
		seen[${rel}]=1
		printf '%s\n' "${rel}"
	done < <(cd "${root}" && { git diff --name-only "${commit}"; git ls-files --others --exclude-standard; } | sort -u)
}

# The names of the files that a deploy of the module $2 of the checkout $1 writes: the
# Bundle-SymbolicName and the folder name of a module, or for the portal core the folder
# name and its snapshot name in .m2 (portal-kernel and com.liferay.portal.kernel).
_lfrWorktreeDeployNames() {
	local root="${1}" rel="${2}"

	case "${rel}" in
	modules/*)
		sed -n 's/^Bundle-SymbolicName:[[:space:]]*\([^;[:space:]]*\).*/\1/p' "${root}/${rel}/bnd.bnd" 2>/dev/null | head -1
		basename "${rel}"
		;;
	*)
		printf '%s\ncom.liferay.%s\n' "${rel}" "${rel//-/.}"
		;;
	esac
}

# Return 0 when a gradlew or ant process runs in the checkout $1, that is, its current
# folder is in $1. The command lines are read from /proc, as in _lfrWorktreeGradleDaemonPids.
_lfrWorktreeBuildRunning() {
	local dir="${1%/}" proc cwd

	for proc in /proc/[0-9]*; do
		cwd="$(readlink "${proc}/cwd" 2>/dev/null)" || continue

		case "${cwd}/" in
		"${dir}/"*) ;;
		*) continue ;;
		esac

		tr '\0' ' ' <"${proc}/cmdline" 2>/dev/null |
			command grep -qE 'GradleWrapperMain|org\.apache\.tools\.ant\.launch|(^|/)gradlew( |$)' && return 0
	done

	return 1
}

# Return 0 when the file $3 of the worktree $1 is newer than the deploy time $4 (seconds)
# only because git wrote it again. Both must be true: a rebase, reset, checkout, merge, or
# cherry-pick ran in the worktree after the deploy and at or before the time of the file,
# and the content of the file is the same as on the branch $2 at the deploy, or as in the
# first commit of the branch after the deploy (the commit of the change that was deployed).
# A change that was committed with no deploy and then written again by a rebase is not
# found.
_lfrWorktreeRewrittenAfter() {
	local wt="${1}" branch="${2}" file="${3}" deploy="${4}"
	local after="" at_deploy="" mtime now sha t

	mtime="$(stat -c %Y "${wt}/${file}")" || return 1

	git -C "${wt}" reflog show --date=unix --format='%gd %gs' HEAD 2>/dev/null |
		awk -v a="${deploy}" -v b="$((mtime + 5))" '
			{
				t = $1
				sub(/.*@\{/, "", t)
				sub(/\}.*/, "", t)
				$1 = ""

				if (t + 0 >= a && t + 0 <= b && $0 ~ /^ (rebase|reset|checkout|merge|cherry-pick|pull)/) {
					found = 1
					exit
				}
			}
			END { exit !found }' || return 1

	while read -r sha t; do
		t="${t##*@\{}"
		t="${t%\}}"

		if [ "${t}" -le "${deploy}" ]; then
			at_deploy="${sha}"
			break
		fi

		after="${sha}"
	done < <(git -C "${wt}" reflog show --date=unix --format='%H %gd' "refs/heads/${branch}" 2>/dev/null)

	now="$(git -C "${wt}" rev-parse --verify --quiet "HEAD:${file}")" || return 1

	for sha in "${at_deploy}" "${after}"; do
		[ -n "${sha}" ] && [ "$(git -C "${wt}" rev-parse --verify --quiet "${sha}:${file}")" = "${now}" ] && return 0
	done

	return 1
}

# Echo "<worktree><TAB><head>" for the branch below the branch of the checkout $1 in its
# stack (git config branch.<branch>.lfrStack), when the bundle of the worktree of that
# branch holds the code of its head, so that the branch can copy that bundle in place of
# the master build. The checks:
# - the stamp of that bundle is from a clean build, and its commit is in the branch below
#   and holds the master base of the branch below,
# - the branch below has commits that master does not have (else it is merged: use the
#   master build),
# - its worktree has no git operation under way, and no gradlew or ant that runs in it,
# - its bundle holds no local change: a deploy of the module came after the change. A
#   test file does not count. A local change that is newer than each deploy is only a
#   warning,
# - this branch contains the head of the branch below (else run lfrGitRebaseStack),
# - each jar or war newer than the stamp belongs to a module that the branch below
#   changes. The test jars in osgi/test, and their copies in osgi/modules that a start
#   with -t makes, do not count,
# - each module that the branch below changes has a clean deploy in the deploy log with
#   the same content as the head (_lfrDeployHeadState). If the log has no such line,
#   the module has a jar newer than each file that it changes, except a file that git
#   wrote again with the same content (_lfrWorktreeRewrittenAfter). File times, not
#   commit times: a rebase gives each commit a new time.
# Return 2, with no message, when the branch has no branch below. Return 1 and print each
# failed check when the bundle does not fit. Return 3, and print the worktree and the
# head, when the only failed check is that the bundle holds local changes: the caller
# asks if that is OK.
_lfrWorktreeStackSource() {
	local root="${1}"
	local below="" build bundle cur head i line m master_ref merge_base name newest p stack stale stamp stamp_time wt
	local -a branches=() held=() local_files=() modules=() names=() not_held=() reasons=() unknown=()
	declare -A artifact=() local_module=()

	cur="$(git -C "${root}" symbolic-ref --quiet --short HEAD)" || return 2
	stack="$(git -C "${root}" config --get "branch.${cur}.lfrStack")" || return 2
	read -ra branches <<<"${stack}"

	for ((i = 1; i < ${#branches[@]}; i++)); do
		[ "${branches[i]}" = "${cur}" ] && below="${branches[i - 1]}"
	done

	[ -n "${below}" ] || return 2

	p="lfrWorktreeCopyBundle: the branch below, ${below}"

	wt="$(git -C "${root}" worktree list --porcelain |
		awk -v b="branch refs/heads/${below}" '/^worktree /{w = substr($0, 10)} $0 == b {print w; exit}')"

	if [ -z "${wt}" ]; then
		echo "${p}, has no worktree" >&2
		return 1
	fi

	head="$(git -C "${root}" rev-parse --verify --quiet "refs/heads/${below}")" || return 1

	bundle="$(cd "${wt}" && _lfrRepoBundleDir)" || {
		echo "${p}: cannot resolve the bundle of ${wt}" >&2
		return 1
	}

	stamp="${bundle}/${_LFR_BUILD_STAMP}"

	if [ ! -f "${stamp}" ]; then
		echo "${p}: its bundle has no build stamp: ${bundle}" >&2
		return 1
	fi

	build="$(_lfrWorktreeStampValue "${stamp}" commit)"

	if [ "$(_lfrWorktreeStampValue "${stamp}" clean)" != 1 ]; then
		reasons+=("${p}: the build ${build:0:13} of its bundle ran on a tree with local changes")
	fi

	if ! git -C "${root}" merge-base --is-ancestor "${build}" "${head}" 2>/dev/null; then
		echo "${p}: the build ${build:0:13} of its bundle is not in the branch" >&2
		return 1
	fi

	for master_ref in refs/remotes/upstream/master refs/remotes/origin/master refs/heads/master; do
		git -C "${root}" show-ref --verify --quiet "${master_ref}" && break
		master_ref=""
	done

	if [ -n "${master_ref}" ] && merge_base="$(git -C "${root}" merge-base "${head}" "${master_ref}")"; then
		if ! git -C "${root}" cherry "${master_ref}" "${head}" "${merge_base}" | command grep -q '^+'; then
			echo "${p}: master has each commit of the branch; copy the master build" >&2
			return 1
		fi

		if ! git -C "${root}" merge-base --is-ancestor "${merge_base}" "${build}"; then
			echo "${p}: its base ${merge_base:0:13} is newer than the build ${build:0:13} of its bundle" >&2
			return 1
		fi
	fi

	for i in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD; do
		if [ -e "$(git -C "${wt}" rev-parse --git-path "${i}")" ]; then
			reasons+=("${p}: a git operation is under way in ${wt} (${i})")
			break
		fi
	done

	if _lfrWorktreeBuildRunning "${wt}"; then
		reasons+=("${p}: a gradlew or ant runs in ${wt}; try again when it ends")
	fi

	if ! git -C "${root}" merge-base --is-ancestor "${head}" HEAD; then
		reasons+=("${p}: this branch does not contain its head ${head:0:13}; run lfrGitRebaseStack first")
	fi

	# The deployed files, with the newest time of each name, and the files newer than the stamp.
	mapfile -t modules < <(_lfrWorktreeChangedModules "${wt}" "${build}")

	for m in "${modules[@]}"; do
		mapfile -t -O "${#names[@]}" names < <(_lfrWorktreeDeployNames "${wt}" "${m}")
	done

	# The local changes of the worktree below, except tests, which no deployed jar holds.
	mapfile -t local_files < <(
		cd "${wt}" &&
		{ git diff --name-only HEAD; git ls-files --others --exclude-standard; } |
		sort -u | command grep -vE '/src/test[^/]*/'
	)

	for line in "${local_files[@]}"; do
		m="$(_lfrWorktreeFileModule "${wt}" "${line}")" || continue
		local_module[${line}]="${m}"
		mapfile -t -O "${#names[@]}" names < <(_lfrWorktreeDeployNames "${wt}" "${m}")
	done

	stamp_time="$(stat -c %Y "${stamp}")"

	while IFS=$'\t' read -r line name newest; do
		case "${line}" in
		N) artifact[${name}]="${newest}" ;;
		U)
			# A start with -t copies the test jars of osgi/test into osgi/modules.
			[ "${name#"${bundle}/osgi/modules/"}" != "${name}" ] &&
				cmp -s "${name}" "${bundle}/osgi/test/${name##*/}" && continue
			unknown+=("${name}")
			;;
		esac
	done < <(
		find "${bundle}/osgi" "${bundle}"/tomcat-*/webapps "${wt}/.m2" \
			-path "${bundle}/osgi/state" -prune -o \
			-type f \( -name '*.jar' -o -name '*.war' \) -printf '%T@\t%p\n' 2>/dev/null |
		awk -F '\t' -v stamp="${stamp_time}" -v test="${bundle}/osgi/test/" -v list="$(printf '%s\n' "${names[@]}")" '
			BEGIN { n = split(list, want, "\n") }
			{
				base = $2
				sub(/.*\//, "", base)
				hit = 0

				for (i = 1; i <= n; i++) {
					if (want[i] == "") continue
					if (base == want[i] ".jar" || base == want[i] ".war" || index(base, want[i] "-") == 1) {
						hit = 1
						if ($1 > best[want[i]]) best[want[i]] = $1
					}
				}

				if (!hit && $1 > stamp + 1 && index($2, test) != 1) print "U\t" $2 "\t"
			}
			END { for (w in best) print "N\t" w "\t" best[w] }')

	if [ "${#unknown[@]}" -gt 0 ]; then
		reasons+=("${p}: changed after the build ${build:0:13}, but no module of the branch: ${unknown[0]} (and $((${#unknown[@]} - 1)) more)")
	fi

	# A local change is in the bundle if a deploy of its module came after it. A local
	# change that is newer than each deploy is not, unless an earlier version of it was
	# deployed: only a warning.
	for line in "${!local_module[@]}"; do
		newest="$(_lfrWorktreeStackNewest "${wt}" "${local_module[${line}]}")"

		if [ -n "${newest}" ] && { [ ! -e "${wt}/${line}" ] || [ "${newest%.*}" -ge "$(stat -c %Y "${wt}/${line}")" ]; }; then
			held+=("${line}")
		else
			not_held+=("${line}")
		fi
	done

	if [ "${#not_held[@]}" -gt 0 ]; then
		echo "${p}: warning: its bundle does not hold these local changes, unless an earlier version of them was deployed: ${not_held[*]}" >&2
	fi

	for m in "${modules[@]}"; do
		# The deploy log is exact: a clean deploy of the same content as the head.
		declare -F _lfrDeployHeadState >/dev/null &&
			_lfrDeployHeadState "${bundle}" "${wt}" "${m}" "${head}" >/dev/null && continue

		newest="$(_lfrWorktreeStackNewest "${wt}" "${m}")"

		if [ -z "${newest}" ]; then
			reasons+=("${p}: ${m} is not deployed in its bundle")
			continue
		fi

		newest="${newest%.*}"
		stale=""

		while IFS= read -r line; do
			[ -f "${wt}/${line}" ] || continue
			[ "$(stat -c %Y "${wt}/${line}")" -gt "${newest}" ] || continue
			_lfrWorktreeRewrittenAfter "${wt}" "${below}" "${line}" "${newest}" && continue
			stale="${line}"
			break
		done < <(git -C "${wt}" diff --name-only "${build}" -- "${m}" | command grep -vE '/src/test[^/]*/')

		if [ -n "${stale}" ]; then
			reasons+=("${p}: ${m} is not deployed after the change of ${stale##*/}")
		fi
	done

	if [ "${#reasons[@]}" -gt 0 ]; then
		printf '%s\n' "${reasons[@]}" >&2
		[ "${#held[@]}" -gt 0 ] &&
			echo "${p}: its bundle holds these local changes, which no commit has: ${held[*]}" >&2
		return 1
	fi

	printf '%s\t%s\n' "${wt}" "${head}"

	if [ "${#held[@]}" -gt 0 ]; then
		echo "${p}: its bundle holds these local changes, which no commit has: ${held[*]}" >&2
		return 3
	fi
}

# Echo the newest time of a deployed file of the module $2 of the worktree $1, from the
# map artifact of the caller (_lfrWorktreeStackSource), or nothing if none is deployed.
_lfrWorktreeStackNewest() {
	local wt="${1}" m="${2}"
	local name newest=""

	while IFS= read -r name; do
		[ -n "${artifact[${name}]-}" ] || continue
		[ -z "${newest}" ] || awk -v a="${artifact[${name}]}" -v b="${newest}" 'BEGIN { exit !(a > b) }' &&
			newest="${artifact[${name}]}"
	done < <(_lfrWorktreeDeployNames "${wt}" "${m}")

	printf '%s' "${newest}"
}

# Give an existing worktree the built bundle of a source clone, in place of its own, so
# it needs no `ant all`. Keeps the database, data, logs, and portal-ext.properties.
lfrWorktreeCopyBundle() {
	case "${1-}" in
	-h | --help)
		cat <<-'EOF'
			lfrWorktreeCopyBundle - give this worktree the built bundle of a source clone.

			Usage:
			  lfrWorktreeCopyBundle                 copy the newest build of a clone in
			                                        LFR_WORKTREE_SOURCES that this branch
			                                        contains
			  lfrWorktreeCopyBundle --from=<clone>  copy from this clone, or from the
			                                        worktree of the branch below
			  lfrWorktreeCopyBundle -y              do not ask before the copy
			  lfrWorktreeCopyBundle --accept-local  copy the bundle of the branch below
			                                        also if it holds local changes

			Run it inside the worktree, with its bundle stopped. It also runs in a
			source clone whose head is the same commit as the build of another one,
			with no local change: then that clone needs no lfrAntAll of its own. The Tomcat, the OSGi
			modules, the Elasticsearch sidecar, and the build state of the clone (.m2,
			lib, tmp/lib-pre) are replaced with the build of the source. The database,
			data, logs, and portal-ext.properties stay. The OSGi state and the JSP
			cache are cleared. Only the Tomcat of app.server.tomcat.version at the
			build commit is kept. ant update-gradle-properties writes
			.gradle/gradle.properties with the paths of the worktree. If liferay.home
			is not the bundle of the worktree after that, the copy fails.

			The branch must contain the commit of the source build. If no build fits,
			it names each build, and you rebase onto one: lfrGitRebaseOnto <commit>. After the copy, it lists the
			modules that the branch changes: deploy them, or the bundle runs master.

			A branch of a stack (git config branch.<branch>.lfrStack) first tries the
			bundle of the worktree of the branch below. It copies that bundle only if
			the bundle holds the code of the head of the branch below: a clean build
			that holds the master base of that branch, no git operation or build
			under way in that worktree, no local change in its bundle, this
			branch contains that head (else run lfrGitRebaseStack), each jar newer
			than the stamp is of a module of that branch, and each module of that
			branch is deployed after its last change. Then it lists only the modules
			that this branch changes over that head. If a check fails, it says which
			one, and it copies the master build. A local change counts only if a
			deploy of its module came after it, and a test file never counts. If
			the bundle holds a local change and each other check passes, it names
			the files and asks if it can copy that bundle. With -y or with no
			terminal it does not ask: run it again with --accept-local after you
			agree, or commit the change. If master has the commits of the
			branch below, it copies the master build. The bundle below can run during
			the copy.
		EOF
		return 0
		;;
	esac

	local from="" yes=0 accept_local=0 a

	for a in "$@"; do
		case "${a}" in
		--from=*) from="${a#--from=}" ;;
		--accept-local) accept_local=1 ;;
		-y | --yes) yes=1 ;;
		*)
			echo "lfrWorktreeCopyBundle: unknown argument ${a}; see -h" >&2
			return 1
			;;
		esac
	done

	local root bundle source commit pick pid
	root="$(git rev-parse --show-toplevel 2>/dev/null)" || {
		echo "lfrWorktreeCopyBundle: not inside a git repo" >&2
		return 1
	}

	bundle="$(cd "${root}" && _lfrRepoBundleDir)" || {
		echo "lfrWorktreeCopyBundle: cannot resolve the bundle of ${root}" >&2
		return 1
	}

	local s is_source=0
	local -a others=()

	for s in "${LFR_WORKTREE_SOURCES[@]}"; do
		if [ "$(cd "${s}" 2>/dev/null && pwd -P)" = "$(cd "${root}" && pwd -P)" ]; then
			is_source=1
		else
			others+=("${s}")
		fi
	done

	if declare -F _lfrBundlePidForDir >/dev/null 2>&1 && pid="$(_lfrBundlePidForDir "${bundle}")"; then
		echo "lfrWorktreeCopyBundle: the bundle runs (PID ${pid}); stop it first: ${bundle}" >&2
		return 1
	fi

	if [ -n "${from}" ]; then
		from="$(cd "${from}" 2>/dev/null && git rev-parse --show-toplevel)" || {
			echo "lfrWorktreeCopyBundle: --from is not a git repo" >&2
			return 1
		}
	fi

	# A source clone takes only another source, and only at its own head, so its stamp
	# stays true: the bundle holds exactly the commit of the clone.
	if [ "${is_source}" = 1 ]; then
		if [ -n "$(git -C "${root}" status --porcelain --untracked-files=no)" ]; then
			echo "lfrWorktreeCopyBundle: ${root} is a source clone with local changes" >&2
			return 1
		fi

		if [ -z "${from}" ]; then
			pick="$(cd "${root}" && LFR_WORKTREE_SOURCES=("${others[@]}") && _lfrWorktreeSourcePick HEAD)"
		else
			pick="$(cd "${root}" && _lfrWorktreeSourcePick HEAD "${from}")"
		fi

		if [ -z "${pick}" ] || [ "${pick#*$'\t'}" != "$(git -C "${root}" rev-parse HEAD)" ]; then
			echo "lfrWorktreeCopyBundle: ${root} is a source clone, and no other source has a build of its head; run lfrAntAll there" >&2
			return 1
		fi
	fi

	# A branch of a stack copies the bundle of the branch below while that bundle holds the
	# code of its head (_lfrWorktreeStackSource). If it does not, the branch copies the master
	# build. --from=<worktree of the branch below> takes only that bundle.
	local stack=0 stack_log stack_pick="" stack_rc=2 from_source=0

	for s in "${LFR_WORKTREE_SOURCES[@]}"; do
		[ -n "${from}" ] && [ "$(cd "${s}" 2>/dev/null && pwd -P)" = "$(cd "${from}" && pwd -P)" ] && from_source=1
	done

	if [ "${is_source}" = 0 ] && [ "${from_source}" = 0 ]; then
		stack_log="$(mktemp)"
		stack_pick="$(_lfrWorktreeStackSource "${root}" 2>"${stack_log}")"
		stack_rc=$?

		if [ "${stack_rc}" = 3 ]; then
			cat "${stack_log}" >&2
			: >"${stack_log}"

			if [ "${accept_local}" = 1 ]; then
				stack_rc=0
			elif [ "${yes}" != 1 ] && [ -t 0 ] &&
					_lfrConfirm "lfrWorktreeCopyBundle: copy the bundle below with these local changes?"; then
				stack_rc=0
			else
				echo "lfrWorktreeCopyBundle: to copy the bundle below with these local changes, run again with --accept-local" >&2
				stack_rc=1
			fi
		fi

		if [ -n "${from}" ]; then
			if [ "${stack_rc}" != 0 ] ||
					[ "$(cd "${stack_pick%%$'\t'*}" && pwd -P)" != "$(cd "${from}" && pwd -P)" ]; then
				cat "${stack_log}" >&2
				rm -f "${stack_log}"
				echo "lfrWorktreeCopyBundle: ${from} is not a source clone, and not a worktree of the branch below whose bundle fits" >&2
				return 1
			fi
		fi

		if [ "${stack_rc}" = 0 ]; then
			cat "${stack_log}" >&2
			pick="${stack_pick}"
			stack=1
		elif [ "${stack_rc}" = 1 ]; then
			cat "${stack_log}" >&2
			echo "lfrWorktreeCopyBundle: the bundle of the branch below does not fit; copy the master build" >&2
		fi

		rm -f "${stack_log}"
	fi

	[ -n "${pick-}" ] || pick="$(cd "${root}" && _lfrWorktreeSourcePick HEAD "${from}")" || {
		echo "lfrWorktreeCopyBundle: this branch contains no build of a source clone." >&2
		echo "  Rebase it onto a build above, so the branch and the bundle hold the same code: lfrGitRebaseOnto <commit>" >&2
		return 1
	}

	source="${pick%%$'\t'*}"
	commit="${pick#*$'\t'}"

	if [ "${stack}" = 1 ]; then
		echo "Source : ${source} (the bundle of the branch below, at ${commit:0:13})"

		if declare -F _lfrBundlePidForDir >/dev/null 2>&1 &&
				pid="$(_lfrBundlePidForDir "$(cd "${source}" && _lfrRepoBundleDir)")"; then
			echo "         It runs (PID ${pid}). The copy skips its OSGi state, logs, data, and work folders."
		fi
	else
		echo "Source : ${source} (build of ${commit:0:13})"
	fi
	echo "Bundle : ${bundle} (its Tomcat and OSGi modules are replaced; database, data, and logs stay)"

	if [ "${yes}" != 1 ] && ! _lfrConfirm "lfrWorktreeCopyBundle: copy?"; then
		echo "lfrWorktreeCopyBundle: nothing copied" >&2
		return 1
	fi

	(cd "${root}" && _lfrWorktreeCopyBundle "${source}" "${root}" replace) || return 1

	if [ "${stack}" = 1 ]; then
		printf 'stack_head=%s\n' "${commit}" >>"${bundle}/${_LFR_BUILD_STAMP}"
	fi

	# The copy gives the compiled core a new mtime, newer than each source of the
	# checkout. Ant compares mtimes, so an ant deploy of the core skips each change of
	# the branch after the build commit. Touch these sources, so that ant compiles them.
	local -a sources=()
	local f

	mapfile -t sources < <(
		cd "${root}" &&
		{
			git diff --name-only "${commit}" -- portal-impl portal-kernel portal-test portal-web 'util-*'
			git ls-files --others --exclude-standard -- portal-impl portal-kernel portal-test portal-web 'util-*'
		} | sort -u
	)

	for f in "${sources[@]}"; do
		[ -f "${root}/${f}" ] && touch "${root}/${f}"
	done

	local -a modules=()
	mapfile -t modules < <(_lfrWorktreeChangedModules "${root}" "${commit}")

	if [ "${#modules[@]}" = 0 ]; then
		echo "lfrWorktreeCopyBundle: the branch changes no deployed module; the bundle is ready" >&2
		return 0
	fi

	local -a core=() gradle=() m

	for m in "${modules[@]}"; do
		case "${m}" in
		modules/*) gradle+=("${m}") ;;
		*) core+=("${m}") ;;
		esac
	done

	echo "lfrWorktreeCopyBundle: deploy what the branch changes, or the bundle runs ${commit:0:13} without it." >&2

	if [ "${#gradle[@]}" -gt 0 ]; then
		echo "  Modules (gradlew deploy in each):" >&2
		printf '    %s\n' "${gradle[@]}" >&2
	fi

	if [ "${#core[@]}" -gt 0 ]; then
		echo "  Portal core (ant deploy install-portal-snapshot in each, then a restart; lfrAntAll when a changed API breaks other modules):" >&2
		printf '    %s\n' "${core[@]}" >&2
	fi
}

# IntelliJ keeps a project's state outside the project directory, so removing a worktree
# leaves it behind: the Welcome screen still offers the path that is gone, and around
# 26 MB of caches for a Liferay worktree stay on disk. The helpers below clear that
# state; the state that lives inside the worktree (.idea, *.iml) goes with it.
#
# A cache directory is named <project>.<hash>, where the hash is Java's String.hashCode
# of the project's absolute path in hex, so it is computed here rather than guessed by
# name. That matters: two projects can share a name (a liferay-portal clone plus another
# one on a second drive), and only the hash tells their caches apart.
_lfrWorktreeIdeaHash() {
	awk -v dir="${1}" 'BEGIN {
		for (i = 1; i < 128; i++) {
			code[sprintf("%c", i)] = i
		}

		for (i = 1; i <= length(dir); i++) {
			hash = (31 * hash + code[substr(dir, i, 1)]) % 4294967296
		}

		printf "%x\n", hash
	}'
}

# True while an IntelliJ is running. It rewrites its options from memory on exit, so an
# edit made now would be undone (and a forgotten project put back) the moment it closes.
#
# Two shapes to catch. Up to 2024.1 the IDE is a JVM whose command line ends in
# com.intellij.idea.Main. From 2024.2 it is a native launcher that loads the JVM
# in-process, so that class name never reaches the process list at all and the launcher
# is only findable by its own name. Matching just the first left the guard dead on
# 2024.3, and a dead guard is worse than no guard: the clean reports success and the IDE
# writes every project back the moment it closes.
#
# pgrep -x goes on the process name rather than the command line, so a command that
# merely mentions the launcher's path cannot trip it. The grep can be tripped that way,
# and is left as it is regardless: a false positive only refuses the clean and says to
# close the IDE, while a false negative loses the work silently, so the two are not
# worth trading against each other.
#
# Matching escaped dots is what keeps the pattern from finding this very grep in the ps
# output.
_lfrWorktreeIdeaRunning() {
	pgrep -x idea >/dev/null 2>&1 && return 0

	ps -eo args | grep --quiet -- 'com\.intellij\.idea\.Main'
}

# Run the command "$@", one of the functions below that edit an IntelliJ options file,
# under one lock for all the IntelliJ settings of this user.
#
# Each of them reads the file, edits a copy, and writes the copy back. Two worktrees
# created at the same time did that together: the shorter text landed over the longer one
# and left its last 26 bytes after </application>. IntelliJ could not read
# trusted-paths.xml, and wrote a new file without the trusted projects.
#
# The lock lasts as long as the subshell, and nothing that these functions start outlives
# it. The output and the exit code are those of the command. If the lock stays taken, the
# file is left alone and this returns 1. A system without flock writes with no lock.
_lfrWorktreeIdeaLocked() {
	local config_root="${XDG_CONFIG_HOME:-${HOME}/.config}/JetBrains"

	# With no config folder there is no file to protect, and the lock must not create it.
	if [ ! -d "${config_root}" ] || ! command -v flock >/dev/null 2>&1; then
		"$@"

		return
	fi

	(
		flock -w "${LFR_IDEA_LOCK_WAIT:-60}" 9 || {
			echo "lfrTools: another lfrTools command still edits the IntelliJ settings; left them alone" >&2

			exit 1
		}

		"$@"
	) 9>"${config_root}/.lfr-idea.lock"
}

# Put the text of the file $1 in the IntelliJ options file $2, and delete $1. Returns 1,
# and leaves $2 as it was, if a step fails.
#
# The swap is one step. A write into the live file empties it first, so an IntelliJ that
# starts at that moment reads an empty list of recent projects, and saves that list when
# it closes. The copy is next to the live file, because mv is one step only inside one file
# system. Its name does not end in .xml, so IntelliJ does not read a copy that stayed.
_lfrWorktreeIdeaReplace() {
	local tmp="${1}" file
	local copy

	# A swap would replace a link with a file, so swap the target of the link.
	file="$(readlink -f "${2}")" &&
		copy="$(mktemp "${file}.lfrTools.XXXXXX")" || {
		rm -f "${tmp}"

		return 1
	}

	if cat "${tmp}" >"${copy}" && chmod --reference="${file}" "${copy}" && mv -f "${copy}" "${file}"; then
		rm -f "${tmp}"

		return 0
	fi

	rm -f "${copy}" "${tmp}"

	return 1
}

# Drop the map entry keyed by $2 from the IntelliJ options file $1, in both the shapes
# IntelliJ writes: a one-line self-closing entry (trusted-paths.xml) and a block ending
# at a </entry> indented like its opening tag (recentProjects.xml). Echoes the entry's
# projectWorkspaceId when it carries one, so the caller can delete that workspace file
# too. Returns 1 when the file has no such entry, so callers can skip in that case.
#
# The key is compared as a string instead of a pattern, since a project path holds regex
# metacharacters (liferay-portal-7.4.x).
_lfrWorktreeRemoveIdeaEntry() {
	local file="${1}" key="${2}"
	local id tmp

	[ -f "${file}" ] || return 1

	# IntelliJ writes these files without a trailing newline, which awk's print would add.
	# tail strips newlines, so output here means the last byte is not one.
	local trailing_newline=1
	if [ -n "$(tail -c 1 "${file}")" ]; then
		trailing_newline=0
	fi

	tmp="$(mktemp)" || return 1

	if ! id="$(awk -v key="${key}" -v out="${tmp}" '
		function trim(line) {
			sub(/^[[:space:]]+/, "", line)
			sub(/[[:space:]]+$/, "", line)

			return line
		}

		BEGIN {
			opening = "<entry key=\"" key "\">"
			self_closing = "<entry key=\"" key "\" "
		}

		skip {
			if (match($0, /projectWorkspaceId="[^"]*"/)) {
				id = substr($0, RSTART + 20, RLENGTH - 21)
			}

			if ($0 == indent "</entry>") {
				skip = 0
			}

			next
		}

		{
			line = trim($0)

			if (line == opening) {
				match($0, /^[[:space:]]*/)

				indent = substr($0, 1, RLENGTH)
				removed = 1
				skip = 1

				next
			}

			if (line ~ /\/>$/ && substr(line, 1, length(self_closing)) == self_closing) {
				removed = 1

				next
			}

			print >out
		}

		END {
			print id

			exit removed ? 0 : 1
		}
	' "${file}")"; then
		rm -f "${tmp}"

		return 1
	fi

	# Trim the copy, never the live file, as in _lfrWorktreeIdeaRecentProject below.
	if [ "${trailing_newline}" -eq 0 ]; then
		truncate -s -1 "${tmp}"
	fi

	_lfrWorktreeIdeaReplace "${tmp}" "${file}" || return 1

	printf '%s\n' "${id}"
}

# Drop the path $2 from the "file.chooser.recent.files" list in the IntelliJ options
# file $1 (other.xml), which is the Open File dialog's own history and is not covered by
# the Welcome screen entry. Returns 1 when the list holds no such path.
#
# That list is JSON inside an XML text node, so dropping its last element would leave
# the new last one carrying a trailing comma, and IntelliJ would then fail to parse the
# whole file and lose every setting in it. The block is therefore buffered and its
# commas written afresh, rather than filtered a line at a time.
_lfrWorktreeRemoveIdeaRecentFile() {
	local file="${1}" key="${2}"
	local tmp

	[ -f "${file}" ] || return 1

	local trailing_newline=1
	if [ -n "$(tail -c 1 "${file}")" ]; then
		trailing_newline=0
	fi

	tmp="$(mktemp)" || return 1

	if ! awk -v key="${key}" -v out="${tmp}" '
		function trim(line) {
			sub(/^[[:space:]]+/, "", line)
			sub(/[[:space:]]+$/, "", line)

			return line
		}

		BEGIN {
			target = "&quot;" key "&quot;"
		}

		!inlist {
			print >out

			if (trim($0) == "&quot;file.chooser.recent.files&quot;: [") {
				inlist = 1
			}

			next
		}

		trim($0) ~ /^\]/ {
			for (i = 1; i <= n; i++) {
				print buffer[i] (i < n ? "," : "") >out
			}

			inlist = 0
			n = 0

			print >out

			next
		}

		{
			line = $0

			sub(/,[[:space:]]*$/, "", line)

			if (trim(line) == target) {
				removed = 1

				next
			}

			buffer[++n] = line
		}

		END {
			exit removed ? 0 : 1
		}
	' "${file}"; then
		rm -f "${tmp}"

		return 1
	fi

	# Trim the copy, never the live file, as in _lfrWorktreeIdeaRecentProject below.
	if [ "${trailing_newline}" -eq 0 ]; then
		truncate -s -1 "${tmp}"
	fi

	_lfrWorktreeIdeaReplace "${tmp}" "${file}" || return 1
}

# Echo the name that the task-management plugin gives the state files of the project $1:
# the name of the project, with each character that is not a letter or a digit as an
# underscore. It is the one piece of state that neither the path nor the hash finds.
#
# The name of a portal/ checkout is that of its home folder (_lfrWorktreeIdeaName). The
# project can be gone, so read the name off the path and not from .idea/.name.
_lfrWorktreeIdeaTaskKey() {
	local dir="${1%/}"

	[ "${dir##*/}" = portal ] && dir="${dir%/*}"

	dir="${dir##*/}"

	printf '%s\n' "${dir//[^[:alnum:]]/_}"
}

# Make every IntelliJ forget the project at $1 and delete its caches. $2 is the calling
# command, used only to prefix the messages. Each IDE version keeps its own state, so
# this walks all of them.
_lfrWorktreeRemoveIdeaProject() {
	local dir="${1}" caller="${2}"
	local config_root="${XDG_CONFIG_HOME:-${HOME}/.config}/JetBrains"
	local cache_root="${XDG_CACHE_HOME:-${HOME}/.cache}/JetBrains"
	local -a keys=("${dir}")

	# A path under the home directory is stored through IntelliJ's $USER_HOME$ macro, so
	# look for that form too.
	case "${dir}" in
	"${HOME}"/*) keys+=("\$USER_HOME\$/${dir#"${HOME}"/}") ;;
	esac

	local slug
	slug="$(_lfrWorktreeIdeaTaskKey "${dir}")"

	local cache config_dir id key recent size
	for recent in "${config_root}"/*/options/recentProjects.xml; do
		[ -f "${recent}" ] || continue

		config_dir="${recent%/options/recentProjects.xml}"

		for key in "${keys[@]}"; do
			if id="$(_lfrWorktreeIdeaLocked _lfrWorktreeRemoveIdeaEntry "${recent}" "${key}")"; then
				echo "${caller}: ${config_dir##*/} forgot the project ${dir}" >&2

				# The workspace file holds the project's open editors, run configurations
				# and window layout, and is named by the id the entry carried.
				if [ -n "${id}" ]; then
					rm -f "${config_dir}/workspace/${id}.xml"
				fi
			fi

			# A moved or renamed project has no Welcome screen entry at its old path any
			# more, but its trusted path and its Open File history can still be there.
			if _lfrWorktreeIdeaLocked _lfrWorktreeRemoveIdeaEntry "${config_dir}/options/trusted-paths.xml" "${key}" >/dev/null; then
				echo "${caller}: ${config_dir##*/} forgot the trusted path ${dir}" >&2
			fi

			_lfrWorktreeIdeaLocked _lfrWorktreeRemoveIdeaRecentFile "${config_dir}/options/other.xml" "${key}"
		done

		rm -f "${config_dir}/tasks/${slug}.tasks.zip" "${config_dir}/tasks/${slug}.contexts.zip"
	done

	# Every per-project cache carries the hash in its own name, whatever directory it
	# sits in: projects, compiler, editor, fileHistory, conversion, frameworks/detection,
	# index/index-file-filters, index/dirty-file-queues, log/indexing-diagnostic,
	# Maven/Projects, semantic-search, testHistory, vcs-log, vcs-users, and whatever a
	# later IDE version adds. So match on the hash rather than listing the directories,
	# which is what used to leave index-file-filters behind, 3.5 MB a project and the
	# largest of them. -prune keeps the walk out of a cache already matched, so a file
	# inside one is never deleted on its own account.
	local hash
	hash="$(_lfrWorktreeIdeaHash "${dir}")"

	while IFS= read -r cache; do
		size="$(du -sh "${cache}" | cut -f1)"

		rm -rf "${cache}" && echo "${caller}: deleted the IntelliJ cache ${cache} (${size})" >&2
	done < <(find "${cache_root}" -maxdepth 6 -name "*${hash}*" -prune -print 2>/dev/null)
}

_lfrWorktreeIdeaTimerInstalled() {
	[ -f "${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user/lfr-idea-clean.timer" ]
}

# Echo what clears a gone project after IntelliJ closes: the timer, or you.
_lfrWorktreeIdeaCleanHint() {
	if _lfrWorktreeIdeaTimerInstalled; then
		echo "lfr-idea-clean.timer clears the gone projects within 20 minutes after you close it"
	else
		echo "run lfrWorktreeIdeaClean once you close it"
	fi
}

# Deal with a running IntelliJ before touching its state: offer to close it, and say
# what happens if it stays. $1 is the calling command, used to prefix the messages.
# Returns 0 when IntelliJ is not running any more and its state is safe to edit, 1 when
# it is still up and has to be left alone.
#
# Closing it is the useful answer rather than a courtesy. IntelliJ writes its options
# from memory on exit, so the only order that works is close, wait for it to be gone,
# then edit; an edit made first is undone the moment it closes. Waiting for the process
# to disappear is the whole barrier, since the write happens before the exit.
#
# SIGTERM, never SIGKILL: the IDE traps it and shuts down the way the menu item does,
# saving open files and flushing its state. A kill would lose exactly the state this is
# trying not to corrupt.
_lfrWorktreeIdeaCloseOrRefuse() {
	local caller="${1}"
	local pid waited
	local -a pids=()

	_lfrWorktreeIdeaRunning || return 0

	# No terminal to ask at (a script, a pipe), so fall back to the old refusal rather
	# than blocking on a prompt nobody can answer.
	if [ ! -t 0 ]; then
		echo "${caller}: IntelliJ is running; close it first, or it will write the projects back on exit" >&2

		return 1
	fi

	if ! _lfrConfirm "${caller}: IntelliJ is running and would write the projects back on exit. Close it now?"; then
		echo "${caller}: leaving IntelliJ alone; $(_lfrWorktreeIdeaCleanHint)" >&2

		return 1
	fi

	# The bracketed letter keeps the pattern from finding this very pgrep, the same
	# trick the detector uses with its escaped dots.
	mapfile -t pids < <({
		pgrep -x idea
		pgrep -f 'com\.intellij\.idea\.[M]ain'
	} | sort -u)

	if [ "${#pids[@]}" -eq 0 ]; then
		return 0
	fi

	echo "${caller}: asking IntelliJ to close (pid ${pids[*]})..." >&2

	for pid in "${pids[@]}"; do
		kill -TERM "${pid}" 2>/dev/null
	done

	waited=0
	while _lfrWorktreeIdeaRunning; do
		if [ "${waited}" -ge 60 ]; then
			echo "${caller}: IntelliJ is still up after 60s, most likely asking about unsaved work; $(_lfrWorktreeIdeaCleanHint)" >&2

			return 1
		fi

		sleep 1
		waited=$((waited + 1))
	done

	echo "${caller}: IntelliJ closed after ${waited}s" >&2
}

# Hold the caller until IntelliJ is closed, by asking you to close it yourself and then
# checking. A y is not taken on its word: the IDE takes a few seconds to flush and exit
# after its window goes, and an edit made in that gap is undone the same way, so a y
# while the process is still there asks again. An n stops the caller with nothing done.
_lfrWorktreeIdeaWaitClosed() {
	local caller="${1}"

	_lfrWorktreeIdeaRunning || return 0

	if [ ! -t 0 ]; then
		echo "${caller}: IntelliJ is running; close it first, or it will write the projects back on exit" >&2

		return 1
	fi

	while true; do
		if ! _lfrConfirm "${caller}: IntelliJ is running. Please close it before we start. Is it closed?"; then
			echo "${caller}: nothing done; close IntelliJ and run it again" >&2

			return 1
		fi

		if ! _lfrWorktreeIdeaRunning; then
			echo "${caller}: IntelliJ is closed" >&2

			return 0
		fi

		echo "${caller}: IntelliJ is still running" >&2
	done
}

# List the projects IntelliJ still offers whose directory is gone: the leftovers of a
# worktree removed by hand, by an older lfrWorktreeRemove, or while an IDE was open, and
# of any other project (a workspace, an example) deleted with a plain rm. Echoes one path
# per line.
#
# A missing directory alone is not enough to call a project a leftover. For a project that
# is not a portal/ checkout, its parent folder must exist and hold something. A drive that
# is not mounted leaves no parent, or an empty mount point.
#
# For a portal/ checkout, three things have to hold. It is in a folder that lfrWorktree makes
# (liferay-portal-<branch>), directly in LFR_WORKTREE_ROOT or in one of LFR_REPO_ROOTS
# (the source clones). That whole folder is gone. And its root is there, since with the Data drive unmounted every
# project on it is missing, and forgetting all of them over an unmounted drive is the
# one failure this command must not have.
#
# The paths come from the Welcome screen list (recentProjects.xml) and from the trusted
# paths (trusted-paths.xml). A move or a rename rewrites the Welcome screen entry, but
# the trusted path of the old folder stays, and IntelliJ keeps it with no end.
_lfrWorktreeIdeaOrphans() {
	local config_root="${XDG_CONFIG_HOME:-${HOME}/.config}/JetBrains"
	local -a roots=()
	local root

	for root in "${LFR_WORKTREE_ROOT:-${HOME}/liferay/repos}" "${LFR_REPO_ROOTS[@]}"; do
		[ -d "${root}" ] && roots+=("${root%/}")
	done

	local config_dir key
	for config_dir in "${config_root}"/*/options; do
		[ -d "${config_dir}" ] || continue

		while IFS= read -r key; do
			key="${key/\$USER_HOME\$/${HOME}}"

			# An empty parent can be the mount point of a drive that is not mounted.
			local match=""
			if [ "${key##*/}" != portal ] && [ -n "$(ls -A "${key%/*}/" 2>/dev/null)" ]; then
				match=1
			fi

			# A worktree counts as gone only when its whole home folder is gone.
			for root in "${roots[@]}"; do
				if [ "${key##*/}" = portal ] && [ "${key%/*/*}" = "${root}" ]; then
					case "${key%/*}" in
					*/liferay-portal-?*) [ -e "${key%/*}" ] || match=1 ;;
					esac
				fi

				[ -n "${match}" ] && break
			done

			[ -n "${match}" ] || continue
			[ -e "${key}" ] && continue

			printf '%s\n' "${key}"
		done < <(
			sed -nE 's/^[[:space:]]*<entry key="([^"]+)">$/\1/p' "${config_dir}/recentProjects.xml" 2>/dev/null
			sed -nE 's/^[[:space:]]*<entry key="([^"]+)" value="[^"]*" \/>$/\1/p' "${config_dir}/trusted-paths.xml" 2>/dev/null
		)
	done | sort -u
}

_lfrWorktreeIdeaCleanHelp() {
	cat <<-'EOF'
		lfrWorktreeIdeaClean - make IntelliJ forget projects that are gone.

		Usage:
		  lfrWorktreeIdeaClean      for every liferay-portal-<branch> project, or
		                            its portal/ checkout, in LFR_WORKTREE_ROOT or
		                            one of LFR_REPO_ROOTS whose directory no
		                            longer exists, and for every other project
		                            (a workspace, an example) that no longer
		                            exists in a folder that does, remove it from
		                            the Welcome screen and the trusted paths, and
		                            delete its index cache
		  lfrWorktreeIdeaCleanDry   list those projects (removes nothing)
		  lfrWorktreeIdeaClean --install
		                            run it each 10 minutes with the systemd user
		                            timer lfr-idea-clean.timer
		  lfrWorktreeIdeaClean --uninstall
		                            remove that timer
		  lfrWorktreeIdeaClean --timer
		                            what the timer runs: ask nothing, do nothing
		                            while IntelliJ runs, and clear only the
		                            projects that the run before also found gone.
		                            It also runs each lfrWorktreeIdeaInit that a
		                            running IntelliJ stopped, if the worktree
		                            still exists. A desktop notification tells
		                            you when it copies a project, when the
		                            project is ready, and if a run fails. The
		                            log is in
		                            journalctl --user -u lfr-idea-clean.service

		lfrWorktreeRemove already does this for the worktree it removes, so this is
		for leftovers: a worktree or another project removed by hand, or a worktree
		removed while IntelliJ was running (it rewrites its options on exit, so
		nothing is touched then).

		When IntelliJ is running it offers to close it and waits for it to go,
		since that is the only order that works. Decline and nothing is touched.
	EOF
}

lfrWorktreeIdeaCleanDry() {
	case "${1-}" in -h | --help) _lfrWorktreeIdeaCleanHelp; return 0 ;; esac

	local -a orphans=()
	mapfile -t orphans < <(_lfrWorktreeIdeaOrphans)

	if [ "${#orphans[@]}" -eq 0 ]; then
		echo "lfrWorktreeIdeaCleanDry: IntelliJ lists no project that is gone" >&2

		return 0
	fi

	local orphan
	for orphan in "${orphans[@]}"; do
		printf '%s\n' "${orphan}"
	done
}

# Write and start the systemd user timer that runs lfrWorktreeIdeaClean --timer. It does
# not share code with lfrWorktreeIdeaGradleStop --install, since that command goes away
# with the workaround it holds.
_lfrWorktreeIdeaCleanInstall() {
	local caller=lfrWorktreeIdeaClean
	local unit_dir="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
	local unit=lfr-idea-clean

	if [ ! -f "${_lfrToolsEntry-}" ]; then
		echo "${caller}: load lfrTools.sh first, so the timer knows where it is" >&2

		return 1
	fi

	mkdir -p "${unit_dir}" || return 1

	# lfrTools can be on a drive that is not mounted yet. That skips the run, and it is not
	# a failure. ExecStopPost and not a line in --timer, so that a run that cannot load
	# lfrTools also notifies. systemd reads $$ as one $.
	cat >"${unit_dir}/${unit}.service" <<-EOF
		[Unit]
		Description=Make a closed IntelliJ forget the projects that are gone

		[Service]
		Type=oneshot
		ExecCondition=/usr/bin/test -f "${_lfrToolsEntry}"
		ExecStart=/bin/bash -c 'source "${_lfrToolsEntry}" && lfrWorktreeIdeaClean --timer'
		ExecStopPost=/bin/sh -c 'case "\$\$SERVICE_RESULT" in success | exec-condition) ;; *) notify-send --urgency=critical "${unit}.timer failed" "See: journalctl --user -u ${unit}.service --since today" ;; esac'
	EOF

	cat >"${unit_dir}/${unit}.timer" <<-EOF
		[Unit]
		Description=Make a closed IntelliJ forget the projects that are gone, each 10 minutes

		[Timer]
		OnBootSec=10min
		OnUnitActiveSec=10min

		[Install]
		WantedBy=timers.target
	EOF

	systemctl --user daemon-reload && systemctl --user enable --now "${unit}.timer" || return 1

	echo "${caller}: installed and started ${unit}.timer (each 10 minutes)" >&2
}

_lfrWorktreeIdeaCleanUninstall() {
	local unit_dir="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
	local unit=lfr-idea-clean

	systemctl --user disable --now "${unit}.timer" 2>/dev/null
	rm -f "${unit_dir}/${unit}.service" "${unit_dir}/${unit}.timer"
	systemctl --user daemon-reload

	echo "lfrWorktreeIdeaClean: removed ${unit}.timer" >&2
}

# The projects that are gone now and were also gone at the previous call, one per line.
# lfrWorktreeRename moves the folder first and the IntelliJ state after it, so a timer
# that clears a project at first sight could delete the state that the rename must move.
_lfrWorktreeIdeaOrphansTwice() {
	local state_dir="${XDG_STATE_HOME:-${HOME}/.local/state}/lfrTools"
	local state="${state_dir}/idea-gone"
	local orphans

	mkdir -p "${state_dir}" || return 1

	orphans="$(_lfrWorktreeIdeaOrphans)"

	if [ -n "${orphans}" ] && [ -f "${state}" ]; then
		printf '%s\n' "${orphans}" | grep -xF -f "${state}"
	fi

	# An empty line in the state would match each project, so write no line for no project.
	printf '%s' "${orphans:+${orphans}$'\n'}" >"${state}"
}

# Keep an lfrWorktreeIdeaInit that a running IntelliJ stops, for the next run of the timer:
# the worktree $1, the source clone $2, and $3, which is --recent or empty. $4 is the
# calling command. $5 is the old folder of a renamed worktree, whose trust answer and
# task state must move before the clean deletes them. Returns 1 when the timer is not installed, since nothing would read the
# queue then.
_lfrWorktreeIdeaInitLater() {
	local caller="${4:-lfrWorktreeIdeaInit}"
	local state_dir="${XDG_STATE_HOME:-${HOME}/.local/state}/lfrTools"

	_lfrWorktreeIdeaTimerInstalled || return 1

	mkdir -p "${state_dir}" || return 1

	printf '%s\t%s\t%s\t%s\n' "${1}" "${2}" "${3-}" "${5-}" >>"${state_dir}/idea-init" || return 1

	echo "${caller}: IntelliJ is running, so lfr-idea-clean.timer sets up the project ${1} within 10 minutes after you close it" >&2
}

# Run the command "$@", one of the functions below that rewrite the queue, under one lock:
# the timer, a clean by hand, and a rename can come at the same time.
#
# An init that runs under it takes _lfrWorktreeIdeaLocked too, so this is a different lock.
_lfrWorktreeIdeaQueueLocked() {
	local state_dir="${XDG_STATE_HOME:-${HOME}/.local/state}/lfrTools"

	# No folder, so no queue.
	[ -d "${state_dir}" ] || return 0

	if ! command -v flock >/dev/null 2>&1; then
		"$@"

		return
	fi

	(
		flock -w "${LFR_IDEA_LOCK_WAIT:-60}" 8 || {
			echo "lfrTools: another lfrTools command still runs the kept lfrWorktreeIdeaInit commands" >&2

			exit 1
		}

		"$@"
	) 8>"${state_dir}/.idea-init.lock"
}

# Send a desktop notification, and echo its ID: $1 is the ID of the notification to
# replace, or empty, $2 the title, and $3 the text. It is critical, so that it stays on the
# screen. A notification that fails must not stop the init, so this returns 0.
_lfrWorktreeIdeaNotify() {
	notify-send --app-name=lfrTools --print-id ${1:+"--replace-id=${1}"} --urgency=critical "${2}" "${3}" 2>/dev/null

	return 0
}

# Give each kept init of the worktree $1 its new folder $2. Without this, the timer finds
# the old folder gone and drops the init.
_lfrWorktreeIdeaInitMoved() {
	local queue="${XDG_STATE_HOME:-${HOME}/.local/state}/lfrTools/idea-init"
	local file

	for file in "${queue}" "${queue}.run"; do
		[ -f "${file}" ] || continue

		dir="${1}" new_dir="${2}" awk '
			BEGIN {
				FS = OFS = "\t"
			}

			{
				for (i = 1; i <= 2; i++) {
					if ($i == ENVIRON["dir"]) {
						$i = ENVIRON["new_dir"]
					}
				}

				print
			}
		' "${file}" >"${file}.new" && mv "${file}.new" "${file}"
	done
}

# Run each lfrWorktreeIdeaInit that _lfrWorktreeIdeaInitLater kept, if its worktree still
# exists. A removed worktree can leave a folder with only .gradle/daemon in it, so the
# folder must also be the top of a git checkout.
#
# The queue moves aside first, so a line that another command adds during the run stays
# for the next one. An init that IntelliJ stops again puts its own line back.
#
# Returns 1 when the queue cannot be read, and 2 when it was read but an init failed. A
# failed init does not come back: the next run would fail in the same way.
_lfrWorktreeIdeaInitPending() {
	local notify="${1-}"
	local queue="${XDG_STATE_HOME:-${HOME}/.local/state}/lfrTools/idea-init"
	local dir line name notification old_dir recent rest src
	local rc=0

	# The lines of a run that was cut short, by a shutdown for example.
	if [ -f "${queue}.run" ]; then
		cat "${queue}.run" >>"${queue}" && rm -f "${queue}.run"
	fi

	[ -f "${queue}" ] || return 0

	mv "${queue}" "${queue}.run" || return 1

	# On descriptor 3, so that no command of the init reads the queue as its input.
	while IFS= read -r line <&3; do
		dir="${line%%$'\t'*}"
		rest="${line#*$'\t'}"
		src="${rest%%$'\t'*}"
		rest="${rest#*$'\t'}"
		recent="${rest%%$'\t'*}"
		old_dir=""

		case "${rest}" in
		*$'\t'*) old_dir="${rest#*$'\t'}" ;;
		esac

		# IntelliJ started, so keep the whole line, with the old folder in it.
		if _lfrWorktreeIdeaRunning; then
			printf '%s\n' "${line}" >>"${queue}"

			continue
		fi

		if [ "$(git -C "${dir}" rev-parse --show-toplevel 2>/dev/null)" != "${dir}" ]; then
			echo "lfrWorktreeIdeaInit: the worktree ${dir} is gone, so it gets no IntelliJ project" >&2

			continue
		fi

		if [ -n "${old_dir}" ]; then
			_lfrWorktreeIdeaLocked _lfrWorktreeIdeaTrustProject "${old_dir}" "${dir}" lfrWorktreeRename
			_lfrWorktreeIdeaMoveTaskState "${old_dir}" "${dir}" lfrWorktreeRename
		fi

		# You made the project by hand in the meantime, so only the entries can be missing.
		if [ -z "${recent}" ] && [ -f "${dir}/.idea/modules.xml" ]; then
			echo "lfrWorktreeIdeaInit: ${dir} already has an IntelliJ project; only adding it to the recent projects" >&2

			recent=--recent
		fi

		# The copy can take a minute, and an IntelliJ that opens the worktree before its end
		# reads a part of the project. The entry alone (--recent) is written at once.
		name=""

		if [ -n "${notify}" ] && [ -z "${recent}" ]; then
			name="${dir%/portal}"
			name="${name##*/}"
			notification="$(_lfrWorktreeIdeaNotify "" "Do not open ${name} in IntelliJ yet" "lfr-idea-clean.timer copies its project. This message changes when the project is ready.")"
		fi

		if lfrWorktreeIdeaInit "${dir}" "${src}" ${recent:+"${recent}"} </dev/null; then
			if [ -z "${name}" ]; then
				:
			elif [ -f "${dir}/.idea/modules.xml" ]; then
				_lfrWorktreeIdeaNotify "${notification}" "${name} is ready for IntelliJ" "If you already opened it, close the project and open it again." >/dev/null
			else
				# IntelliJ started after the check above, so the init went back to the queue.
				_lfrWorktreeIdeaNotify "${notification}" "${name} still waits for its IntelliJ project" "IntelliJ started. The timer copies the project after you close IntelliJ." >/dev/null
			fi
		else
			echo "lfrWorktreeIdeaInit: ${dir} did not get its IntelliJ project; fix the error above, then run lfrWorktreeIdeaInit ${dir}" >&2

			[ -z "${name}" ] || _lfrWorktreeIdeaNotify "${notification}" "${name} did not get its IntelliJ project" "See: journalctl --user -u lfr-idea-clean.service --since today" >/dev/null

			rc=2
		fi
	done 3< <(awk '!seen[$0]++' "${queue}.run")

	rm -f "${queue}.run"

	return "${rc}"
}

lfrWorktreeIdeaClean() {
	local -a orphans=()
	local rc=0

	case "${1-}" in
	-h | --help)
		_lfrWorktreeIdeaCleanHelp

		return 0
		;;
	--install)
		_lfrWorktreeIdeaCleanInstall

		return
		;;
	--uninstall)
		_lfrWorktreeIdeaCleanUninstall

		return 0
		;;
	--timer)
		mapfile -t orphans < <(_lfrWorktreeIdeaOrphansTwice)

		if _lfrWorktreeIdeaRunning; then
			return 0
		fi

		# If this fails, a rename can still wait for the state that the loop below deletes.
		_lfrWorktreeIdeaQueueLocked _lfrWorktreeIdeaInitPending --notify || rc="$?"
		[ "${rc}" != 1 ] || return 1
		;;
	"")
		_lfrWorktreeIdeaCloseOrRefuse lfrWorktreeIdeaClean || return 1

		# A rename that waits must move the state of its old folder before this deletes it.
		_lfrWorktreeIdeaQueueLocked _lfrWorktreeIdeaInitPending || rc="$?"
		[ "${rc}" != 1 ] || return 1

		mapfile -t orphans < <(_lfrWorktreeIdeaOrphans)
		;;
	*)
		echo "lfrWorktreeIdeaClean: unknown argument ${1}; see lfrWorktreeIdeaClean -h" >&2

		return 1
		;;
	esac

	if [ "${#orphans[@]}" -eq 0 ]; then
		[ "${1-}" = --timer ] || echo "lfrWorktreeIdeaClean: IntelliJ lists no project that is gone" >&2

		[ "${rc}" = 0 ]

		return
	fi

	local orphan
	for orphan in "${orphans[@]}"; do
		if _lfrWorktreeIdeaRunning; then
			echo "lfrWorktreeIdeaClean: IntelliJ started, so the other projects stay for the next run" >&2

			break
		fi

		_lfrWorktreeRemoveIdeaProject "${orphan}" lfrWorktreeIdeaClean
	done

	[ "${rc}" = 0 ]
}

# The Gradle daemons that an IntelliJ started with its own JetBrains Runtime. Echoes
# "<pid> <java> Gradle <version>" for each one.
#
# On start, IntelliJ (the liferay-intellij-plugin, probably) asks the Gradle Tooling API
# for the model of modules/settings.gradle. The Tooling API starts the daemon on the Java
# of the caller, which is the IDE's own jbr/, and the daemon then stays for its 3 hour
# idle timeout after the IDE closes. Only a java under an IntelliJ install's jbr/
# matches, so the daemons of a build (msopenjdk) and of Android Studio stay.
_lfrWorktreeIdeaGradleDaemons() {
	ps -eo pid=,args= | awk '
		/org\.gradle\.launcher\.daemon\.bootstrap\.GradleDaemon/ {
			if (tolower($2) ~ /\/idea[^\/]*\/jbr\/bin\/java$/ ||
				tolower($2) ~ /intellij[^\/]*\/jbr\/bin\/java$/) {
				print $1, $2, "Gradle", $NF
			}
		}'
}

_lfrWorktreeIdeaGradleStopHelp() {
	cat <<-'EOF'
		lfrWorktreeIdeaGradleStop - stop the Gradle daemons that a closed IntelliJ left.

		Usage:
		  lfrWorktreeIdeaGradleStop              if IntelliJ is not running, stop
		                                         (SIGTERM) each Gradle daemon that
		                                         runs on the jbr/ of an IntelliJ
		  lfrWorktreeIdeaGradleStop --dry        list those daemons (stops nothing)
		  lfrWorktreeIdeaGradleStop --install    run it each 10 minutes with the
		                                         systemd user timer
		                                         lfr-idea-gradle-stop.timer
		  lfrWorktreeIdeaGradleStop --uninstall  remove that timer

		IntelliJ starts a Gradle daemon on its own JetBrains Runtime when it reads
		the Gradle model of a worktree. The daemon stays for 3 hours after the IDE
		closes, with 512 MB. While IntelliJ runs, nothing is stopped. The daemons
		of a build (another Java) are never stopped.
	EOF
}

lfrWorktreeIdeaGradleStop() {
	local caller=lfrWorktreeIdeaGradleStop
	local unit_dir="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
	local unit=lfr-idea-gradle-stop

	case "${1-}" in
	-h | --help)
		_lfrWorktreeIdeaGradleStopHelp

		return 0
		;;
	--install)
		if [ ! -f "${_lfrToolsEntry-}" ]; then
			echo "${caller}: load lfrTools.sh first, so the timer knows where it is" >&2

			return 1
		fi

		mkdir -p "${unit_dir}" || return 1

		cat >"${unit_dir}/${unit}.service" <<-EOF
			[Unit]
			Description=Stop the Gradle daemons that a closed IntelliJ left

			[Service]
			Type=oneshot
			ExecStart=/bin/bash -c 'source "${_lfrToolsEntry}" && lfrWorktreeIdeaGradleStop'
		EOF

		cat >"${unit_dir}/${unit}.timer" <<-EOF
			[Unit]
			Description=Stop the Gradle daemons that a closed IntelliJ left, each 10 minutes

			[Timer]
			OnBootSec=10min
			OnUnitActiveSec=10min

			[Install]
			WantedBy=timers.target
		EOF

		systemctl --user daemon-reload && systemctl --user enable --now "${unit}.timer" || return 1

		echo "${caller}: installed and started ${unit}.timer (each 10 minutes)" >&2

		return 0
		;;
	--uninstall)
		systemctl --user disable --now "${unit}.timer" 2>/dev/null
		rm -f "${unit_dir}/${unit}.service" "${unit_dir}/${unit}.timer"
		systemctl --user daemon-reload

		echo "${caller}: removed ${unit}.timer" >&2

		return 0
		;;
	"" | --dry) ;;
	*)
		echo "${caller}: unknown argument ${1}; see ${caller} -h" >&2

		return 1
		;;
	esac

	local -a daemons=()
	mapfile -t daemons < <(_lfrWorktreeIdeaGradleDaemons)

	if [ "${#daemons[@]}" -eq 0 ]; then
		echo "${caller}: no Gradle daemon runs on the Java of IntelliJ" >&2

		return 0
	fi

	if [ "${1-}" = --dry ]; then
		printf '%s\n' "${daemons[@]}"

		return 0
	fi

	if _lfrWorktreeIdeaRunning; then
		echo "${caller}: IntelliJ is running, so its ${#daemons[@]} Gradle daemon(s) stay" >&2

		return 0
	fi

	local daemon pid
	for daemon in "${daemons[@]}"; do
		pid="${daemon%% *}"

		if kill -TERM "${pid}" 2>/dev/null; then
			echo "${caller}: stopped the Gradle daemon ${pid} of a closed IntelliJ" >&2
		else
			echo "${caller}: could not stop the Gradle daemon ${pid}" >&2
		fi
	done
}

# Every portal-ext.properties or portal-setup-wizard.properties under LFR_BUNDLES_DIRS
# whose jdbc.default.url names the database $1. The wizard file counts because it loads
# after portal-ext.properties and overrides it, and liferay-dxp/ is searched because a
# release bundle keeps its config one level down.
_lfrWorktreeDatabasePointers() {
	local db_name="${1}"
	local file root

	for root in "${LFR_BUNDLES_DIRS[@]}"; do
		[ -d "${root}" ] || continue

		for file in "${root}"/*/portal-ext.properties "${root}"/*/portal-setup-wizard.properties \
				"${root}"/*/liferay-dxp/portal-ext.properties "${root}"/*/liferay-dxp/portal-setup-wizard.properties \
				"${root}"/*/bundles/portal-ext.properties "${root}"/*/bundles/portal-setup-wizard.properties; do
			[ -f "${file}" ] || continue

			if sed -nE 's#^[[:space:]]*jdbc\.default\.url=jdbc:[a-z]+://[^/]+/([^?[:space:]]+).*#\1#p' "${file}" |
					grep -qxF -- "${db_name}"; then
				printf '%s\n' "${file}"
			fi
		done
	done
}

# Return 0 when git branch -d accepts the branch $1. Git checks the branch against its
# upstream when it has one, else against HEAD, so this checks the same reference.
_lfrWorktreeBranchMerged() {
	local reference

	reference="$(git rev-parse --verify --quiet "${1}@{upstream}")" || reference=HEAD

	git merge-base --is-ancestor "refs/heads/${1}" "${reference}"
}

# Drop a removed worktree's database, once nothing can still want it. $1-$4 are the host,
# port, user and password, read before the bundle and its portal-ext.properties went, and
# $5 the database. Leaves it and says why when its name is master-like, when any bundle
# config still points at it, or when anything is connected to it; the drop itself carries
# no FORCE, so a connection opened in between fails it rather than being cut.
_lfrWorktreeDropDatabase() {
	local host="${1}" port="${2}" user="${3}" password="${4}" db_name="${5}"
	local connections pointers size

	case "${db_name}" in
	portal-master* | lportal)
		echo "lfrWorktreeRemove: left the master-like ${db_name} database alone" >&2

		return 0
		;;
	esac

	if ! command -v psql >/dev/null 2>&1; then
		echo "lfrWorktreeRemove: psql not found; drop ${db_name} yourself with dropdb ${db_name}" >&2

		return 0
	fi

	if ! PGPASSWORD="${password}" _lfrStep "Check the database ${db_name}" psql -h "${host}" -p "${port}" -U "${user}" -tAc \
			"select 1 from pg_database where datname = '${db_name}'" 2>/dev/null |
			grep -q 1; then
		echo "lfrWorktreeRemove: there is no ${db_name} database to drop" >&2

		return 0
	fi

	pointers="$(_lfrWorktreeDatabasePointers "${db_name}")"

	if [ -n "${pointers}" ]; then
		echo "lfrWorktreeRemove: left the ${db_name} database alone, since other bundles still point at it:" >&2
		printf '%s\n' "${pointers}" | sed 's/^/  /' >&2

		return 0
	fi

	connections="$(PGPASSWORD="${password}" _lfrStep "Count the connections to ${db_name}" psql -h "${host}" -p "${port}" -U "${user}" -tAc \
		"select count(*) from pg_stat_activity where datname = '${db_name}'" 2>/dev/null)"

	if [ "${connections:-0}" != "0" ]; then
		echo "lfrWorktreeRemove: left the ${db_name} database alone, since ${connections} connections are open on it" >&2

		return 0
	fi

	size="$(PGPASSWORD="${password}" _lfrStep "Measure the database ${db_name}" psql -h "${host}" -p "${port}" -U "${user}" -tAc \
		"select pg_size_pretty(pg_database_size('${db_name}'))" 2>/dev/null)"

	if PGPASSWORD="${password}" _lfrStep "Drop the database ${db_name}" psql -h "${host}" -p "${port}" -U "${user}" -q -c \
			"drop database \"${db_name}\"" 2>/dev/null; then
		echo "lfrWorktreeRemove: dropped the ${db_name} database (${size:-unknown size})" >&2
	else
		echo "lfrWorktreeRemove: could not drop ${db_name}; drop it yourself with dropdb ${db_name}" >&2
	fi
}

# Undo an lfrWorktree: remove the worktree, delete its branch, delete the bundle dir that
# came with it and drop its database, and make IntelliJ forget the project. Deliberately
# conservative, since all of it is destructive: it refuses while that bundle's Tomcat
# runs, keeps the bundle when --keep-bundle asks for it and the database when
# --keep-database does, and drops the database only once nothing points at it.
#
# Usage:
#     lfrWorktreeRemove LPD-12345               # remove the worktree, branch, bundle
#     lfrWorktreeRemove LPD-12345 --force       # also when the worktree is dirty or
#                                               # the branch is unmerged
#     lfrWorktreeRemove LPD-12345 --keep-bundle # leave the bundle dir in place
#     lfrWorktreeRemove LPD-12345 --keep-database # leave the database in place
# The run logs of lfrWorktreeRemove, one folder for each worktree
# (LfrCommon/lfr-log.sh). The log keeps the head of the deleted branch.
_LFR_REPOS_LOG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/logs"

# The PIDs of the Gradle daemons of the checkout $1, one per line. gradlew sets
# gradle.user.home to <checkout>/.gradle, so the command line of each daemon of the
# checkout names that folder. The command lines are read from /proc, because a pgrep
# pattern that holds the path also matches the shell that runs it.
_lfrWorktreeGradleDaemonPids() {
	local dir="${1%/}" pid

	for pid in $(pgrep -f '[G]radleDaemon'); do
		tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null |
			command grep -qF -- "${dir}/.gradle/" && printf '%s\n' "${pid}"
	done
}

# Stop the Gradle daemons of the checkout $1 before it moves or goes; $2 names the
# caller in the messages. A daemon keeps its registry in <checkout>/.gradle/daemon and
# writes it again when it exits. If it exits after the folder moved or went, the old
# folder comes back with only .gradle/daemon in it. gradlew --stop returns about a second
# before the daemon exits, so this also waits, up to 15 seconds, for the processes to end.
# The daemons of other checkouts are not touched, since each one has its own
# gradle.user.home.
_lfrWorktreeStopGradleDaemons() {
	local dir="${1%/}" caller="${2}" i

	[ -x "${dir}/gradlew" ] && [ -d "${dir}/.gradle/daemon" ] || return 0

	if ! (cd "${dir}" && ./gradlew --stop --quiet) >/dev/null 2>&1; then
		echo "${caller}: could not stop the Gradle daemons of ${dir}; if ${dir} comes back with only .gradle/daemon, delete it" >&2

		return 0
	fi

	for i in $(seq 1 30); do
		if [ -z "$(_lfrWorktreeGradleDaemonPids "${dir}")" ]; then
			echo "${caller}: stopped the Gradle daemons of ${dir}" >&2

			return 0
		fi

		sleep 0.5
	done

	echo "${caller}: a Gradle daemon of ${dir} still runs; if ${dir} comes back with only .gradle/daemon, delete it" >&2
}

# Remove the home folder $1 of a nested worktree once its checkout and bundle are gone:
# the marker goes, then the folder, but only when nothing else is left in it. A kept
# bundle (--keep-bundle) or a file put there by hand keeps the folder and the marker,
# and says so. No-op for an empty $1, which is a checkout that is not a worktree.
_lfrWorktreeRemoveHome() {
	local home="${1-}"

	[ -n "${home}" ] && [ -d "${home}" ] || return 0

	local left name
	left="$(find "${home}" -mindepth 1 -maxdepth 1 ! -name "${LFR_WORKTREE_MARKER}" \
		! \( -type l -name 'liferay-binaries-cache-*' \) -printf '%f ' 2>/dev/null)"

	if [ -n "${left}" ]; then
		echo "lfrWorktreeRemove: kept ${home}, which still holds: ${left% }" >&2
		return 0
	fi

	# The cache links only point at the shared caches, so removing them removes no data.
	for name in "${LFR_BINARIES_CACHES[@]}"; do
		[ -L "${home}/${name}" ] && rm -f "${home:?}/${name}"
	done

	rm -f "${home:?}/${LFR_WORKTREE_MARKER}" && rmdir "${home}" &&
		echo "lfrWorktreeRemove: removed the worktree folder ${home}" >&2
}

lfrWorktreeRemove() {
	case "${1-}" in
	-h | --help)
		cat <<-'EOF'
			lfrWorktreeRemove - remove a worktree, its branch, and its bundle.

			Usage:
			  lfrWorktreeRemove <branch>                remove the worktree, delete
			                                            the branch, and delete the
			                                            bundle dir, built or not
			  lfrWorktreeRemove <branch> --force        also when the worktree has
			                                            changes or the branch is
			                                            unmerged
			  lfrWorktreeRemove <branch> --keep-bundle  leave the bundle dir in
			                                            place, and so its database
			  lfrWorktreeRemove <branch> --keep-database
			                                            leave the database in place

			The bundle goes with the worktree because it belongs to that checkout
			alone: with the worktree and the branch gone nothing can deploy into it
			again, and adopting a built bundle from another branch is a defect, not a
			saving. Pass --keep-bundle when the logs or the data are still wanted.

			Also makes IntelliJ forget the project: the Welcome screen entry, the
			trusted path, the Open File history, the task state, and every cache
			keyed by the project's path hash. When IntelliJ is running it offers
			to close it first, before anything is removed, since it would write
			the projects back on exit; decline and lfrWorktreeIdeaClean finishes
			that half later. Refuses while the bundle's Tomcat is running.

			With no --force, refuses an unmerged branch before it removes
			anything, so a rerun with --force still finds the worktree. A branch
			is merged when git branch -d accepts it: in its upstream if it has
			one, else in HEAD.

			Drops the bundle's database too, rather than leave it orphaned, but only
			when nothing can still want it: never a master-like name, never while any
			portal-ext.properties or portal-setup-wizard.properties under
			LFR_BUNDLES_DIRS points at it (a kept bundle does), and never while
			anything is connected to it. Otherwise it says why and leaves it. Run
			from inside any liferay-portal clone.

			Each run writes a log to
			LfrRepos/logs/<worktree>/<worktree>_worktree-remove_<time>.log, with
			the output, the exit code, and the head of each deleted branch, so
			git branch <branch> <commit> can bring it back. The logs are deleted
			after 30 days.
		EOF
		return 0
		;;
	esac
	if [ -z "${_LFR_LOG_RUN-}" ]; then
		_LFR_LOG_RUN=1 _lfrLogRun "${_LFR_REPOS_LOG_DIR}" worktree-remove lfrWorktreeRemove "$@"
		return
	fi

	local branch="${1}"

	if [ -z "${branch}" ]; then
		echo "usage: lfrWorktreeRemove <branch> [--force] [--keep-bundle] [--keep-database]" >&2
		return 1
	fi

	shift

	local force=""
	local keep_bundle=""
	local keep_database=""

	while [ "$#" -gt 0 ]; do
		case "${1}" in
		--force)
			force="--force"
			;;
		--keep-bundle)
			keep_bundle="--keep-bundle"
			;;
		--keep-database)
			keep_database="--keep-database"
			;;
		*)
			echo "lfrWorktreeRemove: unknown option ${1}" >&2
			echo "usage: lfrWorktreeRemove <branch> [--force] [--keep-bundle] [--keep-database]" >&2
			return 1
			;;
		esac

		shift
	done

	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrWorktreeRemove: not inside a git repo" >&2
		return 1
	fi

	# A master-like branch is never a disposable worktree; refuse before anything else.
	case "${branch}" in
	master* | */master)
		echo "lfrWorktreeRemove: refusing to remove the master-like branch ${branch}" >&2
		return 1
		;;
	esac

	if [ "${branch}" = "$(git rev-parse --abbrev-ref HEAD)" ]; then
		echo "lfrWorktreeRemove: ${branch} is checked out here; run this from another worktree" >&2
		return 1
	fi

	# Find the worktree by the branch it has checked out rather than by guessing the
	# path, so a worktree named by hand is still found.
	local dir
	dir="$(git worktree list --porcelain |
		awk -v branch="refs/heads/${branch}" '
			/^worktree /  { path = substr($0, 10) }
			$0 == "branch " branch { print path; exit }
		')"

	if [ -z "${dir}" ]; then
		echo "lfrWorktreeRemove: no worktree has ${branch} checked out" >&2
		return 1
	fi

	# Resolve the bundle while the worktree's properties still exist.
	local bundle_dir
	bundle_dir="$(cd "${dir}" && _lfrRepoBundleDir)" || bundle_dir=""

	# A nested worktree's home folder goes last, once the checkout and the bundle in it
	# are gone. Read off the marker now, since the checkout is about to go.
	local home=""
	home="$(_lfrWorktreeNestedHome "${dir}")" || home=""

	# And the database's connection with it, since deleting the bundle takes the file.
	local db="" db_host="" db_password="" db_port="" db_user=""
	if [ -f "${bundle_dir}/portal-ext.properties" ]; then
		db="$(sed -nE 's/^[[:space:]]*jdbc\.default\.url=//p' "${bundle_dir}/portal-ext.properties" | tail -n 1)"
		db="${db%%\?*}"
		db="${db##*/}"

		IFS=$'\t' read -r db_host db_port db_user db_password \
			< <(_lfrWorktreeConnection "${bundle_dir}/portal-ext.properties")
	fi

	# Extract each running catalina.base and compare, rather than grepping ps for the
	# bundle path: a pattern holding the path matches this very grep in the ps output.
	# The escaped dot is what keeps the extracting grep from matching itself too.
	local catalina_base
	while IFS= read -r catalina_base; do
		case "${catalina_base}" in
		"${bundle_dir}" | "${bundle_dir}"/*)
			echo "lfrWorktreeRemove: a Tomcat is running out of ${bundle_dir}; stop it first" >&2
			return 1
			;;
		esac
	done < <([ -n "${bundle_dir}" ] && ps -eo args |
		grep --only-matching -- "-Dcatalina\.base=[^ ]*" | sed "s/-Dcatalina.base=//")

	# Refuse an unmerged branch before anything is removed. The branch delete runs after
	# the worktree goes, so a refusal there left the bundle and the database behind, with
	# no worktree for a rerun with --force to find.
	if [ -z "${force}" ] && ! _lfrWorktreeBranchMerged "${branch}"; then
		echo "lfrWorktreeRemove: ${branch} is unmerged; rerun with --force to delete it anyway" >&2
		return 1
	fi

	# Asked here, before anything is removed, because the answer can be "no, let me close
	# it myself first", and being asked that once the worktree is already gone is no use.
	local idea_clear=""
	if _lfrWorktreeIdeaCloseOrRefuse lfrWorktreeRemove; then
		idea_clear=yes
	fi

	_lfrWorktreeStopGradleDaemons "${dir}" lfrWorktreeRemove

	if [ "${force}" = "--force" ]; then
		_lfrStep "Remove the worktree ${dir}" git worktree remove --force "${dir}" || return 1
		git branch -D "${branch}" || return 1
	else
		_lfrStep "Remove the worktree ${dir}" git worktree remove "${dir}" || {
			echo "lfrWorktreeRemove: worktree has changes; rerun with --force to discard them" >&2
			return 1
		}
		git branch -d "${branch}" || {
			echo "lfrWorktreeRemove: ${branch} is unmerged; rerun with --force to delete it anyway" >&2
			return 1
		}
	fi

	echo "lfrWorktreeRemove: removed worktree ${dir} and branch ${branch}" >&2

	if [ -n "${idea_clear}" ]; then
		_lfrWorktreeRemoveIdeaProject "${dir}" lfrWorktreeRemove
	else
		echo "lfrWorktreeRemove: IntelliJ still lists ${dir}; $(_lfrWorktreeIdeaCleanHint)" >&2
	fi

	# The bundle belongs to this worktree alone, so it goes with it. A built one is
	# derived output, not work product: with the checkout and the branch gone nothing
	# can deploy into it again, and adopting it from another branch is a defect rather
	# than a saving, so keeping it only leaks its gigabytes silently. --keep-bundle is
	# there for the logs or the data. The database goes too, once nothing points at it,
	# since an orphaned one is only the same leak in PostgreSQL.
	if [ -z "${bundle_dir}" ] || [ ! -d "${bundle_dir}" ]; then
		_lfrWorktreeRemoveHome "${home}"
		return 0
	fi

	local bundle_size
	bundle_size="$(_lfrStep "Measure the bundle ${bundle_dir}" du -sh "${bundle_dir}" 2>/dev/null | cut -f1)"

	if [ -n "${keep_bundle}" ]; then
		echo "lfrWorktreeRemove: kept ${bundle_dir} (${bundle_size:-unknown size}) as asked" >&2
	else
		_lfrStep "Delete the bundle ${bundle_dir}" rm -rf "${bundle_dir}" || return 1
		echo "lfrWorktreeRemove: deleted the bundle ${bundle_dir} (${bundle_size:-unknown size})" >&2
	fi

	_lfrWorktreeRemoveHome "${home}"

	if [ -z "${db}" ]; then
		return 0
	fi

	# A kept bundle still points at its database, wherever it lives, so the database
	# stays with it without relying on the pointer scan to find it.
	if [ -n "${keep_bundle}" ]; then
		echo "lfrWorktreeRemove: kept the ${db} database with its bundle" >&2
	elif [ -n "${keep_database}" ]; then
		echo "lfrWorktreeRemove: kept the ${db} database as asked" >&2
	elif [ -z "${db_host}" ]; then
		echo "lfrWorktreeRemove: ${db} is not on PostgreSQL; drop it yourself" >&2
	else
		_lfrWorktreeDropDatabase "${db_host}" "${db_port}" "${db_user}" "${db_password}" "${db}"
	fi
}

# Rename the bundle's database, so its name keeps saying which worktree it belongs to.
# $1 is the bundle's portal-ext.properties, which carries the connection and still names
# the old database, $2 the old name and $3 the new one. Returns 0 when the database was
# renamed, 2 when there was none to rename, and 1 when it could not be done, so the
# caller repoints jdbc.default.url on 0 and 2 and leaves it on the old name on 1.
#
# Soft-fails the way the creation above does, and for the same reason: a database this
# cannot reach is worth a line rather than a half-renamed worktree. PostgreSQL refuses to
# rename a database anything is connected to, which is the failure to expect here, so the
# message names that one.
_lfrWorktreeRenameDatabase() {
	local properties_file="${1}" old_db="${2}" new_db="${3}"
	local host password port user

	if ! IFS=$'\t' read -r host port user password < <(_lfrWorktreeConnection "${properties_file}"); then
		echo "lfrWorktreeRename: ${old_db} is not on PostgreSQL; rename it yourself" >&2

		return 1
	fi

	if ! command -v psql >/dev/null 2>&1; then
		echo "lfrWorktreeRename: psql not found; rename ${old_db} yourself" >&2

		return 1
	fi

	if ! PGPASSWORD="${password}" _lfrStep "Check the database ${old_db}" psql -h "${host}" -p "${port}" -U "${user}" -tAc \
			"select 1 from pg_database where datname = '${old_db}'" 2>/dev/null |
			grep -q 1; then
		echo "lfrWorktreeRename: there is no ${old_db} database to rename" >&2

		return 2
	fi

	if PGPASSWORD="${password}" _lfrStep "Rename the database ${old_db}" psql -h "${host}" -p "${port}" -U "${user}" -q -c \
			"alter database \"${old_db}\" rename to \"${new_db}\"" 2>/dev/null; then
		echo "lfrWorktreeRename: renamed the database ${old_db} to ${new_db}, data and all" >&2

		return 0
	fi

	echo "lfrWorktreeRename: could not rename ${old_db}, which PostgreSQL refuses while anything is connected to it; left the bundle on ${old_db}" >&2

	return 1
}

# True while some IntelliJ still offers the project at $1, in either spelling a path is
# stored under. It is what decides whether a rename has any IntelliJ work to do: a
# worktree no IDE ever opened has no welcome-screen entry to move, and writing one for it
# would put a project there that was never wanted.
_lfrWorktreeIdeaLists() {
	local dir="${1}"
	local config_root="${XDG_CONFIG_HOME:-${HOME}/.config}/JetBrains"
	local -a keys=("${dir}")

	case "${dir}" in
	"${HOME}"/*) keys+=("\$USER_HOME\$/${dir#"${HOME}"/}") ;;
	esac

	local key recent
	for recent in "${config_root}"/*/options/recentProjects.xml; do
		[ -f "${recent}" ] || continue

		for key in "${keys[@]}"; do
			grep -qF "<entry key=\"${key}\">" "${recent}" && return 0
		done
	done

	return 1
}

_lfrWorktreeRenameHelp() {
	cat <<-'EOF'
		lfrWorktreeRename - rename a worktree, its branch, its bundle and its database.

		Usage:
		  lfrWorktreeRename <new>            rename the worktree you are standing in
		  lfrWorktreeRename <old> <new>      rename the worktree that has <old> checked out
		  lfrWorktreeRename <old> <new> --keep-database   leave the database named as it is

		Everything lfrWorktree wires under one name is moved to another, so a branch
		that turns out to be the wrong ticket costs a rename instead of a removal and
		a fresh build: the branch, the worktree folder (liferay-portal-<new>,
		with the checkout and the bundle in it), the paths in the generated
		.gradle/gradle.properties every Gradle deploy reads, the database (portal-<new>, renamed with its
		data in it), and the project IntelliJ offers on its welcome screen. The build
		in the bundle is kept as it is, apart from osgi/state, which names the bundle's
		own absolute path everywhere and is deleted so the first boot rebuilds it.

		The old name is the worktree's own, read off its directory rather than off the
		branch, so a branch renamed by hand is brought back into line: give it the name
		the branch already has and the worktree, the bundle, the paths in the
		generated Gradle properties and the database move onto it, the branch
		itself staying put.

		It says what it is about to move and asks once before moving any of it, and
		refuses while a Tomcat runs out of that bundle, when another branch, the new
		directory or the new bundle directory already exists, and when every piece
		carries the name asked for already, which is the only nothing-to-do there is.

		The bundle and its database are left alone when the bundle is not this
		worktree's own: one shared by lfrShare, or one whose directory is named after
		neither the worktree nor the new name.

		IntelliJ only comes into it when it already lists the project, and then you get
		the same offer to close it lfrWorktreeRemove makes, since it writes its options
		back from memory on exit. Decline and the rename still happens, and the timer of
		lfrWorktreeIdeaClean --install finishes that half after you close IntelliJ.
		Without the timer, the two commands that finish it are printed.

		Never touched: the remote branch, which keeps the old name until you push the
		new one yourself, and the database when --keep-database says so.
	EOF
}

# Rename what an lfrWorktree created, rather than removing it and building a fresh one:
# the branch, the worktree, the bundle, the database, and IntelliJ's project. All of it
# is a move, so nothing that took ten minutes to build is paid for twice.
#
# Usage:
#     lfrWorktreeRename LPD-54321                  # rename the worktree you are in
#     lfrWorktreeRename LPD-12345 LPD-54321        # rename that worktree
#     lfrWorktreeRename LPD-12345 LPD-54321 --keep-database
lfrWorktreeRename() {
	case "${1-}" in -h | --help) _lfrWorktreeRenameHelp; return 0 ;; esac

	local keep_database=""
	local -a names=()

	while [ "$#" -gt 0 ]; do
		case "${1}" in
		--keep-database)
			keep_database="--keep-database"
			;;
		-*)
			echo "lfrWorktreeRename: unknown option ${1}" >&2
			echo "usage: lfrWorktreeRename [<old-branch>] <new-branch> [--keep-database]" >&2

			return 1
			;;
		*)
			names+=("${1}")
			;;
		esac

		shift
	done

	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrWorktreeRename: not inside a git repo" >&2

		return 1
	fi

	local new_branch="" old_branch=""

	case "${#names[@]}" in
	1)
		new_branch="${names[0]}"

		# The branch in hand, which is the whole point of the one-argument form: you find
		# out it is another ticket while standing in its worktree.
		old_branch="$(git rev-parse --abbrev-ref HEAD)" || return 1
		;;
	2)
		old_branch="${names[0]}"
		new_branch="${names[1]}"
		;;
	*)
		echo "usage: lfrWorktreeRename [<old-branch>] <new-branch> [--keep-database]" >&2

		return 1
		;;
	esac

	# A master-like branch is nobody's ticket, and a detached HEAD has no name to move.
	case "${old_branch}" in
	master* | */master)
		echo "lfrWorktreeRename: refusing to rename the master-like branch ${old_branch}" >&2

		return 1
		;;
	HEAD)
		echo "lfrWorktreeRename: HEAD is detached here; name the branch to rename" >&2

		return 1
		;;
	esac

	# Asked of git rather than guessed at, and asked here rather than found out by the
	# branch rename, which runs once the directories have already moved.
	if ! git check-ref-format "refs/heads/${new_branch}"; then
		echo "lfrWorktreeRename: ${new_branch} is not a name git will take for a branch" >&2

		return 1
	fi

	# Its own name is not a collision. A branch renamed by hand leaves the worktree, the
	# bundle and the database on the old ticket, and moving those onto it is the repair
	# this command is for, with the branch itself left where it already is.
	if [ "${old_branch}" != "${new_branch}" ] &&
		git show-ref --verify --quiet "refs/heads/${new_branch}"; then
		echo "lfrWorktreeRename: branch ${new_branch} already exists" >&2

		return 1
	fi

	# Found by the branch it has checked out rather than by its path, the way
	# lfrWorktreeRemove finds it. A worktree named by hand is found too, and comes out of
	# this named liferay-portal-<new>, which is the name lfrWorktree gives one and the
	# only name lfrWorktreeIdeaClean recognizes later.
	local dir
	dir="$(git worktree list --porcelain |
		awk -v branch="refs/heads/${old_branch}" '
			/^worktree /  { path = substr($0, 10) }
			$0 == "branch " branch { print path; exit }
		')"

	if [ -z "${dir}" ]; then
		echo "lfrWorktreeRename: no worktree has ${old_branch} checked out" >&2

		return 1
	fi

	# The first entry git lists is the main working tree, which is the clone itself: git
	# cannot move it, and its name is not a branch's to take.
	local main_root
	main_root="$(git worktree list --porcelain |
		awk '/^worktree / { print substr($0, 10); exit }')"

	if [ "${dir}" = "${main_root}" ]; then
		echo "lfrWorktreeRename: ${dir} is the clone itself, not a worktree of it" >&2

		return 1
	fi

	local new_suffix="${new_branch//\//-}"

	# The old name is read off the worktree directory rather than off the branch, because
	# the two disagree exactly when this is worth running: the directory, the bundle and
	# the database are named after whatever the worktree was created as, which a branch
	# renamed by hand leaves behind. A directory named by hand has no such name to read,
	# so there the branch is still it.
	#
	# A worktree (its marker next to the checkout) is named by its home folder, and
	# renamed as one: the home folder moves with the checkout and the bundle in it.
	local home new_home

	if ! home="$(_lfrWorktreeNestedHome "${dir}")"; then
		echo "lfrWorktreeRename: ${dir} is not a worktree that lfrWorktree made (no ${LFR_WORKTREE_MARKER} next to it)" >&2

		return 1
	fi

	local new_dir
	new_home="${home%/*}/liferay-portal-${new_suffix}"
	new_dir="${new_home}/portal"

	if [ "${new_home}" != "${home}" ] && [ -e "${new_home}" ]; then
		echo "lfrWorktreeRename: ${new_home} already exists" >&2

		return 1
	fi

	if [ "${new_dir}" != "${dir}" ] && [ -e "${new_dir}" ]; then
		echo "lfrWorktreeRename: ${new_dir} already exists" >&2

		return 1
	fi

	# Resolved while the worktree still stands where its properties say it does.
	local bundle_dir
	bundle_dir="$(cd "${dir}" && _lfrRepoBundleDir)" || bundle_dir=""

	# A bundle only moves when it is this worktree's own. One lfrShare pointed it at is
	# somebody else's, and one whose name does not follow the old branch was chosen by
	# hand, so renaming either would take a bundle this worktree does not own with it.
	local new_bundle_dir=""

	if [ -n "${bundle_dir}" ] && [ -d "${bundle_dir}" ]; then
		if [ -f "${dir}/app.server.${USER}.lfrshare-bak.properties" ]; then
			echo "lfrWorktreeRename: ${bundle_dir} is shared with this worktree by lfrShare; leaving the bundle alone" >&2
		elif [ "$(cd "${bundle_dir}" && pwd -P)" = "$(cd "${home}" && pwd -P)/bundles" ]; then
			# The bundle of a worktree is the bundles/ folder of its home, and it moves
			# with the home folder; any other bundle is not this worktree's own.
			new_bundle_dir="${new_home}/bundles"
		else
			echo "lfrWorktreeRename: ${bundle_dir} is not the bundles folder of ${home}; leaving the bundle alone" >&2
		fi
	fi

	# Read even when --keep-database says it stays, so the plan below names the database
	# being kept rather than reporting none.
	local db="" new_db=""

	if [ -n "${new_bundle_dir}" ]; then
		db="$(_lfrWorktreeBundleDatabase "${bundle_dir}/portal-ext.properties")"

		if [ -z "${keep_database}" ]; then
			# Lowercased, the way the creation names one.
			new_db="portal-${new_suffix,,}"
		fi
	fi

	# Refused here rather than on the branch alone, since a branch that already carries
	# the name is not a worktree that does. Only once every piece carries it is there
	# nothing left to move.
	if [ "${old_branch}" = "${new_branch}" ] && [ "${new_dir}" = "${dir}" ] &&
		{ [ -z "${new_bundle_dir}" ] || [ "${new_bundle_dir}" = "${bundle_dir}" ]; } &&
		{ [ -z "${new_db}" ] || [ "${new_db}" = "${db}" ]; }; then
		echo "lfrWorktreeRename: ${new_branch} is already its name, and its worktree, bundle and database carry it too" >&2

		return 1
	fi

	# Extract each running catalina.base and compare, rather than grepping ps for the
	# bundle path: a pattern holding the path matches this very grep in the ps output.
	# The escaped dot is what keeps the extracting grep from matching itself too.
	local catalina_base
	while IFS= read -r catalina_base; do
		case "${catalina_base}" in
		"${bundle_dir}" | "${bundle_dir}"/*)
			echo "lfrWorktreeRename: a Tomcat is running out of ${bundle_dir}; stop it first" >&2

			return 1
			;;
		esac
	done < <([ -n "${bundle_dir}" ] && ps -eo args |
		grep --only-matching -- "-Dcatalina\.base=[^ ]*" | sed "s/-Dcatalina.base=//")

	local bundle_move="kept where it is" db_move="kept as it is" dir_move="kept where it is"

	if [ "${new_dir}" != "${dir}" ]; then
		dir_move="${new_dir}"
	fi

	if [ -n "${new_bundle_dir}" ] && [ "${new_bundle_dir}" != "${bundle_dir}" ]; then
		bundle_move="${new_bundle_dir}"
	fi

	if [ -n "${new_db}" ] && [ "${new_db}" != "${db}" ]; then
		db_move="${new_db}"
	fi

	if [ "${old_branch}" = "${new_branch}" ]; then
		echo "lfrWorktreeRename: ${new_branch} is the branch already; moving the rest onto it" >&2
	else
		echo "lfrWorktreeRename: ${old_branch} -> ${new_branch}" >&2
	fi

	echo "  Worktree : ${dir} -> ${dir_move}" >&2
	echo "  Bundle   : ${bundle_dir:-none} -> ${bundle_move}" >&2
	echo "  Database : ${db:-none} -> ${db_move}" >&2

	# Four moves in four places, so the plan above is put to you before any of them
	# happens. A run with no terminal goes ahead, since there is nobody to ask.
	if [ -t 0 ] && ! _lfrConfirm "lfrWorktreeRename: rename all of that?"; then
		echo "lfrWorktreeRename: nothing was renamed" >&2

		return 1
	fi

	# Asked before anything moves, the way lfrWorktreeRemove asks, because the answer can
	# be "let me close it myself first" and being asked that once the directory has moved
	# out from under the IDE is no use.
	local idea_clear="" idea_listed=""

	if [ "${new_dir}" != "${dir}" ] && _lfrWorktreeIdeaLists "${dir}"; then
		idea_listed=yes

		if _lfrWorktreeIdeaCloseOrRefuse lfrWorktreeRename; then
			idea_clear=yes
		fi
	fi

	if [ "${new_dir}" != "${dir}" ]; then
		_lfrWorktreeStopGradleDaemons "${dir}" lfrWorktreeRename
	fi

	if [ "${new_dir}" != "${dir}" ]; then
		# The home folder moves as one, the checkout and the bundle with it, and git is
		# told where its worktree went. Both its links name the old path until then.
		if ! mv "${home}" "${new_home}"; then
			echo "lfrWorktreeRename: could not move ${home}; nothing was renamed" >&2

			return 1
		fi

		if ! git -C "${main_root}" worktree repair "${new_dir}"; then
			echo "lfrWorktreeRename: moved ${home} to ${new_home}, but git still names the old path; run git worktree repair ${new_dir}" >&2

			return 1
		fi

		echo "lfrWorktreeRename: moved the worktree folder to ${new_home}" >&2

		case "${PWD}/" in
		"${dir}"/*) cd "${new_dir}" || return 1 ;;
		"${home}"/*) cd "${new_home}" || return 1 ;;
		esac
	fi

	if [ "${old_branch}" != "${new_branch}" ]; then
		# Through the clone, since the shell may be standing in the directory that just
		# moved and git would have nothing to resolve from there.
		if ! git -C "${main_root}" branch -m "${old_branch}" "${new_branch}"; then
			echo "lfrWorktreeRename: the worktree moved but its branch is still ${old_branch}; rename it with git branch -m" >&2

			return 1
		fi

		echo "lfrWorktreeRename: renamed the branch to ${new_branch}" >&2
	fi

	if [ -n "${new_bundle_dir}" ] && [ "${new_bundle_dir}" != "${bundle_dir}" ]; then
		# The bundle moved with its home folder already, and its per-user path
		# (${project.dir}/../bundles) names no folder of its own, so it needs no repoint.

		# setenv.sh is the one file in a built bundle whose absolute paths can be
		# rewritten: the build writes the JaCoCo agent's jar and its destfile into it, one
		# under the bundle and one under the worktree, so both spellings move with the
		# rename. The rest of them are in osgi/state, which goes below.
		local setenv
		for setenv in "${new_bundle_dir}"/tomcat-*/bin/setenv.sh; do
			[ -f "${setenv}" ] || continue

			grep -qF "${bundle_dir}" "${setenv}" || grep -qF "${dir}" "${setenv}" || continue

			sed -i -e "s#${bundle_dir//./\\.}#${new_bundle_dir}#g" \
				-e "s#${dir//./\\.}#${new_dir}#g" "${setenv}" || return 1

			echo "lfrWorktreeRename: repointed the paths in ${setenv}" >&2
		done

		# The one part of a built bundle that cannot be repointed. osgi/state records the
		# absolute location of every module the framework resolved, and the Elasticsearch
		# sidecar's persisted process config with it, whose --module-path, -javaagent and
		# java.io.tmpdir all name the old directory; that one is a serialized Java object
		# rather than text, so there is nothing to sed. It is a cache the framework
		# rebuilds, so it goes instead, at the cost of a slower first boot. Measured on a
		# built bundle: 1.2G of it, holding 180 paths to the directory that just moved.
		local state_dir="${new_bundle_dir}/osgi/state"

		if [ -d "${state_dir}" ]; then
			local state_size
			state_size="$(_lfrStep "Measure the OSGi state" du -sh "${state_dir}" | cut -f1)"

			_lfrStep "Delete the OSGi state" rm -rf "${state_dir}" &&
				echo "lfrWorktreeRename: deleted the OSGi state ${state_dir} (${state_size}), which named the old bundle; the first boot rebuilds it" >&2
		fi
	fi

	# .gradle/gradle.properties is the generated config every Gradle deploy reads, written
	# by ant's update-gradle-properties target with every path expanded absolute:
	# liferay.home, the app.server.*.dir for all four containers, and the JaCoCo agent's
	# jar and destfile. Nothing regenerates it on its own, since Gradle only reads it, so
	# a rename that leaves it behind sends the next deploy into the old bundle path, where
	# it recreates the directory that just moved and drops the jars there instead of into
	# the bundle this worktree now owns, and the deploy still exits 0. Measured on a
	# renamed worktree: 60 spellings of the worktree directory and 54 of the bundle, every
	# one of them built on the worktree's own path, which is why both rewrites are needed.
	local gradle_properties="${new_dir}/.gradle/gradle.properties"

	if [ -f "${gradle_properties}" ] && [ "${new_dir}" != "${dir}" ]; then
		# Every path of a worktree is under its home folder: the checkout, the
		# bundle as the copy wrote it, and the bundle as ant wrote it (portal/../bundles).
		sed -i -E "s#${home//./\\.}/#${new_home}/#g" "${gradle_properties}" || return 1

		echo "lfrWorktreeRename: repointed the generated Gradle config ${gradle_properties}" >&2
	fi

	if [ -n "${db}" ] && [ -n "${new_db}" ] && [ "${db}" != "${new_db}" ]; then
		local rc=0

		_lfrWorktreeRenameDatabase "${new_bundle_dir}/portal-ext.properties" "${db}" "${new_db}" ||
			rc="$?"

		if [ "${rc}" != 1 ]; then
			sed -i -E "s#^([[:space:]]*jdbc\.default\.url=jdbc:[a-z]+://[^/]+/)[^?[:space:]]+#\1${new_db}#" \
				"${new_bundle_dir}/portal-ext.properties" || return 1

			echo "lfrWorktreeRename: pointed the bundle at ${new_db}" >&2
		fi

		# Nothing to rename, so the bundle now names a database that has to be brought
		# into being, exactly as a fresh worktree's is.
		if [ "${rc}" = 2 ]; then
			_lfrWorktreeCreateDatabase "${new_bundle_dir}/portal-ext.properties" "${new_db}" \
				lfrWorktreeRename
		fi
	fi

	if [ -n "${new_home}" ]; then
		_lfrWorktreeMarkerSet "${new_home}" branch "${new_branch}"

		if [ -f "${new_home}/bundles/portal-ext.properties" ]; then
			_lfrWorktreeMarkerSet "${new_home}" database \
				"$(_lfrWorktreeBundleDatabase "${new_home}/bundles/portal-ext.properties")"
		fi
	fi

	_lfrWorktreeIdeaName "${new_dir}"

	if [ "${new_dir}" != "${dir}" ]; then
		_lfrWorktreeIdeaQueueLocked _lfrWorktreeIdeaInitMoved "${dir}" "${new_dir}"
	fi

	if [ -n "${idea_clear}" ]; then
		_lfrWorktreeIdeaLocked _lfrWorktreeIdeaTrustProject "${dir}" "${new_dir}" lfrWorktreeRename
		_lfrWorktreeIdeaMoveTaskState "${dir}" "${new_dir}" lfrWorktreeRename
		_lfrWorktreeRemoveIdeaProject "${dir}" lfrWorktreeRename
		_lfrWorktreeIdeaLocked _lfrWorktreeIdeaRecentProject "${new_dir}" lfrWorktreeRename
	elif [ -n "${idea_listed}" ]; then
		_lfrWorktreeIdeaInitLater "${new_dir}" \
			"${LFR_IDEA_TEMPLATE:-${LFR_WORKTREE_ROOT:-${HOME}/liferay/repos}/liferay-portal}" \
			--recent lfrWorktreeRename "${dir}" ||
			echo "lfrWorktreeRename: IntelliJ still lists ${dir}; once it is closed run lfrWorktreeIdeaClean, then lfrWorktreeIdeaInit ${new_branch} --recent" >&2
	fi

	# The remote is left alone: pushing the new name, and deleting the old one, are not
	# moves this command can take back for you.
	local upstream
	upstream="$(git -C "${new_dir}" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)"

	if [ -n "${upstream}" ] && [ "${old_branch}" != "${new_branch}" ]; then
		echo "lfrWorktreeRename: ${new_branch} still tracks ${upstream}; push it under its new name yourself" >&2
	fi
}

# Make a worktree that holds the head of a pull, so you can review it or work on
# it. It fetches the head straight from the fork of the pull, so no remote is
# needed, checks the SHA, and then runs lfrWorktree from the source clone of that
# repo. lfrPullsTriage and the worktree-create skill use it.
lfrWorktreePull() {
	case "${1-}" in
	"" | -h | --help)
		cat <<-'EOF'
			lfrWorktreePull - make a worktree with the branch of a pull.

			Usage:
			  lfrWorktreePull <pull> [lfrWorktree options]

			<pull> is one of these:
			  https://github.com/<owner>/<repo>/pull/<number>   a pull link
			  <owner>/<repo>#<number>
			  <number>   a pull of your team fork (LFR_PULLS_TEAM)

			Steps:
			  1. Read the head branch and the head SHA of the pull.
			  2. Fetch pull/<number>/head into a local branch with the name of the
			     head branch. If a local branch of that name holds other commits,
			     the branch is <head>-pull-<number>.
			  3. Stop if the fetched commit is not the head SHA.
			  4. Run lfrWorktree <branch> from the source clone of the repo (the
			     clone in LFR_WORKTREE_SOURCES with the same name as the repo, else
			     the first one). You are moved into the new worktree.

			If the worktree is there already, it only moves you into it.
			The options (--copy-bundle=<clone>, --no-copy-bundle) go to lfrWorktree.
		EOF
		[ -n "${1-}" ]
		return
		;;
	esac

	local pull="${1}" repo number
	shift

	case "${pull}" in
	https://github.com/*/pull/*)
		repo="${pull#https://github.com/}"
		number="${repo#*/pull/}"
		number="${number%%[/#?]*}"
		repo="${repo%%/pull/*}"
		;;
	*/*\#*)
		repo="${pull%%#*}"
		number="${pull#*#}"
		;;
	*)
		repo="${LFR_PULLS_TEAM:-${LFR_GIT_FORK_ORG:-}}/${LFR_PULLS_FORK_REPO:-liferay-portal}"
		number="${pull#\#}"
		;;
	esac

	if [[ ! "${number}" =~ ^[0-9]+$ ]] || [[ ! "${repo}" =~ ^[^/]+/[^/]+$ ]]; then
		echo "lfrWorktreePull: cannot read a pull from '${pull}'" >&2
		return 1
	fi

	local clone="" source

	for source in "${LFR_WORKTREE_SOURCES[@]}"; do
		if [ "$(_lfrRepoDisplayName "${source}")" = "${repo#*/}" ]; then
			clone="${source}"
			break
		fi
	done

	clone="${clone:-${LFR_WORKTREE_SOURCES[0]:-}}"

	if [ -z "${clone}" ]; then
		echo "lfrWorktreePull: LFR_WORKTREE_SOURCES is empty" >&2
		return 1
	fi

	local head sha branch dir
	IFS=$'\t' read -r head sha < <(_lfrStep "Read ${repo}#${number}" gh pr view "${number}" --repo "${repo}" \
		--json headRefName,headRefOid --jq '[.headRefName, .headRefOid] | @tsv' 2>/dev/null)

	if [ -z "${sha}" ]; then
		echo "lfrWorktreePull: cannot read the head of ${repo}#${number}" >&2
		return 1
	fi

	branch="${head}"

	if git -C "${clone}" show-ref --verify --quiet "refs/heads/${branch}" &&
		[ "$(git -C "${clone}" rev-parse "${branch}")" != "${sha}" ]; then
		branch="${head}-pull-${number}"
	fi

	dir="$(_lfrWorktreeDir "${branch}")" || return 1

	if [ -e "${dir}" ]; then
		echo "lfrWorktreePull: ${repo}#${number} already has a worktree: ${dir}" >&2
		cd "${dir}" || return 1
		return 0
	fi

	echo "lfrWorktreePull: fetching ${repo}#${number} into the branch ${branch}..." >&2
	git -C "${clone}" fetch --no-tags "git@github.com:${repo}.git" \
		"+pull/${number}/head:refs/heads/${branch}" || return 1

	if [ "$(git -C "${clone}" rev-parse "${branch}")" != "${sha}" ]; then
		echo "lfrWorktreePull: the fetched head of ${repo}#${number} is not ${sha}" >&2
		return 1
	fi

	local back="${PWD}"
	cd "${clone}" || return 1
	lfrWorktree "${branch}" "$@" || { cd "${back}" || :; return 1; }
}

# Short aliases.
lfrw() { lfrWorktree "$@"; }
lfrwn() { lfrWorktreeRename "$@"; }
lfrwr() { lfrWorktreeRemove "$@"; }
lfrwcb() { lfrWorktreeCopyBundle "$@"; }
lfrwp() { lfrWorktreePull "$@"; }

# Write the source project's run configurations into $2/.idea/runConfigurations, one
# file each. That is IntelliJ's shared form, the one meant to travel with a project, so
# the configurations show up in the picker without anything being written into the
# workspace.xml the IDE owns and rewrites from memory.
#
# Three kinds are left out because they would not travel. A template (default="true")
# and a throwaway the IDE minted from a green arrow (temporary="true") are not
# configurations anyone chose. And a type starting with # is an application-server
# factory, Tomcat among them, whose APPLICATION_SERVER_NAME points at a server
# registered against the source clone's own bundle, so it would start the wrong one.
_lfrWorktreeIdeaRunConfigurations() {
	local src="${1}" dir="${2}"
	local out="${dir}/.idea/runConfigurations"
	local workspace="${src}/.idea/workspace.xml"
	local written

	[ -f "${workspace}" ] || return 0

	mkdir -p "${out}" || return 1

	written="$(awk -v out="${out}" '
		function trim(line) {
			sub(/^[[:space:]]+/, "", line)
			sub(/[[:space:]]+$/, "", line)

			return line
		}

		function emit(   file, slug) {
			if (keep) {
				slug = name

				gsub(/[^[:alnum:]]/, "_", slug)

				file = out "/" slug ".xml"

				printf "%s", header block footer >file

				close(file)

				if (!(slug in written)) {
					written[slug] = 1
					count++
				}
			}

			block = ""
		}

		BEGIN {
			header = "<component name=\"ProjectRunConfigurationManager\">\n"
			footer = "</component>\n"
		}

		# A <configuration> element does not belong to the run configurations alone: the
		# debugger writes its watch groups as one too. Only the RunManager component
		# holds the ones this is after.
		!inrunmanager {
			if ($0 ~ /<component name="RunManager"/) {
				match($0, /^[[:space:]]*/)

				component_close = substr($0, 1, RLENGTH) "</component>"
				inrunmanager = 1
			}

			next
		}

		$0 == component_close {
			inrunmanager = 0

			next
		}

		!block {
			if (trim($0) !~ /^<configuration[ >]/) {
				next
			}

			match($0, /^[[:space:]]*/)

			indent = substr($0, 1, RLENGTH)
			close_tag = indent "</configuration>"
			block = $0 "\n"
			keep = 1
			name = ""

			if ($0 ~ /default="true"/ || $0 ~ /temporary="true"/ || $0 ~ /type="#/) {
				keep = 0
			}

			if (match($0, /name="[^"]*"/)) {
				name = substr($0, RSTART + 6, RLENGTH - 7)
			}

			if (name == "") {
				keep = 0
			}

			if (trim($0) ~ /\/>$/) {
				emit()
			}

			next
		}

		{
			block = block $0 "\n"

			if ($0 == close_tag) {
				emit()
			}
		}

		END {
			print count + 0
		}
	' "${workspace}")" || return 1

	if [ "${written}" -eq 0 ]; then
		rmdir "${out}" 2>/dev/null

		echo "lfrWorktreeIdeaInit: ${src} has no run configuration to copy; point LFR_IDEA_TEMPLATE at the clone that has them" >&2

		return 0
	fi

	echo "lfrWorktreeIdeaInit: wrote ${written} run configurations to ${out}" >&2
}

# Carry the answer to IntelliJ's trust prompt from the project at $1 over to the one at
# $2, in every IDE version. $3 is the calling command, used only to prefix the messages.
#
# The prompt asks whether the authors of the files in that directory are trusted, and a
# rename changes neither the files nor their authors, so dropping the answer is the
# rename losing state it was asked to carry. It runs before _lfrWorktreeRemoveIdeaProject
# takes the old entry out, since that entry is where the answer is read from.
#
# lfrWorktreeIdeaInit carries the source clone's answer to the worktree for the same
# reason: a worktree checks out the same repository, so its authors are the clone's.
#
# The answer is copied rather than assumed: an entry can say value="false", and neither
# caller is a place to turn a no into a yes. Listing the repos directory in the neighbouring
# Trusted.Paths.Settings component would cost no code at all and is deliberately not
# done, since it would trust anything cloned there later, sight unseen.
#
# The entry is appended to the map rather than inserted in sorted position. IntelliJ
# reads it back as a map, so where it sits does not matter, and the file is rewritten in
# the IDE's own order the next time it closes.
_lfrWorktreeIdeaTrustProject() {
	local dir="${1}" new_dir="${2}" caller="${3}"
	local config_root="${XDG_CONFIG_HOME:-${HOME}/.config}/JetBrains"
	local -a keys=("${dir}")

	# A path under the home directory is stored through IntelliJ's $USER_HOME$ macro, so
	# look for that form too, and write the new path back in the form that matches it.
	case "${dir}" in
	"${HOME}"/*) keys+=("\$USER_HOME\$/${dir#"${HOME}"/}") ;;
	esac

	local new_key="${new_dir}"

	case "${new_dir}" in
	"${HOME}"/*) new_key="\$USER_HOME\$/${new_dir#"${HOME}"/}" ;;
	esac

	local config_dir key tmp trailing_newline trusted value
	for trusted in "${config_root}"/*/options/trusted-paths.xml; do
		[ -f "${trusted}" ] || continue

		config_dir="${trusted%/options/trusted-paths.xml}"
		value=""

		# The key is compared as a string instead of a pattern, the way the removal above
		# does it, since a project path holds regex metacharacters (liferay-portal-7.4.x)
		# and the $USER_HOME$ form is worse.
		for key in "${keys[@]}"; do
			value="$(awk -v key="${key}" '
				function trim(line) {
					sub(/^[[:space:]]+/, "", line)
					sub(/[[:space:]]+$/, "", line)

					return line
				}

				BEGIN {
					prefix = "<entry key=\"" key "\" value=\""
				}

				{
					line = trim($0)

					if (substr(line, 1, length(prefix)) == prefix) {
						value = substr(line, length(prefix) + 1)

						sub(/".*/, "", value)

						print value

						exit
					}
				}

				END {
					exit value == "" ? 1 : 0
				}
			' "${trusted}")" && break

			value=""
		done

		# This IDE was never asked about the old path, so there is no answer to carry.
		[ -n "${value}" ] || continue

		if grep -qF "<entry key=\"${new_key}\" " "${trusted}"; then
			echo "${caller}: ${config_dir##*/} already has an answer for ${new_dir}" >&2

			continue
		fi

		# IntelliJ writes these files without a trailing newline, which awk's print would
		# add. tail strips newlines, so output here means the last byte is not one.
		trailing_newline=1

		if [ -n "$(tail -c 1 "${trusted}")" ]; then
			trailing_newline=0
		fi

		tmp="$(mktemp)" || return 1

		awk -v key="${new_key}" -v value="${value}" '
			!inserted && /^[[:space:]]*<\/map>[[:space:]]*$/ {
				printf "        <entry key=\"%s\" value=\"%s\" />\n", key, value

				inserted = 1
			}

			{ print }

			END {
				exit !inserted
			}
		' "${trusted}" >"${tmp}" || {
			rm -f "${tmp}"

			echo "${caller}: ${config_dir##*/} holds no trusted paths map; left it alone" >&2

			continue
		}

		# Trim the copy, never the live file, as in _lfrWorktreeIdeaRecentProject below.
		if [ "${trailing_newline}" -eq 0 ]; then
			truncate -s -1 "${tmp}"
		fi

		# The file is the live configuration of an IDE that is merely closed, so prove the
		# edit parses before it lands rather than after.
		if command -v python3 >/dev/null 2>&1 &&
			! python3 -c 'import sys, xml.dom.minidom; xml.dom.minidom.parse(sys.argv[1])' "${tmp}" >/dev/null 2>&1; then
			rm -f "${tmp}"

			echo "${caller}: the edited ${trusted} would not parse; left it alone" >&2

			return 1
		fi

		_lfrWorktreeIdeaReplace "${tmp}" "${trusted}" || return 1

		echo "${caller}: ${config_dir##*/} carried the trust answer ${value} over to ${new_dir}" >&2
	done
}

# Carry IntelliJ's task-management state from the project at $1 over to the one at $2, in
# every IDE version. $3 is the calling command, used only to prefix the messages.
#
# The plugin keys that state by the project's directory name, so a rename leaves it under
# the old name and _lfrWorktreeRemoveIdeaProject then deletes it, which is right for a
# removal and is the rename throwing away state it was asked to carry. This runs before
# that removal, which is what keeps the removal's one job intact: with the files moved,
# its rm finds nothing under the old name and deletes nothing.
#
# Nothing is ever overwritten, and the reason is the key. It is the project's name
# alone, never its path, so a worktree of the same name under another repo root shares
# the file, and a zip already sitting under the new name can belong to a project that is
# still there. It can also simply have outlived a worktree that went away by some route
# other than lfrWorktreeRemove. Either way the answer is the same: leave it, and leave
# the old one for the removal to delete, since overwriting is the one outcome that loses
# work.
_lfrWorktreeIdeaMoveTaskState() {
	local dir="${1}" new_dir="${2}" caller="${3}"
	local config_root="${XDG_CONFIG_HOME:-${HOME}/.config}/JetBrains"

	local new_slug slug
	slug="$(_lfrWorktreeIdeaTaskKey "${dir}")"
	new_slug="$(_lfrWorktreeIdeaTaskKey "${new_dir}")"

	# Both names share one key, so there is nothing to move and the state is already
	# where it belongs.
	[ "${slug}" != "${new_slug}" ] || return 0

	local config_dir kind tasks
	for tasks in "${config_root}"/*/tasks; do
		[ -d "${tasks}" ] || continue

		config_dir="${tasks%/tasks}"

		# The two halves are moved one at a time rather than as a pair: the plugin writes
		# each when it has something to write, so one can be there without the other.
		for kind in tasks contexts; do
			[ -f "${tasks}/${slug}.${kind}.zip" ] || continue

			if [ -e "${tasks}/${new_slug}.${kind}.zip" ]; then
				echo "${caller}: ${config_dir##*/} already holds ${new_slug}.${kind}.zip, which is not this project's to overwrite; left both alone" >&2

				continue
			fi

			mv "${tasks}/${slug}.${kind}.zip" "${tasks}/${new_slug}.${kind}.zip" &&
				echo "${caller}: ${config_dir##*/} carried ${slug}.${kind}.zip over to ${new_slug}.${kind}.zip" >&2
		done
	done
}

# Put $1 in IntelliJ's recent projects, so the worktree is one click away on the welcome
# screen. That is the only way in, in practice: File > Open reads the IDE's cached VFS,
# so a worktree created after IntelliJ last looked at the parent directory is missing
# from the chooser, its refresh button included, until the IDE restarts.
#
# Each IDE version keeps its own state, so this walks all of them, the way the clean
# above makes all of them forget a project. The entry is stamped with the current time
# because the list is ordered by activationTimestamp, and a worktree just created belongs
# at the top of it.
#
# A running IntelliJ gets the launcher line printed instead of an entry. recentProjects.xml
# is one of the files the IDE owns and writes back from memory when it closes, which is
# the same reason lfrWorktreeIdeaClean refuses to run while it is up, so an entry written
# underneath it would be gone before the restart that would show it. Opening the project
# once is the only registration a live IDE keeps, and whether to pay that project's first
# indexing pass now is yours to decide.
#
# $2 is the calling command, used only to prefix the messages, since lfrWorktreeRename
# registers a project here too.
# A nested checkout is always the folder portal/, and IntelliJ names a project after its
# folder when .idea/.name is not there. So each nested project was "portal", and the
# Welcome screen showed the full path to tell the 23 of them apart. The name of the home
# folder (liferay-portal-<branch>) gives each project its own name.
_lfrWorktreeIdeaName() {
	local dir="${1%/}"
	local home="${dir%/*}"

	[ "${dir##*/}" = portal ] && [ -d "${dir}/.idea" ] || return 0

	printf '%s' "${home##*/}" >"${dir}/.idea/.name"
}

_lfrWorktreeIdeaRecentProject() {
	local dir="${1}"
	local caller="${2:-lfrWorktreeIdeaInit}"
	local config_root="${XDG_CONFIG_HOME:-${HOME}/.config}/JetBrains"
	local config_dir idea key now pid recent tmp trailing_newline

	# A path under the home directory is stored through IntelliJ's $USER_HOME$ macro, so
	# write that form or the same project goes in twice, once under each spelling.
	key="${dir}"

	case "${dir}" in
	"${HOME}"/*) key="\$USER_HOME\$/${dir#"${HOME}"/}" ;;
	esac

	if _lfrWorktreeIdeaRunning; then
		pid="$(pgrep -x idea 2>/dev/null | head -1)"
		idea="$(tr '\0' '\n' <"/proc/${pid}/cmdline" 2>/dev/null | head -1)"

		[ -x "${idea}" ] || idea="idea"

		echo "${caller}: IntelliJ is running and would write its recent projects back over the entry, so open the project once instead, which needs no File > Open:" >&2
		echo "${caller}:   ${idea} ${dir}" >&2

		return 0
	fi

	now="$(($(date +%s) * 1000))"

	local title="${dir##*/}"
	[ -s "${dir}/.idea/.name" ] && title="$(cat "${dir}/.idea/.name")"

	for recent in "${config_root}"/IntelliJIdea*/options/recentProjects.xml; do
		[ -f "${recent}" ] || continue

		config_dir="${recent%/options/recentProjects.xml}"

		if grep -qF "<entry key=\"${key}\">" "${recent}"; then
			echo "${caller}: ${config_dir##*/} already lists the project ${dir}" >&2

			continue
		fi

		# IntelliJ writes these files without a trailing newline, which awk's print would
		# add. tail strips newlines, so output here means the last byte is not one.
		trailing_newline=1

		if [ -n "$(tail -c 1 "${recent}")" ]; then
			trailing_newline=0
		fi

		tmp="$(mktemp)" || return 1

		awk -v key="${key}" -v now="${now}" -v title="${title}" '
			!inserted && /^[[:space:]]*<\/map>[[:space:]]*$/ {
				printf "        <entry key=\"%s\">\n", key
				print "          <value>"
				printf "            <RecentProjectMetaInfo frameTitle=\"%s\">\n", title
				printf "              <option name=\"activationTimestamp\" value=\"%s\" />\n", now
				print "              <option name=\"productionCode\" value=\"IU\" />"
				printf "              <option name=\"projectOpenTimestamp\" value=\"%s\" />\n", now
				print "            </RecentProjectMetaInfo>"
				print "          </value>"
				print "        </entry>"

				inserted = 1
			}

			{ print }

			END {
				exit !inserted
			}
		' "${recent}" >"${tmp}" || {
			rm -f "${tmp}"

			echo "${caller}: ${config_dir##*/} holds no recent projects map; left it alone" >&2

			continue
		}

		# Trim the copy, never the live file. Two runs trimming the file after each wrote it
		# cut its last byte twice, and the lost ">" emptied IntelliJ's recent projects list.
		if [ "${trailing_newline}" -eq 0 ]; then
			truncate -s -1 "${tmp}"
		fi

		# The file is the live configuration of an IDE that is merely closed, so prove the
		# edit parses before it lands rather than after.
		if command -v python3 >/dev/null 2>&1 &&
			! python3 -c 'import sys, xml.dom.minidom; xml.dom.minidom.parse(sys.argv[1])' "${tmp}" >/dev/null 2>&1; then
			rm -f "${tmp}"

			echo "${caller}: the edited ${recent} would not parse; left it alone" >&2

			return 1
		fi

		_lfrWorktreeIdeaReplace "${tmp}" "${recent}" || return 1

		echo "${caller}: ${config_dir##*/} now lists the project ${dir}" >&2
	done
}

_lfrWorktreeIdeaInitHelp() {
	cat <<-'EOF'
		lfrWorktreeIdeaInit - give a worktree the IntelliJ project a clone already has.

		Usage:
		  lfrWorktreeIdeaInit                       the worktree you are in
		  lfrWorktreeIdeaInit <branch|dir>          that worktree
		  lfrWorktreeIdeaInit <branch|dir> <src>    copy the project from that clone
		  lfrWorktreeIdeaInit <branch|dir> --redo   replace the project it already has
		  lfrWorktreeIdeaInit <branch|dir> --recent only the recent projects entry

		Copies the project model (modules.xml, libraries, code style, inspections,
		copyright) and every .iml, so the worktree opens as a configured project
		instead of a bare directory, and writes the source's run configurations into
		.idea/runConfigurations, which is what puts the Debug profiles in the picker.
		All of it is path-independent: modules.xml is written in $PROJECT_DIR$ terms,
		the .iml files in $MODULE_DIR$ ones, and a Remote debug configuration holds
		nothing but a host and a port.

		Left out on purpose: the data sources and their cached schema, which point at
		the source bundle's database and are most of the size; the shelf, which holds
		the source clone's own shelved changes; and any run configuration bound to a
		registered application server (the Tomcat ones), since that registration names
		the source clone's bundle and would start the wrong one. Attach to your own
		bundle with Debug portal and integration tests (8000) instead, the port
		start-liferay.sh --debug takes first.

		The source defaults to LFR_IDEA_TEMPLATE, else liferay-portal in the worktree
		root. Set LFR_IDEA_TEMPLATE when the clone sitting in that root is not the one
		carrying the run configurations, which is the whole point of copying. The .iml
		files the target tracks in git keep the branch's own version, and every other
		one the source has is overwritten, so a --redo off a different clone really
		replaces the project. An .iml only the previous source had is left where it is,
		unreferenced by the new modules.xml and ignored. IntelliJ still indexes the
		project the first time it opens it.

		Last, the worktree goes into IntelliJ's recent projects, at the top of the
		welcome screen, because File > Open cannot reach it: that chooser reads the
		IDE's cached VFS, so a worktree created after IntelliJ last looked at the
		parent directory stays missing from the dialog, refresh button included, until
		the IDE restarts. Every IntelliJIdea* profile under ~/.config/JetBrains gets the
		entry, since each version keeps its own state, and the one already carrying the
		project is left alone.

		IntelliJ has to be closed before anything starts. It owns that file the same
		way it owns workspace.xml, writing it back from memory when it closes, so an
		entry written underneath it is gone before the restart that would show it.
		When it is running, you are asked to close it and confirm, y or n. A y is
		checked, and asked again while the IDE is still up; an n stops with nothing
		done. Without a terminal to ask at, it refuses instead. In both cases, if the
		timer of lfrWorktreeIdeaClean --install is there, it runs this command after
		you close IntelliJ, if the worktree still exists. A --redo never runs later.

		The source clone's answer to IntelliJ's trust prompt is carried over too, in
		every profile that has one, so the worktree opens without asking. A profile
		never asked about the source gets nothing, and a no stays a no.

		--recent runs the trust and recent projects steps alone, on a worktree whose
		project is already there. It is how a project you removed from the welcome
		screen comes back, since the alternative is a --redo, which wipes .idea and
		re-copies every .iml to write one line of XML. It waits for IntelliJ to be closed the same way.
	EOF
}

lfrWorktreeIdeaInit() {
	case "${1-}" in -h | --help) _lfrWorktreeIdeaInitHelp; return 0 ;; esac

	local wt_root="${LFR_WORKTREE_ROOT:-${HOME}/liferay/repos}"
	local dir=""
	local recent=""
	local redo=""
	local src=""

	while [ "$#" -gt 0 ]; do
		case "${1}" in
		--recent)
			recent="--recent"
			;;
		--redo)
			redo="--redo"
			;;
		-*)
			echo "lfrWorktreeIdeaInit: unknown option ${1}" >&2
			echo "usage: lfrWorktreeIdeaInit [<branch|dir>] [<src>] [--redo|--recent]" >&2

			return 1
			;;
		*)
			if [ -z "${dir}" ]; then
				dir="${1}"
			elif [ -z "${src}" ]; then
				src="${1}"
			else
				echo "lfrWorktreeIdeaInit: too many arguments" >&2

				return 1
			fi
			;;
		esac

		shift
	done

	if [ -n "${recent}" ] && [ -n "${redo}" ]; then
		echo "lfrWorktreeIdeaInit: pass --redo or --recent, not both" >&2

		return 1
	fi

	src="${src:-${LFR_IDEA_TEMPLATE:-${wt_root}/liferay-portal}}"

	if [ -z "${dir}" ]; then
		if ! dir="$(git rev-parse --show-toplevel 2>/dev/null)"; then
			echo "lfrWorktreeIdeaInit: not inside a git repo; name the worktree" >&2

			return 1
		fi
	elif [ ! -d "${dir}" ]; then
		# A branch name: the worktree lfrWorktree makes for it, else the worktree git has
		# that branch checked out in.
		local name="${dir}" other

		dir="$(_lfrWorktreeDir "${name}" "${wt_root}")" || return 1

		if [ ! -d "${dir}" ]; then
			if other="$(git -C "${src}" worktree list --porcelain 2>/dev/null |
					awk -v branch="refs/heads/${name}" '
						/^worktree /  { path = substr($0, 10) }
						$0 == "branch " branch { print path; exit }
					')" && [ -n "${other}" ]; then
				dir="${other}"
			fi
		fi
	fi

	if [ ! -d "${dir}" ]; then
		echo "lfrWorktreeIdeaInit: ${dir} does not exist" >&2

		return 1
	fi

	# --recent is the whole run for a worktree already carrying its project, so the source
	# is read only for its trust answer and checked for nothing else.
	if [ -n "${recent}" ]; then
		dir="$(cd "${dir}" && pwd)" || return 1

		if [ ! -f "${dir}/.idea/modules.xml" ]; then
			echo "lfrWorktreeIdeaInit: ${dir} has no IntelliJ project yet; run it without --recent first" >&2

			return 1
		fi

		if ! _lfrWorktreeIdeaWaitClosed lfrWorktreeIdeaInit; then
			_lfrWorktreeIdeaInitLater "${dir}" "${src}" --recent

			return
		fi

		if src="$(cd "${src}" 2>/dev/null && pwd)" && [ "${dir}" != "${src}" ]; then
			_lfrWorktreeIdeaLocked _lfrWorktreeIdeaTrustProject "${src}" "${dir}" lfrWorktreeIdeaInit
		fi

		_lfrWorktreeIdeaName "${dir}"
		_lfrWorktreeIdeaLocked _lfrWorktreeIdeaRecentProject "${dir}"

		return
	fi

	if [ ! -f "${src}/.idea/modules.xml" ]; then
		echo "lfrWorktreeIdeaInit: ${src} has no IntelliJ project to copy" >&2

		return 1
	fi

	dir="$(cd "${dir}" && pwd)" || return 1
	src="$(cd "${src}" && pwd)" || return 1

	if [ "${dir}" = "${src}" ]; then
		echo "lfrWorktreeIdeaInit: ${dir} is the source; name another worktree" >&2

		return 1
	fi

	if [ -f "${dir}/.idea/modules.xml" ] && [ -z "${redo}" ]; then
		echo "lfrWorktreeIdeaInit: ${dir} already has an IntelliJ project; pass --redo to replace it" >&2

		return 1
	fi

	# A --redo deletes .idea, so it never runs later on its own.
	if ! _lfrWorktreeIdeaWaitClosed lfrWorktreeIdeaInit; then
		[ -z "${redo}" ] && _lfrWorktreeIdeaInitLater "${dir}" "${src}"

		return
	fi

	if [ -f "${dir}/.idea/modules.xml" ]; then
		rm -rf "${dir}/.idea" || return 1

		echo "lfrWorktreeIdeaInit: replacing the project already in ${dir}" >&2
	fi

	mkdir -p "${dir}/.idea" || return 1

	# --ignore-existing so the few .idea files the repo tracks keep the branch's own
	# version. The excludes are the state that belongs to the source clone alone, and
	# workspace.xml with them: the run configurations worth having are pulled out of it
	# below, and the rest of it is that clone's open editors and window layout.
	echo "lfrWorktreeIdeaInit: copying the project model from ${src}..." >&2

	_lfrStep "Copy the project model from ${src}" rsync --archive --ignore-existing \
		--exclude=dataSources --exclude='dataSources*.xml' --exclude=easycode \
		--exclude=shelf --exclude=workspace.xml \
		"${src}/.idea/" "${dir}/.idea/" || return 1

	echo "lfrWorktreeIdeaInit: copied the project model into ${dir}/.idea" >&2

	# The copy brings the .name of the source clone, so write the name of this one over it.
	_lfrWorktreeIdeaName "${dir}"

	# modules.xml is nothing without the .iml files it points at, and only a handful of
	# them are tracked, so a fresh worktree has almost none. The tracked ones are held
	# out of the copy so they keep the branch's own version; everything else is
	# overwritten, which is what makes a --redo off a different clone a real replacement
	# rather than a merge of the two.
	local list tracked
	list="$(mktemp)" || return 1
	tracked="$(mktemp)" || return 1

	# comm needs the byte order, and the order of the locale is different.
	git -C "${dir}" ls-files '*.iml' 2>/dev/null | LC_ALL=C sort >"${tracked}"

	# Walking a Liferay tree for these takes the best part of a minute, and a run that
	# says nothing for that long reads as a hang, so say what is happening first.
	echo "lfrWorktreeIdeaInit: scanning ${src} for .iml files (the slow part)..." >&2

	_lfrSpinStart "Scan ${src} for .iml files"
	(cd "${src}" && find . -name '*.iml' -not -path '*/node_modules/*' -printf '%P\n') |
		LC_ALL=C sort | LC_ALL=C comm -23 - "${tracked}" >"${list}"
	_lfrSpinStop

	if [ -s "${list}" ]; then
		echo "lfrWorktreeIdeaInit: copying $(wc -l <"${list}") .iml files..." >&2

		_lfrSpinStart "Copy the .iml files"
		tar --create --directory="${src}" --files-from="${list}" --file=- |
			tar --extract --directory="${dir}" --file=- || {
			_lfrSpinStop
			rm -f "${list}" "${tracked}"

			return 1
		}
		_lfrSpinStop

		echo "lfrWorktreeIdeaInit: copied $(wc -l <"${list}") .iml files" >&2
	fi

	rm -f "${list}" "${tracked}"

	_lfrWorktreeIdeaRunConfigurations "${src}" "${dir}" || return 1

	# IntelliJ started during the copy, so only the entries are left to write.
	if _lfrWorktreeIdeaRunning && _lfrWorktreeIdeaInitLater "${dir}" "${src}" --recent; then
		return 0
	fi

	_lfrWorktreeIdeaLocked _lfrWorktreeIdeaTrustProject "${src}" "${dir}" lfrWorktreeIdeaInit

	_lfrWorktreeIdeaLocked _lfrWorktreeIdeaRecentProject "${dir}"
}
