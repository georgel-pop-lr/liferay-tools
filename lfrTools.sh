# lfr.sh - single entry point for every Liferay tool under this folder.
#
# Source this one file from your shell rc. It loads every lfr-*.sh tool from
# each tool subfolder (LfrRepos, LfrCache, ...), defining their functions
# (lfrRepos, lfrWorktree, lfrCache, ...). It must be sourced, not executed, so
# the functions and their `cd`s land in your current shell:
#
#     source /path/to/liferay-tools/lfrTools.sh
#
# Each tool keeps living in its own folder. Drop a new lfr-<name>.sh in any
# subfolder and it gets picked up automatically. A folder's own lfr.sh
# aggregator is skipped (only lfr-<name>.sh files are loaded).

_lfr_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Kept (not unset below) so lfrReload can re-source this file by path.
_lfrToolsEntry="${_lfr_root}/$(basename "${BASH_SOURCE[0]}")"

for _lfr_script in "${_lfr_root}"/*/lfr-*.sh; do
	[ -r "${_lfr_script}" ] && . "${_lfr_script}"
done

unset _lfr_root _lfr_script

# lfrReload - pick up edits to any lfr-*.sh in the shell you are already in, so
# changing a tool does not cost a new terminal or an `exec bash` (which would
# throw away the shell's state). Re-sourcing redefines every function, so a
# function you DELETED from a file stays defined until the shell restarts.
lfrReload() {
	. "${_lfrToolsEntry}" || return 1
	echo "lfrTools reloaded from ${_lfrToolsEntry}"
}

lfrrl() { lfrReload; }

# lfrTools - explain the tool commands loaded by this entry point.
lfrTools() {
	cat <<-'EOF'
		Liferay helper commands. Run any with -h (or --help) for details.

		Repos and worktrees
		  lfrRepos              jump to a Liferay repo (picker, or by name)
		  lfrWorktree           create a git worktree + branch for a ticket,
		                        wired to its own bundle, offering the IntelliJ
		                        project at the end; copies the built bundle of
		                        a clean source clone (LFR_WORKTREE_SOURCES)
		  lfrWorktreePull       make a worktree with the branch of a pull (a link,
		                        owner/repo#n, or a team fork number)
		  lfrWorktreeCopyBundle give an existing worktree the built bundle of a
		                        source clone, keeping its database
		  lfrWorktreeRename     rename a worktree, its branch, its bundle, its
		                        database and IntelliJ's project, all in place
		  lfrWorktreeRemove     remove a worktree, its branch, its bundle, and
		                        IntelliJ's project state (--keep-bundle keeps it)
		  lfrWorktreeIdeaClean  make IntelliJ forget projects that are gone
		                        (lfrWorktreeIdeaCleanDry previews it, --install
		                        runs it each 10 minutes)
		  lfrWorktreeIdeaGradleStop  stop the Gradle daemons of a closed IntelliJ
		                        (--install runs it each 10 minutes)
		  lfrWorktreeIdeaInit   give a worktree the IntelliJ project (and the debug
		                        profiles) a clone already has, then list it in
		                        IntelliJ's recent projects (--redo replaces the
		                        project, --recent only lists it again)
		  lfrShare              point a repo at an already-built bundle (no rebuild)

		Server bundle
		  lfrBundles    start or stop a Liferay server (toggle); show status;
		                cd to a bundle; run its database upgrade tool
		  lfrRunBundle  same as lfrBundles (so is lfrBundle, its old name)
		  lfrBundlesLog  pick a bundle, then follow its liferay log
		                 (lfrBundleLog is the same)

		Build
		  lfrAntAll     run `ant all`, guarded (running server, shared bundle, one at a time,
		                changed modules built first)
		  lfrAntAllNeeded    say whether this repo needs `ant all`, and what to do
		  lfrAntAllPrecheck  build only the modules the branch changes
		  lfrDeployHead      show the build commit and each deploy after it
		                     (check: does the bundle hold HEAD for each module;
		                     install: put the Gradle and Ant deploy hooks in)
		  lfrUndeploy        put the jar of the build back for a deployed module
		  lfrCache      share one Gradle build cache across repos/worktrees

		Git
		  lfrGitClean       delete untracked/ignored files (keep IDE + your props)
		  lfrGitCleanDry    preview what lfrGitClean would delete
		  lfrGitSync        sync your team fork's master from upstream
		  lfrGitSyncEE      same, for liferay-portal-ee
		  lfrGitRebase      interactive rebase over the last N commits
		  lfrGitRebaseOnto  replay only this branch's own commits onto a target,
		                    dropping the mirror history it was rebased onto
		  lfrGitRebaseStack  rebase each pull of a stack onto the new head of
		                     the pull below it
		  lfrGitUpdateMaster  refresh master mirrors, optionally rebase your branch
		                      (-r) or the branch of every worktree (-a)
		  lfrGitMerged        say for each ticket key if it is in master (fetches
		                      upstream and brian first)
		  lfrGitUpdateBranch  update one branch (release-2026.q1) from upstream
		                      and push it to your fork
		  lfrGitCheckoutTag   check out a tag (2026.q1.8) on a local branch

		Code
		  lfrCodeView   pick a commit (or your local changes) and diff it, or view a file:line

		Claude
		  lfrSummary    start a new Claude session from an auto summary of an
		                idle session (lists them, then you pick one)

		Team
		  lfrTeamTops   rank the team in a window of dates (2026-01-01..2026-12-31)
		                by LPP tickets, fires, tickets, pulls, lines, and commits

		Pull requests
		  lfrPulls      the four queues a pull travels: yours on the Brian
		                mirror, your team's fork, your own fork, and your EE
		                backports. Name a team or user for theirs (lfrPulls
		                frontend), or a login where mine goes to ask the same
		                question about them; also one ticket's pulls (lfrPulls
		                LPD-12345), the team list (lfrPulls teams), and
		                per-month stats
		  lfrPullsBump  resend an open pull of yours on the Brian mirror as
		                a new pull, back at the top of the queue (asks first)
		  lfrPullsTriage  give a reviewer to each open pull of the team fork
		                that has none; it shows each pull link with its
		                proposed reviewer to accept, change, or skip (s),
		                then it applies after a y, and offers a worktree
		                for each pull that you assigned to yourself
		  lfrPullsTriageWorktree  show or set that offer: ask (the
		                default), on (create it, no question), or off

		These tools
		  lfrReload     re-source lfrTools.sh, so edits to any tool take effect
		                in this shell (no new terminal needed)

		Every command has a short alias: lfrr, lfrw, lfrwp, lfrwn, lfrwr, lfrwcb, lfrs, lfrb, lfrrb, lfrbl,
		lfraa, lfrc, lfrcv, lfrp, lfrgc, lfrgcd, lfrgs, lfrgse, lfrgr, lfrgro, lfrgrs,
		lfrgum, lfrgub, lfrgct, lfrpb, lfrptr, lfrptrw, lfrtt, lfrrl. Six expand to an lfrPulls subcommand:
		lfrpw (week), lfrps (stats), lfrpt (ticket), lfrpf (a team or user's
		fork), lfrpe (EE backports), lfrpteams (the team list).
	EOF
}
