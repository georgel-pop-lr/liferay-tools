# lfr-git.sh - Liferay git helpers: safe clean, fork sync, master update, rebase.
#
# Source this from your shell rc (normally via the root lfrTools.sh). It defines:
#     lfrGitCleanDry   preview what `git clean` would remove (safe, no deletion)
#     lfrGitClean      remove untracked + ignored files, keeping IDE and per-user props
#     lfrGitSync       sync a fork's liferay-portal from upstream ([org] optional)
#     lfrGitSyncEE     sync a fork's liferay-portal-ee master from upstream ([org] optional)
#     lfrGitRebase     interactive rebase over the last N commits (default 20)
#     lfrGitRebaseOnto replay only this branch's own commits onto a target (default upstream/master), dropping the mirror history it was rebased onto ([target])
#     lfrGitRebaseStack rebase each pull of a stack onto the new head of the pull below it, with the recorded base ([-n])
#     lfrGitUpdateMaster  update each master* mirror from the <remote>/master it tracks + sync; -r rebase current branch onto a target (default upstream), -a rebase every worktree's branch, -f force, -o cut at the fork point, -p force-push ([-r] [-a] [-f] [-o] [-p] [rebase-target])
#     lfrGitUpdateBranch  update one branch (e.g. release-2026.q1) from upstream and push it to your fork, creating it locally if you do not have it ([branch] [-n])
#     lfrGitCheckoutTag   check out a tag (e.g. 2026.q1.8) on a local branch, fetching the tag from upstream and reusing the branch if it exists (<tag> [branch] [-n])
#
# Per-user settings (your team fork org) live in lfr-git.local.conf next to this
# file. It is gitignored. Copy lfr-git.local.conf.example to lfr-git.local.conf.

_lfrGitDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The run logs of lfrGitClean, lfrGitUpdateMaster, and lfrGitRebaseStack, one
# folder for each worktree (LfrCommon/lfr-log.sh).
_LFR_GIT_LOG_DIR="${_lfrGitDir}/logs"
[ -r "${_lfrGitDir}/lfr-git.local.conf" ] && . "${_lfrGitDir}/lfr-git.local.conf"

: "${LFR_GIT_UPSTREAM_ORG:=liferay}"
: "${LFR_GIT_UPSTREAM_REMOTE:=upstream}"

# Branches lfrGitUpdateMaster -a leaves alone, as glob patterns.
declare -p LFR_GIT_REBASE_ALL_EXCLUDE >/dev/null 2>&1 || LFR_GIT_REBASE_ALL_EXCLUDE=("KEEP-*")

# The other repos whose mirrors lfrGitUpdateMaster also updates, as paths.
declare -p LFR_GIT_UPDATE_REPOS >/dev/null 2>&1 || LFR_GIT_UPDATE_REPOS=()

# Files kept during a clean: IDE project files and per-developer properties.
_lfrGitCleanExcludes=(
	-e '**/*.iml'
	-e '.idea'
	-e "app.server.${USER}.properties"
	-e "build.${USER}.properties"
	-e "test.${USER}.properties"
)

# Shared help for the lfrGit* commands.
_lfrGitHelp() {
	cat <<-'EOF'
		lfrGit* - Liferay git helpers.

		Commands:
		  lfrGitClean          delete untracked and ignored files, but keep IDE
		                       files and your per-user *.properties
		  lfrGitCleanDry       preview what lfrGitClean would delete (deletes
		                       nothing)
		  lfrGitSync [org]     sync your team fork's liferay-portal master from
		                       upstream (org defaults to LFR_GIT_FORK_ORG)
		  lfrGitSyncEE [org]   same, for liferay-portal-ee
		  lfrGitRebase [N]     interactive rebase over the last N commits (default 20)
		  lfrGitRebaseOnto [target]
		                       replay only this branch's own commits onto <target>
		                       (default upstream/master), dropping any mirror
		                       history it was rebased onto in between: use it when
		                       a branch ended up on masterBrian and belongs on
		                       master. Updates no mirror and syncs no fork.
		  lfrGitRebaseStack [-n] [-f]
		                       rebase each pull of a stack (git config
		                       lfrStack) onto the new head of the pull below
		                       it, with git rebase --onto and the base recorded
		                       in lfrScopeBase, then record the new base. -n
		                       only lists the commits. Pushes nothing. It stops
		                       if the base holds commits that the pull below
		                       does not have, since the rebase would drop them.
		                       -f rebases all the same. It saves each old head
		                       in backup/<branch>-pre-stack-<time> and logs the
		                       run in LfrGit/logs/<worktree>/
		  lfrGitUpdateMaster [-r] [-a] [-f] [-o] [-p] [target]
		                       refresh your master mirror branches from their
		                       remotes and sync your fork, from any worktree: a
		                       mirror checked out elsewhere is fast-forwarded
		                       inside that worktree, so it lands wherever it
		                       lives. It does the same for each other repo of
		                       LFR_GIT_UPDATE_REPOS (for example the
		                       liferay-portal-ee checkout, with the mirrors of
		                       LFR_GIT_MASTER_MIRRORS_EE, default master from
		                       upstream-ee); with -r also rebase the current branch onto
		                       <target> (default upstream/master), -a rebases
		                       the branch of every worktree instead (skipping
		                       mirrors, detached, dirty or busy worktrees and
		                       LFR_GIT_REBASE_ALL_EXCLUDE, aborting any that
		                       conflict), -f forces the rebase, -o cuts at the
		                       branch's own fork point, -p then force-pushes it
		                       (not with -a). A <keys>-release-<x> or
		                       <keys>-7.N.x branch first updates its release
		                       branch, then rebases onto it, never onto master;
		                       a patch or build patch branch (built on an update
		                       or fix pack tag) is not rebased at all
		  lfrGitUpdateBranch [branch] [-n]
		                       update one branch (e.g. release-2026.q1) from
		                       upstream and push it to your fork (upstream-ee
		                       and origin-ee in liferay-portal-ee); the branch
		                       defaults to the one you are on, and is created
		                       locally when you do not have it yet. -n skips
		                       the push
		  lfrGitCheckoutTag <tag> [branch] [-n]
		                       check out a tag (e.g. 2026.q1.8) on a local
		                       branch: fetch the tag from upstream (upstream-ee
		                       in liferay-portal-ee), branch off it, push the
		                       branch to your fork. The branch
		                       defaults to the tag's name and is reused when it
		                       already exists. -n skips the push

		Aliases: lfrgc lfrgcd lfrgs lfrgse lfrgr lfrgro lfrgrs lfrgum lfrgub lfrgct

		A rebase only ever moves the branch's own commits, and refuses to replay
		more than LFR_GIT_REBASE_MAX (default 100) when another author wrote one
		of them; a branch of only your own commits always passes. Local
		changes are stashed before it and put back on top of the rebased
		branch.

		Logs: lfrGitClean, lfrGitUpdateMaster, and lfrGitRebaseStack write
		each run to LfrGit/logs/<worktree>/<worktree>_<kind>_<time>.log, with
		the output, the exit code, and each branch they moved or deleted (old
		and new commit). lfrGitClean lists each file it removed. The logs are
		deleted after 30 days.
	EOF
}

# Preview what would be removed. Run this before lfrGitClean.
lfrGitCleanDry() {
	case "${1-}" in -h | --help) _lfrGitHelp; return 0 ;; esac
	_lfrStep "List the files that a clean removes" git clean -xdn "${_lfrGitCleanExcludes[@]}" "$@"
}

# Actually remove untracked and ignored files (keeps the excludes above). Each
# run writes a log with the list of the removed files (_lfrLogRun).
lfrGitClean() {
	case "${1-}" in -h | --help) _lfrGitHelp; return 0 ;; esac
	if [ -z "${_LFR_LOG_RUN-}" ]; then
		_LFR_LOG_RUN=1 _lfrLogRun "${_LFR_GIT_LOG_DIR}" clean lfrGitClean "$@"
		return
	fi
	_lfrStep "Remove the untracked and ignored files" git clean -xdf "${_lfrGitCleanExcludes[@]}" "$@"
}

# Resolve the fork org: use the passed argument, else LFR_GIT_FORK_ORG. Echoes
# the org on success; errors if neither is set.
_lfrGitForkOrg() {
	local org="${1:-${LFR_GIT_FORK_ORG:-}}"
	if [ -z "${org}" ]; then
		echo "lfrGitSync: pass a fork org or set LFR_GIT_FORK_ORG in ${_lfrGitDir}/lfr-git.local.conf" >&2
		return 1
	fi
	printf '%s\n' "${org}"
}

# Sync a team fork's liferay-portal from upstream. Pass a fork org to override
# the configured LFR_GIT_FORK_ORG: lfrGitSync [org]
lfrGitSync() {
	case "${1-}" in -h | --help) _lfrGitHelp; return 0 ;; esac
	local org
	org="$(_lfrGitForkOrg "${1-}")" || return 1
	_lfrStep "Sync ${org}/liferay-portal" gh repo sync "${org}/liferay-portal" \
		--source "${LFR_GIT_UPSTREAM_ORG}/liferay-portal"
}

# Sync a team fork's liferay-portal-ee master from upstream. Pass a fork org to
# override the configured LFR_GIT_FORK_ORG: lfrGitSyncEE [org]
lfrGitSyncEE() {
	case "${1-}" in -h | --help) _lfrGitHelp; return 0 ;; esac
	local org
	org="$(_lfrGitForkOrg "${1-}")" || return 1
	_lfrStep "Sync ${org}/liferay-portal-ee" gh repo sync "${org}/liferay-portal-ee" --branch master \
		--source "${LFR_GIT_UPSTREAM_ORG}/liferay-portal-ee" --branch master
}

# Interactive rebase over the last N commits (default 20).
lfrGitRebase() {
	case "${1-}" in -h | --help) _lfrGitHelp; return 0 ;; esac
	git rebase -i "HEAD~${1:-20}"
}

# The fork a branch goes to when nothing else says: origin-ee in a
# liferay-portal-ee checkout that has it, else origin.
_lfrGitForkRemote() {
	if _lfrGitIsEE && git remote get-url origin-ee >/dev/null 2>&1; then
		printf '%s\n' origin-ee
	else
		printf '%s\n' origin
	fi
}

# The remote a branch is pushed to: the remote of its @{push} ref, falling back to
# the fork (_lfrGitForkRemote). Pass the source remote it mirrors (upstream, brian) to rule that one out:
# a mirror tracks its source, so without remote.pushDefault set, @{push} resolves
# right back to the source, and a mirror is never pushed to the repo it copies.
_lfrGitPushRemote() {
	local branch="${1}" source_remote="${2-}" push_ref push_remote
	push_ref="$(git rev-parse --abbrev-ref "${branch}@{push}" 2>/dev/null)"
	case "${push_ref}" in
	*/*) push_remote="${push_ref%%/*}" ;;
	*) push_remote="$(_lfrGitForkRemote)" ;;
	esac
	if [ -n "${source_remote}" ] && [ "${push_remote}" = "${source_remote}" ]; then
		push_remote="$(_lfrGitForkRemote)"
	fi
	printf '%s\n' "${push_remote}"
}

# Push the mirror commit <up> (a <remote>/<branch> tracking ref) to the fork under
# refs/heads/<branch>. On a non-fast-forward the fork just holds history the
# source rewrote away, so force it with --force-with-lease (safe: only overwrites
# if the fork is still where our tracking ref last saw it).
# Args: <branch> <up> [source-remote]
_lfrGitPushMirror() {
	local branch="${1}" up="${2}" push_remote
	push_remote="$(_lfrGitPushRemote "${branch}" "${3-}")"
	echo "  pushing ${up} to ${push_remote} ${branch}..."
	git push "${push_remote}" "${up}:refs/heads/${branch}" 2>/dev/null && return 0
	echo "  ${push_remote} ${branch} was non-fast-forward; force-updating with --force-with-lease..." >&2
	git push --force-with-lease "${push_remote}" "${up}:refs/heads/${branch}"
}

# Bring the local <branch> to <up> (its <remote>/<branch> tracking ref): create it
# if missing, fast-forward it, or reset it when the source rewrote the branch (a
# mirror is a pure copy, so a divergence is the source's own rewritten history,
# not your work). Checked out HERE, it is fast-forwarded in place (you are standing
# on it, so its working tree moves with it); checked out in ANOTHER worktree, the
# fast-forward is run inside that worktree, which is the only way to move it
# without leaving that tree's files behind its HEAD. A master mirror and a release
# branch are the same job, so both go through here.
_lfrGitUpdateLocalMirror() {
	local branch="${1}" up="${2}" tip wt target head reason
	target="$(git rev-parse "${up}")"
	tip="$(git rev-parse --verify -q "refs/heads/${branch}" 2>/dev/null || true)"

	if [ "${tip}" = "${target}" ]; then
		echo "  ${branch} already up to date with ${up}."
		return 0
	fi

	# Checked out in THIS worktree: update in place rather than refusing.
	head="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
	if [ "${head}" = "${branch}" ]; then
		if ! git merge-base --is-ancestor "${branch}" "${target}" 2>/dev/null; then
			echo "  ${branch} is checked out here and has diverged from ${up}; reset it yourself: git reset --hard ${up}." >&2
		elif git merge --ff-only "${target}" >/dev/null 2>&1; then
			echo "  fast-forwarded ${branch} (checked out here) to ${up}."
		else
			echo "  ${branch} is checked out here with local changes; commit or stash, then re-run (or: git merge --ff-only ${up})." >&2
		fi
		return 0
	fi

	# Checked out in another worktree: moving the branch from here would leave that
	# worktree's HEAD ahead of its own files, so run the fast-forward inside it,
	# where ref, index, and files move together. A mirror has to be current wherever
	# it lives, so this is the normal path, not a special case; only a rewritten
	# source (needs a reset, which drops commits) or a merge git itself refuses
	# (local changes in the way) is left for you.
	wt="$(git worktree list --porcelain |
		awk -v b="branch refs/heads/${branch}" '/^worktree /{w=substr($0,10)} $0==b{print w; exit}')"
	if [ -n "${wt}" ]; then
		if ! git merge-base --is-ancestor "${branch}" "${target}" 2>/dev/null; then
			echo "  ${branch} is checked out at ${wt} and has diverged from ${up}; reset it there: git -C \"${wt}\" reset --hard ${up}." >&2
		elif reason="$(git -C "${wt}" merge --ff-only "${target}" 2>&1 >/dev/null)"; then
			echo "  fast-forwarded ${branch} to ${up} in ${wt}."
		else
			echo "  ${branch} is checked out at ${wt} and would not fast-forward there: ${reason%%$'\n'*}" >&2
			echo "  (see git -C \"${wt}\" status, clear that, then re-run)" >&2
		fi
		return 0
	fi

	if [ -z "${tip}" ]; then
		git branch "${branch}" "${target}" &&
			git branch --set-upstream-to="${up}" "${branch}" >/dev/null 2>&1 &&
			echo "  created local ${branch} tracking ${up}."
	elif git merge-base --is-ancestor "${branch}" "${target}" 2>/dev/null; then
		git update-ref "refs/heads/${branch}" "${target}" && echo "  fast-forwarded ${branch} to ${up}."
	else
		git update-ref "refs/heads/${branch}" "${target}" && echo "  reset ${branch} to ${up} (source rewrote master)."
	fi
}

# Whether the repo of the current directory is a liferay-portal-ee checkout
# (detected by its remotes, not by the folder name).
_lfrGitIsEE() {
	git remote -v 2>/dev/null | grep -q 'liferay-portal-ee'
}

# The mirrors to maintain, as "branch:remote" pairs one per line. In a
# liferay-portal-ee checkout: whatever LFR_GIT_MASTER_MIRRORS_EE holds, else
# master from upstream-ee (from upstream if it has no upstream-ee), since the
# masterBrian of LFR_GIT_MASTER_MIRRORS tracks a liferay-portal remote. In the
# other repos: whatever LFR_GIT_MASTER_MIRRORS holds, else just the upstream
# master mirror.
_lfrGitMirrors() {
	if _lfrGitIsEE; then
		if [ "${LFR_GIT_MASTER_MIRRORS_EE+x}" = x ] && [ "${#LFR_GIT_MASTER_MIRRORS_EE[@]}" -gt 0 ]; then
			printf '%s\n' "${LFR_GIT_MASTER_MIRRORS_EE[@]}"
		elif git remote get-url upstream-ee >/dev/null 2>&1; then
			printf '%s\n' "master:upstream-ee"
		else
			printf '%s\n' "master:upstream"
		fi
	elif [ "${LFR_GIT_MASTER_MIRRORS+x}" = x ] && [ "${#LFR_GIT_MASTER_MIRRORS[@]}" -gt 0 ]; then
		printf '%s\n' "${LFR_GIT_MASTER_MIRRORS[@]}"
	else
		printf '%s\n' "master:upstream"
	fi
}

# Every ref a branch could have been rebased onto: each mirror's <remote>/master
# and the local mirror branch that tracks it.
_lfrGitMirrorRefs() {
	local pair
	while read -r pair; do
		[ -n "${pair}" ] || continue
		printf '%s\n%s\n' "${pair##*:}/master" "${pair%%:*}"
	done < <(_lfrGitMirrors)
}

# Resolve a rebase target: empty -> upstream/master; a remote name -> its master;
# anything else -> a branch or ref (e.g. masterBrian, brian/master).
_lfrGitRebaseTarget() {
	local target="${1-}"
	if [ -z "${target}" ]; then
		target="upstream/master"
	elif git remote get-url "${target}" >/dev/null 2>&1; then
		target="${target}/master"
	fi
	if ! git rev-parse --verify -q "${target}" >/dev/null 2>&1; then
		echo "rebase target '${target}' not found." >&2
		return 1
	fi
	printf '%s\n' "${target}"
}

# Is <branch> a patch or build patch branch? That is a branch built on an update
# tag (2025.q1.22, 7.4.13-u88) or, before the quarterly releases, on a fix pack
# tag (fix-pack-dxp-36-7310, fix-pack-de-85-7010, fix-pack-base-7413) or a GA
# tag (7.3.10-ga1): the bases Patcher Portal builds on (getLiferayVersion in
# liferay-faster-deploy/patcher/patcher.js). That is a branch not on a
# release branch or on master: "fix-pack" in its name, a fix-pack tag merged in,
# or one of those tags at most LFR_GIT_REBASE_MAX commits back on its
# first-parent line. A release branch sits hundreds of commits past its last
# such tag, and master past all of them.
# Args: <branch>
_lfrGitIsPatchBranch() {
	local branch="${1}" max="${LFR_GIT_REBASE_MAX:-100}" desc
	case "${branch}" in *fix-pack*) return 0 ;; esac
	if git log --first-parent --merges -n "${max}" --format=%s "${branch}" -- 2>/dev/null |
		command grep -q "^Merge tag 'fix-pack-"; then
		return 0
	fi
	desc="$(git describe --tags --first-parent \
		--match '[0-9][0-9][0-9][0-9].q[1-4].[0-9]*' --match '7.[0-9]*.[0-9]*-u[0-9]*' \
		--match 'fix-pack-de-*' --match 'fix-pack-dxp-*' --match 'fix-pack-base-*' \
		--match '[0-9]*-ga[0-9]*' \
		"${branch}" 2>/dev/null)" || return 1
	# <tag>-<distance>-g<sha>, or the bare tag when the branch sits on it.
	[[ "${desc}" =~ -([0-9]+)-g[0-9a-f]+$ ]] || return 0
	[ "${BASH_REMATCH[1]}" -le "${max}" ]
}

# What <branch> is built on, from the <keys>-<target> name the backport skill
# gives it: "release <release-branch>" for a quarterly release branch
# (<keys>-release-2026.q1) or a maintenance branch of the versions before them
# (<keys>-7.3.x, <keys>-7.3.x-private), "patch" for a patch or build patch branch
# (see _lfrGitIsPatchBranch), then a release branch found from the commits when
# the name does not say it, and "master" for the rest.
# Args: <branch>
_lfrGitBranchBase() {
	local branch="${1}"
	case "${branch}" in
	*-release-*) echo "release release-${branch##*-release-}"; return 0 ;;
	esac
	if [[ "${branch}" =~ -(7\.[0-9]+\.x(-private)?)$ ]]; then
		echo "release ${BASH_REMATCH[1]}"
		return 0
	fi
	if _lfrGitIsPatchBranch "${branch}"; then
		echo patch
		return 0
	fi

	# A name that does not say it, such as 7.3.x_LPS-151965: a branch with more
	# than LFR_GIT_REBASE_MAX commits off master is on the release branch that
	# leaves the fewest, if one leaves at most that many.
	local remote="${LFR_GIT_UPSTREAM_REMOTE}" max="${LFR_GIT_REBASE_MAX:-100}"
	local n ref best="" best_n=""
	if [ "$(git rev-list --count --max-count=$((max + 1)) "${branch}" --not "${remote}/master" 2>/dev/null || echo 0)" -gt "${max}" ]; then
		while read -r ref; do
			[[ "${ref#"${remote}"/}" =~ ^(7\.[0-9]+\.x(-private)?|release-[0-9]{4}\.q[1-4])$ ]] || continue
			n="$(git rev-list --count --max-count=$((max + 1)) "${branch}" --not "${ref}")" || continue
			if [ "${n}" -le "${max}" ] && { [ -z "${best_n}" ] || [ "${n}" -lt "${best_n}" ]; }; then
				best="${ref#"${remote}"/}"
				best_n="${n}"
			fi
		done < <(git for-each-ref --format='%(refname:short)' "refs/remotes/${remote}/7.*" "refs/remotes/${remote}/release-*")
		if [ -n "${best}" ]; then
			echo "release ${best}"
			return 0
		fi
	fi
	echo master
}

# Where -r and -a sync <branch> to, set in _LFR_GIT_SYNC_TARGET. A patch or build
# patch branch is never synced: a rebase would move it off its update tag. A
# release branch is synced only with its own release, which is updated first
# (lfrGitUpdateBranch, once per run, tracked in _LFR_GIT_SYNCED_RELEASES), never
# with master. Any other branch goes to <explicit target> or upstream/master
# (_lfrGitRebaseTarget). Returns 2 for a branch that is not synced.
# Args: <branch> [explicit target]
_lfrGitSyncTarget() {
	local branch="${1}" explicit="${2-}" base release remote
	_LFR_GIT_SYNC_TARGET=""
	base="$(_lfrGitBranchBase "${branch}")"
	case "${base}" in
	patch)
		echo "${branch} is a patch or build patch branch (built on an update or fix pack tag); not syncing it."
		return 2
		;;
	release\ *)
		release="${base#release }"
		remote="$(_lfrGitUpstreamRemote lfrGitUpdateMaster)" || return 1
		case "${explicit}" in
		"" | "${release}" | "${remote}/${release}") ;;
		*)
			echo "lfrGitUpdateMaster: ${branch} is built on ${release}; it syncs only with ${remote}/${release}, not with '${explicit}'." >&2
			return 1
			;;
		esac
		case " ${_LFR_GIT_SYNCED_RELEASES-} " in
		*" ${release} "*) ;;
		*)
			lfrGitUpdateBranch "${release}" || return 1
			_LFR_GIT_SYNCED_RELEASES="${_LFR_GIT_SYNCED_RELEASES-} ${release}"
			;;
		esac
		_LFR_GIT_SYNC_TARGET="${remote}/${release}"
		return 0
		;;
	esac
	_LFR_GIT_SYNC_TARGET="$(_lfrGitRebaseTarget "${explicit}")" || return 1
}

# Where HEAD really forked from the master line. `git rebase <target>` always cuts
# at merge-base(target, HEAD), so a branch you rebased onto another mirror carries
# that mirror's commits between the target and your work, and the rebase replays
# every one of them as yours (masterBrian runs hundreds of commits ahead of
# upstream/master, so that is hundreds rewritten under your name). Compare every
# mirror and echo the fork point that leaves the fewest commits to replay: that is
# the one the branch was really built on.
_lfrGitForkPoint() {
	local target="${1}" base count mb n ref
	base="$(git merge-base "${target}" HEAD)" || return 1
	count="$(git rev-list --count "${base}..HEAD")"
	while read -r ref; do
		git rev-parse --verify -q "${ref}" >/dev/null 2>&1 || continue
		mb="$(git merge-base "${ref}" HEAD 2>/dev/null)" || continue
		n="$(git rev-list --count "${mb}..HEAD")"
		if [ "${n}" -lt "${count}" ]; then
			base="${mb}"
			count="${n}"
		fi
	done < <(_lfrGitMirrorRefs)
	printf '%s\n' "${base}"
}

# Rebase HEAD onto <target>, replaying only the branch's own commits: cut at the
# real fork point with --onto whenever that differs from merge-base(target, HEAD),
# which is exactly the case a plain rebase gets wrong. Refuses a run that would
# replay more than LFR_GIT_REBASE_MAX commits (default 100) when one of them has
# another author, since that means the fork point is wrong and the rebase is about
# to rewrite other people's commits as yours. A branch whose commits are all
# yours is never refused, however long it is. Returns 2 when there is nothing to
# do.
# Local changes are stashed with --autostash and restored on top of the rebased
# branch, so a dirty tree no longer turns the run away.
# Args: <branch> <target> <force_rebase 0|1> <rebase_onto 0|1>
_lfrGitRebaseOnto() {
	local cur="${1}" target="${2}" force_rebase="${3}" rebase_onto="${4}"
	local base target_base replay foreign max rc wt dirty=0
	local -a rebase_args

	wt="$(basename "$(git rev-parse --show-toplevel)")"

	target_base="$(git merge-base "${target}" HEAD)" || return 1
	base="$(_lfrGitForkPoint "${target}")" || return 1

	if [ "${base}" != "${target_base}" ] || [ "${rebase_onto}" = 1 ]; then
		rebase_args=(--onto "${target}" "${base}")
	elif [ "${force_rebase}" != 1 ] && git merge-base --is-ancestor "${target}" HEAD 2>/dev/null; then
		echo "${cur} in ${wt} already on latest ${target}; nothing to rebase."
		return 2
	elif [ "${force_rebase}" = 1 ]; then
		rebase_args=(--force-rebase "${target}")
	else
		rebase_args=("${target}")
	fi

	replay="$(git rev-list --count "${base}..HEAD")"
	foreign="$(git log --format='%ae' "${base}..HEAD" | command grep -cvxF "$(git config user.email)")"
	max="${LFR_GIT_REBASE_MAX:-100}"
	if [ "${foreign}" -gt 0 ] && [ "${replay}" -gt "${max}" ]; then
		echo "lfrGitRebaseOnto: rebasing ${cur} in ${wt} onto ${target} would replay ${replay} commits (limit ${max}), ${foreign} of them by another author." >&2
		echo "  The fork point is probably wrong and those commits are someone else's." >&2
		echo "  See them with: git log --oneline $(git rev-parse --short "${base}")..HEAD" >&2
		echo "  Override for this run with LFR_GIT_REBASE_MAX=${replay}." >&2
		return 3
	fi

	if [ "${base}" != "${target_base}" ]; then
		echo "${cur} in ${wt} sits on $(git rev-parse --short "${base}"), not on ${target}; replaying only its ${replay} own commit(s) onto ${target}..."
	else
		echo "Rebasing ${cur} in ${wt} onto ${target}..."
	fi

	# A dirty tree makes git refuse the rebase outright, so stash it and put it
	# back afterwards. --autostash does both halves and keeps the changes safe
	# whichever way the rebase ends, but it is quiet about where they went, so
	# say so here: refresh the stat cache first, since diff-index alone reports a
	# merely touched file as modified.
	git update-index -q --refresh 2>/dev/null
	if ! git diff-index --quiet HEAD -- 2>/dev/null; then
		dirty=1
		echo "  local changes in the way; stashing them and restoring them after the rebase."
	fi

	git rebase --autostash "${rebase_args[@]}"
	rc="$?"

	if [ "${dirty}" = 1 ]; then
		if [ "${rc}" != 0 ]; then
			echo "  your local changes are held in the rebase's autostash, which git stash list does not show; they come back when you finish it, and git rebase --abort restores them too." >&2
		elif [ -n "$(git ls-files --unmerged)" ]; then
			echo "  rebased, but your local changes did not reapply cleanly: they are kept in stash@{0} and the conflicts are in your working tree. Resolve them, then git stash drop." >&2
		else
			echo "  restored your local changes on top of the rebased ${cur}."
		fi
	fi

	return "${rc}"
}

# Every worktree of the repo, one per line as "<path><TAB><branch>", the branch
# empty when the worktree is on a detached HEAD. The bare entry is left out.
_lfrGitWorktrees() {
	git worktree list --porcelain | awk '
		/^worktree / { wt = substr($0, 10); br = "" }
		/^branch / { br = substr($0, 8); sub("^refs/heads/", "", br) }
		/^bare$/ { wt = "" }
		/^$/ { if (wt != "") print wt "\t" br; wt = "" }
		END { if (wt != "") print wt "\t" br }'
}

# Why a worktree cannot be rebased right now, or nothing when it can: a rebase,
# merge, cherry-pick, revert or bisect already under way there, or a git command
# holding its index lock.
_lfrGitWorktreeBusy() {
	local wt="${1}" op path
	for op in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG index.lock; do
		path="$(git -C "${wt}" rev-parse --path-format=absolute --git-path "${op}")"
		if [ -e "${path}" ]; then
			case "${op}" in
			rebase-*) echo "a rebase is under way there" ;;
			MERGE_HEAD) echo "a merge is under way there" ;;
			CHERRY_PICK_HEAD) echo "a cherry-pick is under way there" ;;
			REVERT_HEAD) echo "a revert is under way there" ;;
			BISECT_LOG) echo "a bisect is under way there" ;;
			index.lock) echo "a git command holds its index.lock" ;;
			esac
			return 0
		fi
	done
}

# Sync the branch of every worktree, for lfrGitUpdateMaster -a: each branch goes
# to the target of _lfrGitSyncTarget (its release, or <explicit target>, or
# upstream/master), and a patch or build patch branch is skipped.
# The current worktree is rebased the way -r does it, local changes stashed and
# a conflict left for you to resolve. Every other worktree may have someone at
# work in it, so it is only touched when that is safe: it is skipped when it
# has uncommitted changes to tracked files (another worktree's changes are never
# stashed), and a rebase that stops on a conflict there is aborted, leaving the
# branch as it was. Detached worktrees, master* mirrors, branches matching
# LFR_GIT_REBASE_ALL_EXCLUDE, worktrees missing on disk and worktrees with a git
# operation under way are skipped everywhere. Ends with one line per worktree
# saying what happened to it, and returns 1 when any rebase was refused, stopped
# or aborted.
# Args: <explicit target or ""> <force_rebase 0|1> <rebase_onto 0|1>
_lfrGitRebaseAll() {
	local explicit="${1}" force_rebase="${2}" rebase_onto="${3}"
	local here worktrees wt branch name reason pattern rc target failed=0
	local -a report=()

	here="$(git rev-parse --show-toplevel)"
	worktrees="$(_lfrGitWorktrees)"

	while IFS=$'\t' read -r wt branch; do
		# Two clones can share a folder name, so fall back to the path for those.
		name="${wt##*/}"
		if [ "$(printf '%s\n' "${worktrees}" | cut -f1 | awk -F/ -v n="${name}" '$NF == n' | wc -l)" -gt 1 ]; then
			name="${wt/#${HOME}/\~}"
		fi
		reason=""
		if [ ! -d "${wt}" ]; then
			reason="missing on disk"
		else
			reason="$(_lfrGitWorktreeBusy "${wt}")"
		fi
		if [ -n "${reason}" ]; then
			:
		elif [ -z "${branch}" ]; then
			reason="detached HEAD"
		else
			case "${branch}" in master*) reason="a master mirror" ;; esac
		fi
		if [ -z "${reason}" ]; then
			for pattern in "${LFR_GIT_REBASE_ALL_EXCLUDE[@]}"; do
				# shellcheck disable=SC2254
				case "${branch}" in ${pattern})
					reason="excluded by LFR_GIT_REBASE_ALL_EXCLUDE (${pattern})"
					break
					;;
				esac
			done
		fi
		if [ -z "${reason}" ] && [ "${wt}" != "${here}" ] &&
			[ -n "$(git -C "${wt}" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
			reason="uncommitted changes"
		fi
		if [ -n "${reason}" ]; then
			report+=("skipped  ${branch:-(detached)} in ${name}: ${reason}")
			continue
		fi

		echo
		_lfrGitSyncTarget "${branch}" "${explicit}"
		case "$?" in
		0) target="${_LFR_GIT_SYNC_TARGET}" ;;
		2)
			report+=("skipped  ${branch} in ${name}: a patch or build patch branch")
			continue
			;;
		*)
			report+=("failed   ${branch} in ${name}: no sync target")
			failed=1
			continue
			;;
		esac
		(cd "${wt}" && _lfrStep "Rebase ${branch} in ${name} onto ${target}" _lfrGitRebaseOnto "${branch}" "${target}" "${force_rebase}" "${rebase_onto}")
		rc="$?"
		case "${rc}" in
		0) report+=("rebased  ${branch} in ${name} onto ${target}") ;;
		2) report+=("current  ${branch} in ${name} on ${target}") ;;
		3)
			report+=("refused  ${branch} in ${name}: more than ${LFR_GIT_REBASE_MAX:-100} commits to replay, some by another author")
			failed=1
			;;
		*)
			if [ "${wt}" = "${here}" ]; then
				report+=("stopped  ${branch} in ${name}: conflicts, resolve them here")
			else
				git -C "${wt}" rebase --abort >/dev/null 2>&1
				report+=("aborted  ${branch} in ${name}: conflicts, left as it was; rebase it there by hand")
			fi
			failed=1
			;;
		esac
	done <<<"${worktrees}"

	echo
	echo "Worktrees:"
	printf '  %s\n' "${report[@]}"
	return "${failed}"
}

# Replay only the current branch's own commits onto <target> (default
# upstream/master), dropping whatever mirror history it picked up in between: the
# fix for a branch that ended up on masterBrian and belongs on master. Local
# changes are stashed and put back on top. Unlike `lfrGitUpdateMaster -r`, this
# touches no mirror and syncs no fork.
# Args: lfrGitRebaseOnto [target]
lfrGitRebaseOnto() {
	case "${1-}" in -h | --help) _lfrGitHelp; return 0 ;; esac
	local cur target
	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrGitRebaseOnto: not inside a git repo" >&2
		return 1
	fi
	cur="$(git rev-parse --abbrev-ref HEAD)"
	case "${cur}" in
	master*)
		echo "lfrGitRebaseOnto: ${cur} is a master mirror; not rebasing it." >&2
		return 1
		;;
	esac
	local _LFR_GIT_SYNCED_RELEASES="" _LFR_GIT_SYNC_TARGET=""
	_lfrGitSyncTarget "${cur}" "${1-}"
	case "$?" in
	0) target="${_LFR_GIT_SYNC_TARGET}" ;;
	2) return 0 ;;
	*) return 1 ;;
	esac
	_lfrGitRebaseOnto "${cur}" "${target}" 0 1
}

# Rebase each pull of a stack onto the new head of the pull below it. The stack
# is the list of branches in git config branch.<branch>.lfrStack, lowest pull
# first, and the old head of the pull below is the base recorded in
# branch.<branch>.lfrScopeBase (both set with worktree-scope.py). A plain rebase
# does not know that base: when the pull below was rebased or reworded, it
# replays the old copies of those commits too. So for each branch above the
# lowest, this runs `git rebase --onto <head of the branch below> <recorded
# base>` in the worktree of that branch, and then records the new base. The
# lowest branch is not moved: rebase it first (lfrGitUpdateMaster -r). It stops
# at the first branch that is not checked out in a worktree, has uncommitted
# changes, has a git operation under way, or stops on a conflict. It pushes
# nothing.
# The rebase replays only the commits above the recorded base. If the base is
# not an old head of the pull below, the commits between the two are in neither
# range, and the rebase drops them. So when the base is not in the reflog of the
# branch below, it lists the commits under the base that the branch below does
# not have (git cherry), and stops if there are any. -f skips this check.
# Before it rebases a branch, it saves the old head in the branch
# backup/<branch>-pre-stack-<time>, and it prints the commands that restore it.
# Each run writes a log in LfrGit/logs/<worktree>/ (deleted after 30 days).
# Args: [-n|--dry-run] [-f|--force]
lfrGitRebaseStack() {
	local a dry=0 force=0 cur stack lower branch old new wt busy count i ref stray
	local log root stamp backup rc moved=""
	local -a branches
	for a in "$@"; do
		case "${a}" in
		-h | --help) _lfrGitHelp; return 0 ;;
		-n | --dry-run) dry=1 ;;
		-f | --force) force=1 ;;
		*) echo "lfrGitRebaseStack: unknown argument ${a}" >&2; return 1 ;;
		esac
	done
	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrGitRebaseStack: not inside a git repo" >&2
		return 1
	fi
	cur="$(git rev-parse --abbrev-ref HEAD)"
	stack="$(git config --get "branch.${cur}.lfrStack")"
	if [ -z "${stack}" ]; then
		echo "lfrGitRebaseStack: ${cur} has no stack. Record it with worktree-scope.py --set-stack B1,B2,... (lowest pull first)." >&2
		return 1
	fi
	read -ra branches <<<"${stack}"
	root="$(git rev-parse --show-toplevel)"
	log="$(_lfrLogFile "${_LFR_GIT_LOG_DIR}" rebase-stack)"
	stamp="${log##*_}"
	stamp="${stamp%.log}"
	{
		echo "lfrGitRebaseStack $* (dry=${dry} force=${force})"
		echo "date: $(date '+%Y-%m-%d %H:%M:%S')"
		echo "worktree: ${root}"
		echo "branch: ${cur}"
		echo "stack: ${branches[*]}"
		for branch in "${branches[@]}"; do
			echo "before: ${branch} head=$(git rev-parse --verify -q "refs/heads/${branch}") lfrScopeBase=$(git config --get "branch.${branch}.lfrScopeBase")"
		done
	} >>"${log}"
	echo "Stack, lowest pull first: ${branches[*]}"
	echo "Log: ${log}"
	for ((i = 1; i < ${#branches[@]}; i++)); do
		lower="${branches[i - 1]}"
		branch="${branches[i]}"
		new="$(git rev-parse --verify -q "refs/heads/${lower}^{commit}")" || {
			echo "lfrGitRebaseStack: no local branch ${lower}" >&2
			return 1
		}
		old="$(git config --get "branch.${branch}.lfrScopeBase")"
		old="$(git rev-parse --verify -q "${old:-none}^{commit}" 2>/dev/null)" || {
			echo "lfrGitRebaseStack: ${branch} has no recorded base commit. Record the old head of ${lower} with worktree-scope.py --set-base <commit>." >&2
			return 1
		}
		if ! git merge-base --is-ancestor "${old}" "refs/heads/${branch}"; then
			echo "lfrGitRebaseStack: the recorded base $(git rev-parse --short "${old}") is not under ${branch}" >&2
			return 1
		fi
		if [ "${old}" = "${new}" ]; then
			echo "${branch}: already on ${lower} ($(git rev-parse --short "${new}"))"
			continue
		fi
		stray=""
		if [ "${force}" = 0 ]; then
			for ref in "refs/heads/${lower}" $(git for-each-ref --format='%(refname)' "refs/remotes/*/${lower}"); do
				git reflog show --format=%H "${ref}" -- 2>/dev/null | command grep -qx "${old}" && stray=none && break
			done
			if [ -n "${stray}" ]; then
				echo "${branch}: base ${old} found in the reflog of ${ref}" >>"${log}"
			else
				stray="$(git cherry "${new}" "${old}" | awk '$1 == "+" { print $2 }')"
				echo "${branch}: base ${old} not in a reflog of ${lower}; git cherry ${new} ${old}: ${stray:-no missing commits}" | tr '\n' ' ' >>"${log}"
				echo >>"${log}"
			fi
			if [ -n "${stray}" ] && [ "${stray}" != none ]; then
				echo "${branch}: STOP, the rebase would drop: ${stray//$'\n'/ }" >>"${log}"
				echo "lfrGitRebaseStack: the base of ${branch} ($(git rev-parse --short "${old}")) is not an old head of ${lower}, and it holds commits that ${lower} does not have. The rebase would drop them:" >&2
				git log --no-walk=unsorted --format='  %h %s' ${stray} >&2
				echo "If they belong to ${branch}, record the old head of ${lower} with worktree-scope.py --set-base <commit>, or run git rebase --onto ${lower} <old head of ${lower}> in its worktree. If ${lower} dropped or changed them on purpose, run lfrGitRebaseStack -f." >&2
				echo "Log: ${log}" >&2
				return 1
			fi
		else
			echo "${branch}: -f, the base check is skipped" >>"${log}"
		fi
		count="$(git rev-list --count "${old}..refs/heads/${branch}")"
		echo "${branch}: replay its ${count} own commit(s) from $(git rev-parse --short "${old}") onto ${lower} ($(git rev-parse --short "${new}"))"
		git log --format='  %h %s' "${old}..refs/heads/${branch}" | tee -a "${log}"
		echo "${branch}: replay ${count} commit(s) from ${old} onto ${lower} ${new}" >>"${log}"
		[ "${dry}" = 1 ] && continue
		wt="$(_lfrGitWorktrees | awk -F '\t' -v b="${branch}" '$2 == b { print $1 }')"
		if [ -z "${wt}" ]; then
			echo "lfrGitRebaseStack: ${branch} is not checked out in a worktree" >&2
			return 1
		fi
		busy="$(_lfrGitWorktreeBusy "${wt}")"
		if [ -n "${busy}" ]; then
			echo "lfrGitRebaseStack: not rebasing ${branch}: ${busy} (${wt})" >&2
			return 1
		fi
		git -C "${wt}" update-index -q --refresh 2>/dev/null
		if ! git -C "${wt}" diff-index --quiet HEAD --; then
			echo "lfrGitRebaseStack: not rebasing ${branch}: uncommitted changes in ${wt}" >&2
			return 1
		fi
		backup="backup/${branch}-pre-stack-${stamp}"
		if ! git branch "${backup}" "refs/heads/${branch}"; then
			echo "lfrGitRebaseStack: cannot create ${backup}, so ${branch} is not rebased" >&2
			echo "${branch}: STOP, cannot create ${backup}" >>"${log}"
			return 1
		fi
		echo "${branch}: backup ${backup} = $(git rev-parse "${backup}")" | tee -a "${log}"
		_lfrStep "Rebase ${branch} onto $(git rev-parse --short "${new}")" git -C "${wt}" rebase --onto "${new}" "${old}" 2>&1 | tee -a "${log}"
		rc="${PIPESTATUS[0]}"
		if [ "${rc}" != 0 ]; then
			echo "${branch}: STOP, rebase exit ${rc}" >>"${log}"
			echo "lfrGitRebaseStack: ${branch} stopped on a conflict in ${wt}. Resolve it and run git rebase --continue there, then record the base with: git config branch.${branch}.lfrScopeBase ${new}, and run lfrGitRebaseStack again." >&2
			echo "To undo instead: git -C ${wt} rebase --abort" >&2
			echo "Log: ${log}" >&2
			return 1
		fi
		git config "branch.${branch}.lfrScopeBase" "${new}"
		echo "${branch}: done, head=$(git rev-parse "refs/heads/${branch}") lfrScopeBase=${new}" >>"${log}"
		moved+="${branch} ${wt} ${backup} ${old}"$'\n'
	done
	if [ "${dry}" = 1 ]; then
		echo "dry run: nothing was rebased" >>"${log}"
		echo "Dry run: nothing was rebased."
		return 0
	fi
	echo "done" >>"${log}"
	echo "Done. Nothing was pushed: force-push each moved branch with --force-with-lease."
	if [ -n "${moved}" ]; then
		echo "To restore a branch, run its two commands:"
		while read -r branch wt backup old; do
			[ -n "${branch}" ] || continue
			echo "  git -C ${wt} reset --hard ${backup} && git config branch.${branch}.lfrScopeBase ${old}"
		done <<<"${moved}"
		echo "When the branches are good, delete the backups: git branch -D \$(git branch --list 'backup/*-pre-stack-${stamp}' --format='%(refname:short)')"
	fi
}

# Update each mirror of the repo of the current directory (see _lfrGitMirrors),
# then sync the team fork. For each "branch:remote" pair: fetch <remote>/master,
# push it to the fork under <branch>, and update the local <branch> to it.
_lfrGitUpdateMirrors() {
	local -a mirrors=()
	local mirror
	while read -r mirror; do
		[ -n "${mirror}" ] && mirrors+=("${mirror}")
	done < <(_lfrGitMirrors)

	local pair branch remote up
	for pair in "${mirrors[@]}"; do
		branch="${pair%%:*}"
		remote="${pair##*:}"
		if [ -z "${branch}" ] || [ -z "${remote}" ] || [ "${branch}" = "${pair}" ]; then
			echo "lfrGitUpdateMaster: bad mirror spec '${pair}' (want branch:remote); skipping." >&2
			continue
		fi
		up="${remote}/master"
		echo "Updating ${branch} from ${up} (no tags)..."
		if ! _lfrStep "Fetch master from ${remote}" git fetch --no-tags "${remote}" master; then
			echo "  fetch from ${remote} failed; skipping ${branch}." >&2
			continue
		fi
		_lfrStep "Push ${up} to the ${branch} of the fork" _lfrGitPushMirror "${branch}" "${up}" "${remote}"
		_lfrStep "Update the local ${branch}" _lfrGitUpdateLocalMirror "${branch}" "${up}"
	done

	if _lfrGitIsEE; then
		echo "Syncing EE fork..."
		lfrGitSyncEE
	else
		echo "Syncing fork..."
		lfrGitSync
	fi
}

# Keep your master mirrors current in one run. The mirrors to maintain are a list
# of "branch:remote" pairs in LFR_GIT_MASTER_MIRRORS (lfr-git.local.conf),
# defaulting to "master:upstream". For each pair: fetch <remote>/master, push it
# to your fork under <branch> (creating the branch on the fork if missing, and
# force-updating with --force-with-lease if the fork diverged), and create or
# update the local <branch> to it (a mirror checked out in a worktree is
# fast-forwarded inside that worktree; see _lfrGitUpdateLocalMirror). So
# "master:upstream" "masterBrian:brian" keeps master and masterBrian current
# together. Then sync the team fork. Then do the same for each other repo of
# LFR_GIT_UPDATE_REPOS. A liferay-portal-ee checkout uses the mirrors of
# LFR_GIT_MASTER_MIRRORS_EE (see _lfrGitMirrors).
#
# With -r, rebase the current branch onto a target once the mirrors are fresh
# (skipped when you are on a master* mirror). With -a, rebase the branch of every
# worktree instead, so it no longer matters which one you run it from (see
# _lfrGitRebaseAll); -p does not combine with it. The target defaults to
# upstream/master; pass a remote (e.g. `brian` -> brian/master) or a branch (e.g.
# `masterBrian`) to rebase onto Brian's line instead. The rebase is skipped when
# the branch already sits on the latest target; -f forces it, and -p (implies -r)
# then force-pushes the rebased branch with --force-with-lease. Only the branch's
# own commits ever move: a branch built on another mirror is cut at its real fork
# point (see _lfrGitRebaseOnto), and -o forces that cut even when it is not needed.
# A dirty working tree does not turn the rebase away: the changes are stashed and
# put back on top of the rebased branch. Not every branch goes to master (see
# _lfrGitSyncTarget): a release backport branch first updates its release, then
# is rebased onto it, and a patch or build patch branch is not rebased at all.
# When the stash reapply conflicts, -p still
# pushes, since the rebase itself succeeded and only the tree is left conflicted;
# the conflict is then repeated after the push output, where it is the last line.
# Args: [-r|--rebase] [-a|--all] [-f|--force-rebase] [-o|--rebase-onto] [-p|--push] [rebase-target].
lfrGitUpdateMaster() {
	local cur a rebase=0 all=0 force_rebase=0 rebase_onto=0 push_branch=0
	local -a pos=()
	for a in "$@"; do
		case "${a}" in
		-h | --help) _lfrGitHelp; return 0 ;;
		-r | --rebase) rebase=1 ;;
		-a | --all) all=1; rebase=1 ;;
		-f | --force-rebase) force_rebase=1; rebase=1 ;;
		-o | --rebase-onto) rebase_onto=1; rebase=1 ;;
		-p | --push) push_branch=1; rebase=1 ;;
		-*) echo "lfrGitUpdateMaster: unknown flag '${a}'." >&2; return 1 ;;
		*) pos+=("${a}") ;;
		esac
	done
	if [ -z "${_LFR_LOG_RUN-}" ]; then
		_LFR_LOG_RUN=1 _lfrLogRun "${_LFR_GIT_LOG_DIR}" update-master lfrGitUpdateMaster "$@"
		return
	fi
	if [ "${all}" = 1 ] && [ "${push_branch}" = 1 ]; then
		echo "lfrGitUpdateMaster: -p force-pushes the current branch only; it does not combine with -a." >&2
		return 1
	fi
	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrGitUpdateMaster: not inside a git repo" >&2
		return 1
	fi
	cur="$(git rev-parse --abbrev-ref HEAD)"

	# Seen by _lfrGitSyncTarget, so that each release is updated once a run.
	local _LFR_GIT_SYNCED_RELEASES="" _LFR_GIT_SYNC_TARGET=""

	_lfrGitUpdateMirrors

	# Then the other repos of LFR_GIT_UPDATE_REPOS (e.g. the liferay-portal-ee
	# checkout), each in a subshell so that the cd does not leak. A repo that
	# shares the git directory of this one is this repo, so it is skipped.
	local common repo
	common="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)"
	for repo in "${LFR_GIT_UPDATE_REPOS[@]}"; do
		if ! git -C "${repo}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
			echo "lfrGitUpdateMaster: '${repo}' of LFR_GIT_UPDATE_REPOS is not a git repo; skipping." >&2
			continue
		fi
		[ "$(cd "${repo}" && cd "$(git rev-parse --git-common-dir)" && pwd -P)" = "${common}" ] && continue
		echo "Updating the mirrors of ${repo}..."
		(cd "${repo}" && _lfrGitUpdateMirrors)
	done

	local target

	if [ "${all}" = 1 ]; then
		_lfrGitRebaseAll "${pos[0]-}" "${force_rebase}" "${rebase_onto}"
		return "$?"
	fi

	# Never rebase a mirror branch itself.
	case "${cur}" in
	master*)
		[ "${rebase}" = 1 ] && echo "On ${cur} (a master mirror); not rebasing it."
		return 0
		;;
	esac

	if [ "${rebase}" != 1 ]; then
		if [ "${#pos[@]}" -gt 0 ]; then
			echo "lfrGitUpdateMaster: rebase target '${pos[0]}' needs -r." >&2
			return 1
		fi
		return 0
	fi

	_lfrGitSyncTarget "${cur}" "${pos[0]-}"
	case "$?" in
	0) target="${_LFR_GIT_SYNC_TARGET}" ;;
	2) return 0 ;;
	*) return 1 ;;
	esac

	# -f (--force-rebase) recreates the commits even when the branch already sits on
	# the target, where a plain `git rebase` no-ops ("up to date"); -o forces the
	# fork-point cut. _lfrGitRebaseOnto applies that cut on its own whenever the branch
	# turns out to be built on another mirror, so -f can no longer drag that
	# mirror's history in as your commits.
	_lfrStep "Rebase ${cur} onto ${target}" _lfrGitRebaseOnto "${cur}" "${target}" "${force_rebase}" "${rebase_onto}"
	case "$?" in
	0) ;;
	2) return 0 ;;
	3) return 1 ;;
	*)
		echo "lfrGitUpdateMaster: rebase stopped (resolve conflicts, then push yourself); skipping -p." >&2
		return 1
		;;
	esac

	# -p: the rebase rewrote history, so force-push the branch to its fork
	# (--force-with-lease, which refuses if the remote moved unexpectedly).
	if [ "${push_branch}" = 1 ]; then
		local push_ref push_remote push_rc
		push_ref="$(git rev-parse --abbrev-ref "${cur}@{push}" 2>/dev/null)"
		case "${push_ref}" in
		*/*) push_remote="${push_ref%%/*}" ;;
		*) push_remote="$(_lfrGitForkRemote)" ;;
		esac
		echo "Force-pushing ${cur} to ${push_remote} (--force-with-lease)..."
		_lfrStep "Push ${cur} to ${push_remote}" git push --force-with-lease "${push_remote}" "${cur}"
		push_rc="$?"

		# The stash can fail to reapply while the rebase itself succeeded, which
		# is why the push still runs: the commits are right and only the working
		# tree is left conflicted. _lfrGitRebaseOnto said so before the push, so
		# the push output has since scrolled it away; repeat it here, where it is
		# the last line and the only thing left to act on.
		if [ -n "$(git ls-files --unmerged)" ]; then
			echo "  ${cur} is left in conflict: your local changes did not reapply cleanly and are kept in stash@{0}. Resolve the conflicts, then git stash drop." >&2
		fi

		return "${push_rc}"
	fi
}

# The remote the release branches and patch tags come from: upstream-ee in a
# liferay-portal-ee checkout that has it, else LFR_GIT_UPSTREAM_REMOTE (default
# upstream). Echoes it; errors when the repo has no such remote.
_lfrGitUpstreamRemote() {
	local caller="${1}" remote="${LFR_GIT_UPSTREAM_REMOTE}"
	if _lfrGitIsEE && git remote get-url upstream-ee >/dev/null 2>&1; then
		remote=upstream-ee
	fi
	if ! git remote get-url "${remote}" >/dev/null 2>&1; then
		echo "${caller}: this repo has no '${remote}' remote (set LFR_GIT_UPSTREAM_REMOTE in ${_lfrGitDir}/lfr-git.local.conf)." >&2
		return 1
	fi
	printf '%s\n' "${remote}"
}

# Update one branch from upstream and push it to your fork: the release branches
# (release-2026.q1) a backport is built on, which you want current before you
# branch off them. The branch defaults to the one you are on, and you do not need
# it locally first, since a branch you do not have is created from upstream here
# (that is the usual case: you fetch a release branch the first time you need it).
#
# It is the same job as a master mirror, so it takes the same route: fetch
# <upstream>/<branch>, push that commit to your fork, and move the local branch to
# it, wherever it is checked out (see _lfrGitUpdateLocalMirror). Which means it is
# a mirror both ways: the local branch is reset to upstream when the two diverged,
# so keep your own work on a branch of its own, never on release-*.
# Args: lfrGitUpdateBranch [branch] [-n|--no-push]
lfrGitUpdateBranch() {
	local a branch="" push=1
	for a in "$@"; do
		case "${a}" in
		-h | --help) _lfrGitHelp; return 0 ;;
		-n | --no-push) push=0 ;;
		-*) echo "lfrGitUpdateBranch: unknown flag '${a}'." >&2; return 1 ;;
		*)
			if [ -n "${branch}" ]; then
				echo "lfrGitUpdateBranch: one branch at a time (got '${branch}' and '${a}')." >&2
				return 1
			fi
			branch="${a}"
			;;
		esac
	done
	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrGitUpdateBranch: not inside a git repo" >&2
		return 1
	fi

	# No branch named: the one you are standing on. A master mirror is
	# lfrGitUpdateMaster's job, which also syncs the fork and can rebase.
	if [ -z "${branch}" ]; then
		branch="$(git rev-parse --abbrev-ref HEAD)"
		if [ "${branch}" = HEAD ]; then
			echo "lfrGitUpdateBranch: HEAD is detached; name the branch to update." >&2
			return 1
		fi
	fi
	case "${branch}" in
	master*)
		echo "lfrGitUpdateBranch: ${branch} is a master mirror; use lfrGitUpdateMaster." >&2
		return 1
		;;
	esac

	local remote up
	remote="$(_lfrGitUpstreamRemote lfrGitUpdateBranch)" || return 1
	up="${remote}/${branch}"

	echo "Updating ${branch} from ${up} (no tags)..."
	if ! _lfrStep "Fetch ${branch} from ${remote}" git fetch --no-tags "${remote}" "${branch}"; then
		echo "  ${remote} has no branch ${branch}; nothing to update." >&2
		return 1
	fi
	if ! git rev-parse --verify -q "${up}" >/dev/null 2>&1; then
		echo "  fetched ${branch} but ${up} does not exist; check remote.${remote}.fetch." >&2
		return 1
	fi

	_lfrStep "Update the local ${branch}" _lfrGitUpdateLocalMirror "${branch}" "${up}"
	[ "${push}" = 1 ] && _lfrStep "Push ${up} to the ${branch} of the fork" _lfrGitPushMirror "${branch}" "${up}" "${remote}"
	return 0
}

# Check out a tag on a local branch: the patch versions (2026.q1.8) and fix packs
# (fix-pack-de-85-7010) a backport branches off. The tag is fetched from upstream
# into FETCH_HEAD, so you do not need it locally first, and a tag you do have is
# refreshed from upstream rather than trusted.
#
# The branch defaults to the tag's name, and an existing branch of that name is
# checked out as it is rather than moved, since it is yours by then and may carry
# the commits you already cherry-picked. Then it is pushed to your fork with -u, so
# a later plain `git push` goes to the right place.
# Args: lfrGitCheckoutTag <tag> [branch] [-n|--no-push]
lfrGitCheckoutTag() {
	local a tag="" branch="" push=1
	for a in "$@"; do
		case "${a}" in
		-h | --help) _lfrGitHelp; return 0 ;;
		-n | --no-push) push=0 ;;
		-*) echo "lfrGitCheckoutTag: unknown flag '${a}'." >&2; return 1 ;;
		*)
			if [ -z "${tag}" ]; then
				tag="${a}"
			elif [ -z "${branch}" ]; then
				branch="${a}"
			else
				echo "lfrGitCheckoutTag: too many arguments (want <tag> [branch])." >&2
				return 1
			fi
			;;
		esac
	done
	if [ -z "${tag}" ]; then
		echo "lfrGitCheckoutTag: name the tag to check out, e.g. lfrGitCheckoutTag 2026.q1.8" >&2
		return 1
	fi
	if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "lfrGitCheckoutTag: not inside a git repo" >&2
		return 1
	fi

	local remote
	remote="$(_lfrGitUpstreamRemote lfrGitCheckoutTag)" || return 1
	branch="${branch:-${tag}}"

	# Fetch the one tag ref into FETCH_HEAD: no destination refspec, so no local tag
	# is written, and --no-tags keeps git from dragging in every other tag that
	# points into the history it just downloaded.
	echo "Fetching ${tag} from ${remote}..."
	if ! _lfrStep "Fetch the tag ${tag} from ${remote}" git fetch --no-tags "${remote}" "refs/tags/${tag}"; then
		echo "  ${remote} has no tag ${tag}." >&2
		return 1
	fi

	local tag_commit branch_commit
	tag_commit="$(git rev-parse FETCH_HEAD)" || return 1

	# Every ref here is spelled out as refs/heads/<branch>, and the switch is
	# `git switch` rather than `git checkout`, because the branch is normally named
	# after the tag and the repo already holds that tag (79k of them in
	# liferay-portal-ee): a bare name resolves to the TAG first (rev-parse tries
	# refs/tags before refs/heads), and `git checkout <name>` warns that the refname
	# is ambiguous. `git switch` only ever resolves a branch.
	if git show-ref --verify -q "refs/heads/${branch}"; then
		branch_commit="$(git rev-parse "refs/heads/${branch}")"
		if [ "${branch_commit}" != "${tag_commit}" ]; then
			echo "  ${branch} already exists at $(git rev-parse --short "${branch_commit}"), not at ${tag} ($(git rev-parse --short "${tag_commit}")); checking it out as it is." >&2
			echo "  (to put it back on the tag: git reset --hard ${tag_commit})" >&2
		fi
		if [ "$(git symbolic-ref -q HEAD)" = "refs/heads/${branch}" ]; then
			echo "  already on ${branch}."
		else
			_lfrStep "Check out ${branch}" git switch "${branch}" || return 1
		fi
	else
		echo "  branching ${branch} off ${tag}..."
		_lfrStep "Check out ${branch} from ${tag}" git switch -c "${branch}" "${tag_commit}" || return 1
	fi

	if [ "${push}" = 1 ]; then
		local push_remote
		push_remote="$(_lfrGitPushRemote "${branch}" "${remote}")"
		echo "  pushing ${branch} to ${push_remote}..."
		_lfrStep "Push ${branch} to ${push_remote}" git push -u "${push_remote}" "refs/heads/${branch}:refs/heads/${branch}"
	fi
}

# Short aliases.
lfrgc() { lfrGitClean "$@"; }
lfrgcd() { lfrGitCleanDry "$@"; }
lfrgs() { lfrGitSync "$@"; }
lfrgse() { lfrGitSyncEE "$@"; }
lfrgr() { lfrGitRebase "$@"; }
lfrgro() { lfrGitRebaseOnto "$@"; }
lfrgrs() { lfrGitRebaseStack "$@"; }
lfrgum() { lfrGitUpdateMaster "$@"; }
lfrgub() { lfrGitUpdateBranch "$@"; }
lfrgct() { lfrGitCheckoutTag "$@"; }
