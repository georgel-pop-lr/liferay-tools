#!/bin/bash
#
# Git reference-transaction hook. It writes one line to LfrGit/logs/ref-changes.log
# for each branch or tag change that can lose commits:
#
# - delete: git branch -D, git tag -d, lfrWorktreeRemove,
# - rename: git branch -m (the old name),
# - move: a change that is not a fast-forward (reset --hard, commit --amend,
#   rebase, branch -f, tag -f),
# - push-delete: git push --delete (the remote-tracking ref).
#
# A commit and a fast-forward are not logged. git stash drop and git stash clear
# run no transaction, so this hook cannot see them.
#
# Install it in a clone (the worktrees of the clone share it):
#
#	ln -s /media/georgelpop/Data/liferay/repos/lfrTools/LfrGit/ref-changes-hook.sh \
#		<clone>/.git/hooks/reference-transaction
#
# A line has tab-separated fields: time, action, repo, ref, old, new, command.
# To get a deleted branch back: git branch <name> <old>. Git keeps the commits
# until git gc prunes them, about 2 weeks after the delete.

state="${1}"

[ "${state}" = prepared ] || [ "${state}" = committed ] || [ "${state}" = aborted ] || exit 0

log="${LFR_REF_CHANGES_LOG:-$(dirname "$(readlink -f "${0}")")/logs/ref-changes.log}"
git_dir="$(git rev-parse --absolute-git-dir 2>/dev/null)" || exit 0
pending="${git_dir}/lfr-ref-changes.${PPID}"

if [ "${state}" = aborted ]; then
	rm -f "${pending}"

	exit 0
fi

command="$(tr '\0' ' ' < "/proc/${PPID}/cmdline" 2>/dev/null)"

case "${command}" in
	*" pack-refs"* | *" gc"* | *" maintenance"* | *" fetch"* | *" clone"*)
		exit 0
		;;
esac

zero="0000000000000000000000000000000000000000"

if [ "${state}" = prepared ]; then

	# Read the old commit now: in the committed state git gives zeros for a
	# change that did not name the old value.

	while read -r old new ref; do
		case "${ref}" in
			refs/heads/* | refs/tags/*) ;;
			refs/remotes/*)
				case "${command}" in
					*" push "*) ;;
					*) continue ;;
				esac
				;;
			*) continue ;;
		esac

		old="$(git rev-parse --verify --quiet "${ref}")" || continue

		[ "${old}" = "${new}" ] && continue

		echo "${old} ${new} ${ref}" >> "${pending}"
	done

	exit 0
fi

[ -f "${pending}" ] || exit 0

mkdir -p "$(dirname "${log}")"

repo="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")"

while read -r old new ref; do
	if [ "${new}" = "${zero}" ] || [ "${new}" = "${zero}${zero:0:24}" ]; then
		action=delete

		[[ "${ref}" = refs/remotes/* ]] && action=push-delete

		[[ " ${command} " =~ \ branch\ (.*\ )?(-m|-M|--move)\  ]] && action=rename
	elif git merge-base --is-ancestor "${old}" "${new}" 2>/dev/null; then
		continue
	else
		action=move
	fi

	line="$(printf '%s\t%s\t%s\t%s\t%s' "${action}" "${repo}" "${ref}" "${old}" "${new}")"

	# A packed ref is deleted in two transactions of the same command.

	tail -n 5 "${log}" 2>/dev/null | cut -f 2-6 | command grep -qxF "${line}" && continue

	printf '%s\t%s\t%s\n' "$(date '+%F %T')" "${line}" "${command% }" >> "${log}"
done < "${pending}"

rm -f "${pending}"
