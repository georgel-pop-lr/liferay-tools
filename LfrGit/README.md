# LfrGit

Liferay git helpers: a safe `git clean`, fork sync from upstream, keeping your
master mirrors current, and rebasing your branch onto one of them without
dragging the other's history along. Loaded as shell functions via the root
`lfrTools.sh`.

## Per-user config

Copy the example and set your team's fork org (gitignored, so it stays local):

```bash
cp lfr-git.local.conf.example lfr-git.local.conf
# edit LFR_GIT_FORK_ORG
```

| Variable | Meaning | Default |
| --- | --- | --- |
| `LFR_GIT_FORK_ORG` | Your team's fork org on GitHub | (required for sync) |
| `LFR_GIT_UPSTREAM_ORG` | Upstream org to sync from | `liferay` |
| `LFR_GIT_UPSTREAM_REMOTE` | Remote `lfrGitUpdateBranch` and `lfrGitCheckoutTag` take release branches and patch tags from. A liferay-portal-ee checkout with an `upstream-ee` remote uses `upstream-ee`, and pushes a branch with no push remote to `origin-ee` | `upstream` |
| `LFR_GIT_MASTER_MIRRORS` | Master mirrors `lfrGitUpdateMaster` keeps current, as `branch:remote` pairs | `("master:upstream")` |
| `LFR_GIT_REBASE_MAX` | Most commits a rebase may replay before it is refused, when another author wrote one of them | `100` |
| `LFR_GIT_REBASE_ALL_EXCLUDE` | Branches `lfrGitUpdateMaster -a` leaves alone, as glob patterns | `("KEEP-*")` |

## Commands

| Command | Short | What it does |
| --- | --- | --- |
| `lfrGitCleanDry` | `lfrgcd` | Preview what `git clean` would remove. Run this first. |
| `lfrGitClean` | `lfrgc` | Remove untracked and ignored files, keeping `*.iml`, `.idea`, and your `app.server.$USER.properties`, `build.$USER.properties`, and `test.$USER.properties`. | Each run writes a log to `LfrGit/logs/<worktree>/<worktree>_clean_<time>.log` with each removed file, deleted after 30 days.
| `lfrGitSync [org]` | `lfrgs` | `gh repo sync <org>/liferay-portal --source <upstream>/liferay-portal`. `org` defaults to `LFR_GIT_FORK_ORG`. |
| `lfrGitSyncEE [org]` | `lfrgse` | Same for `liferay-portal-ee` master. |
| `lfrGitRebase [N]` | `lfrgr` | `git rebase -i HEAD~N` (N defaults to 20). |
| `lfrGitRebaseOnto [target]` | `lfrgro` | Replay only the current branch's own commits onto `target` (default `upstream/master`), dropping the mirror history it was rebased onto in between. The fix for a branch that ended up on `masterBrian` and belongs on `master`. Local changes are stashed and put back on top. Updates no mirror and syncs no fork. It uses the same base rules as `lfrGitUpdateMaster -r` (see "Release and patch branches"): a release branch goes only onto its release, and a patch or build patch branch is not rebased. |
| `lfrGitRebaseStack [-n] [-f]` | `lfrgrs` | Rebase each pull of a stack (`git config branch.<b>.lfrStack`, set with `worktree-scope.py --set-stack`) onto the new head of the pull below it. It uses `git rebase --onto` from the base in `lfrScopeBase`, then records the new base. Use it, not a plain rebase, when a lower pull changed: a plain rebase replays the old copies of its commits. `-n` only lists the commits. It pushes nothing. It replays only the commits above `lfrScopeBase`. If that base is not an old head of the pull below and holds commits that the pull below does not have, it stops and lists them, since the rebase would drop them. `-f` rebases all the same. Before each rebase it saves the old head in `backup/<branch>-pre-stack-<time>` and prints the restore commands. Each run writes a log in `LfrGit/logs/<worktree>/<worktree>_rebase-stack_<time>.log`, deleted after 30 days. |
| `lfrGitUpdateMaster [-r] [-a] [-f] [-o] [-p] [rebase-target]` | `lfrgum` | Update each mirror configured in `LFR_GIT_MASTER_MIRRORS` from its `<remote>/master` (e.g. `master` from upstream, `masterBrian` from brian) and sync the team fork; `-r` rebases the current branch onto a target (default `upstream/master`, or pass a remote/branch), `-a` rebases the branch of every worktree instead (implies `-r`, not with `-p`), `-f` forces the rebase (implies `-r`), `-o` cuts at the branch's own fork point (implies `-r`), `-p` force-pushes it after (implies `-r`). A target without `-r` is an error. The base of the branch can change the target or stop the rebase: see "Release and patch branches". Local changes are stashed and put back around the rebase. | Each run writes a log to `LfrGit/logs/<worktree>/<worktree>_update-master_<time>.log` with each branch it moved, deleted after 30 days.
| `lfrGitUpdateBranch [branch] [-n]` | `lfrgub` | Update one branch (e.g. `release-2026.q1`) from upstream and push it to your fork. The branch defaults to the one you are on, and is created locally when you do not have it. `-n` skips the push. |
| `lfrGitCheckoutTag <tag> [branch] [-n]` | `lfrgct` | Check out a tag (e.g. `2026.q1.8`, `fix-pack-de-85-7010`) on a local branch: fetch the tag from upstream, branch off it, push the branch to your fork. The branch defaults to the tag's name and is reused when it exists. `-n` skips the push. |

`lfrGitSync`/`lfrGitSyncEE` take an optional fork org to sync a different fork
than the configured `LFR_GIT_FORK_ORG`, e.g. `lfrGitSync my-other-org`.

`lfrGitUpdateMaster` keeps your master mirrors current in one run. The mirrors
are the `branch:remote` pairs in `LFR_GIT_MASTER_MIRRORS` (default
`("master:upstream")`), so `("master:upstream" "masterBrian:brian")` maintains
both `master` and `masterBrian`. A `liferay-portal-ee` checkout uses
`LFR_GIT_MASTER_MIRRORS_EE` (default `("master:upstream-ee")`, or
`("master:upstream")` if it has no `upstream-ee`), so each clone updates master
from its own repo.

1. For each configured `branch:remote` pair (e.g. `master:upstream`,
   `masterBrian:brian`): fetch `<remote>/master` (no tags), push it to the
   branch's push remote (its `@{push}` remote, falling back to `origin`) under
   `<branch>` (creating the branch on the fork if missing, and forcing with
   `--force-with-lease` if the fork diverged because the source rewrote master),
   and update the local `<branch>` to it, wherever it is checked out:
   - not checked out anywhere: the ref is moved straight to the target, even
     when it has diverged (a mirror is a pure copy, so a divergence is the
     source's own rewritten history, and it is reset to the target).
   - checked out here: fast-forwarded in place, so your files move with it.
   - checked out in another worktree: the fast-forward runs *inside* that
     worktree (`git -C <worktree> merge --ff-only`), so its ref, index, and files
     move together. Moving the ref from here instead would leave that worktree's
     HEAD on the new commit with the old files, i.e. every changed file showing up
     as a local modification, which is why git refuses it outright.

   So a mirror ends up current no matter which worktree you run from. Two cases
   are still left for you, both reported, and only where the mirror is checked
   out: the source rewrote master (the checked-out mirror has diverged, and only
   a `reset --hard` fixes it, which drops commits), and a fast-forward git itself
   refuses because local changes in that worktree are in the way. Unrelated
   local edits there are fine and are carried across.
2. Sync the team fork: `lfrGitSync`, or `lfrGitSyncEE` when the repo's remotes
   point at `liferay-portal-ee` (detected by remote, not folder name).
3. With `-r`/`--rebase`, rebase the current branch onto a target, skipped when you
   are on a `master*` mirror. The target defaults to `upstream/master`; pass a
   remote (e.g. `lfrGitUpdateMaster -r brian` -> `brian/master`) or a branch (e.g.
   `lfrGitUpdateMaster -r masterBrian`) to rebase onto Brian's line instead. The
   rebase is skipped when the branch already sits on the latest target;
   `-f`/`--force-rebase` forces it, and `-p`/`--push` (implies `-r`) then
   force-pushes the rebased branch with `--force-with-lease`. A dirty working
   tree does not turn the rebase away any more: see below. Every rebase names the
   branch and the worktree it moves (`Rebasing LPD-12345 in
   liferay-portal-LPD-12345 onto upstream/master...`), since `-r` only ever
   touches the worktree you run it from.
4. With `-a`/`--all`, rebase the branch of every worktree onto the target instead
   of the current one alone, so it no longer matters where you run it. The
   worktree you run it from is handled exactly as `-r` handles it. Any other
   worktree may have someone at work in it, so it is only touched when that is
   safe: it is skipped when it has uncommitted changes to tracked files (another
   worktree's changes are never stashed), and a rebase that conflicts there is
   aborted, leaving the branch as it was. Everywhere, a worktree is skipped when
   it is on a detached HEAD or a `master*` mirror, when its branch matches
   `LFR_GIT_REBASE_ALL_EXCLUDE` (default `("KEEP-*")`), when it is missing on
   disk, or when a rebase, merge, cherry-pick, revert, bisect or index lock is
   under way there. The run ends with one line per worktree (`rebased`,
   `current`, `skipped`, `refused`, `stopped` or `aborted`, with the reason) and
   returns 1 when any rebase did not go through. `-p` is refused with `-a`, since
   force-pushing every branch at once is not something to do by accident.

## Release and patch branches

Before `-r`, `-a`, or `lfrGitRebaseOnto` rebases a branch, it finds the base of
the branch (`_lfrGitBranchBase`). It uses the first rule that matches:

| Order | Rule | Example | Base |
|---|---|---|---|
| 1 | The name ends with `-release-<x>` | `LPD-1-release-2026.q1` | release `release-2026.q1` |
| 2 | The name ends with `-7.N.x` or `-7.N.x-private` | `LPS-1-7.3.x` | release `7.3.x` |
| 3 | `fix-pack` is in the name | `LPP-1-fix-pack-fix-301919220` | patch |
| 4 | The branch merges a `fix-pack-` tag (a build patch) | | patch |
| 5 | An update, fix pack, or GA tag is at most `LFR_GIT_REBASE_MAX` first-parent commits back | `2025.q1.22`, `7.4.13-u88`, `fix-pack-dxp-36-7310`, `7.3.10-ga1` | patch |
| 6 | More than `LFR_GIT_REBASE_MAX` commits off master, and a `7.N.x` or `release-YYYY.qN` branch leaves at most that many | `7.3.x_LPS-151965` | that release |
| 7 | All other branches | `LPD-12345` | master |

The tag patterns of rule 5 are the bases that Patcher Portal builds on
(`getLiferayVersion` in `liferay-faster-deploy/patcher/patcher.js`).

- **Master:** the rebase goes onto the target, as the steps above say.
- **Release:** the release branch is updated first, as `lfrGitUpdateBranch`
  does, one time in each run. Then the branch is rebased onto
  `upstream/<release>`. A target that is not that release is refused.
- **Patch:** the branch is not rebased and not synced. `-r` prints the reason
  and returns 0. `-a` reports `skipped ... a patch or build patch branch`.

Rules 1 to 4 take some milliseconds, rule 5 about 1 second, and rule 6 about
8 seconds. Rule 6 runs only when the name does not tell
the base.

## Release branches and patch tags

The two refs a backport is built on, each in one command instead of the fetch
plus checkout dance, and neither one needing you to have the ref locally first:

```bash
lfrgub release-2026.q1        # update the release branch, push it to your fork
lfrgct 2026.q1.8              # branch off the patch tag and check it out
lfrgct fix-pack-de-85-7010 LPD-94368-fix-pack-de-85-7010
```

`lfrGitUpdateBranch` is `lfrGitUpdateMaster` for one ordinary branch: it fetches
`upstream/<branch>` (no tags), moves the local branch to it wherever that branch
is checked out, and pushes the fetched commit to your fork. Without an argument
it takes the branch you are standing on; a `master*` mirror is refused and sent
to `lfrGitUpdateMaster`, which also syncs the fork and can rebase. A branch you
do not have locally is created from upstream, which is the usual case the first
time you touch a release branch.

It treats the branch as a pure mirror, so a local `release-*` that has diverged
is reset to upstream. Keep your own commits on a branch of their own.

`lfrGitCheckoutTag` fetches the one tag ref into `FETCH_HEAD` (writing no local
tag), branches off it, and pushes that branch to your fork with `-u`, so a later
plain `git push` lands in the right place. The branch is named after the tag
unless you name it. An existing branch of that name is checked out as it is,
never moved, since by then it carries the commits you cherry-picked; when it is
no longer at the tag you get told, with the `git reset --hard <sha>` that would
put it back.

Both refuse a missing ref (`upstream has no branch release-nope`), and `-n` /
`--no-push` does the local half only.

Every ref inside `lfrGitCheckoutTag` is spelled `refs/heads/<branch>`, and it
switches with `git switch` rather than `git checkout`, because the branch is
normally named after the tag and the tag is already in the repo (79313 of them
in `liferay-portal-ee`). A bare name resolves to the tag first, since
`git rev-parse` tries `refs/tags` before `refs/heads`: that made `git push -u
origin <name>` fail outright with "matches more than one", and made
`git checkout <name>` warn that the refname is ambiguous.

## Only your own commits ever move

`git rebase <target>` always cuts at `merge-base(target, HEAD)`, and that is the
wrong cut for a branch you once rebased onto a different mirror. `masterBrian`
runs hundreds of commits ahead of `upstream/master`, so a branch built on it has
all of those sitting between `upstream/master` and your work:

- `-r` alone saw `upstream/master` was already an ancestor and reported
  `nothing to rebase`, leaving the branch on Brian's line.
- `-r -f` took the same cut and replayed *every* commit after it, rewriting
  hundreds of other people's commits under your name.

So the rebase now finds where the branch really forked: the fork point among all
configured mirrors that leaves the fewest commits to replay. When that differs
from `merge-base(target, HEAD)`, it cuts there with `--onto`, and only your own
commits land on the target. `-o`/`--rebase-onto` forces that cut, and
`lfrGitRebaseOnto` does it on its own without touching the mirrors.

## Local changes ride along the rebase

git refuses a rebase outright while the tree is dirty (`cannot rebase: You have
unstaged changes`), which used to end the run after the mirrors were already
updated. The rebase now stashes those changes and puts them back, with
`--autostash`. Three endings, each reported:

- The rebase applies and the changes reapply: they are back on top of the
  rebased branch, staged or unstaged exactly as you left them.
- The rebase applies but the changes collide with what came in: they stay in
  `stash@{0}` and the conflict markers are in your tree. Resolve them, then
  `git stash drop`.
- The rebase itself conflicts: the changes are held in the rebase's own
  autostash, which `git stash list` does not show. Finishing the rebase restores
  them, and so does `git rebase --abort`.

Untracked files are neither stashed nor ever in the way.

In the middle case `-p` still force-pushes. The rebase succeeded, so the commits
are the same ones a clean tree would have produced and only the working tree is
conflicted, and holding the push back would leave the branch rebased locally and
stale on the fork. The push output scrolls the warning away, so it is printed
again as the last line: which branch is in conflict, and that the changes are in
`stash@{0}`.

As a backstop, a rebase that would replay more than `LFR_GIT_REBASE_MAX` commits
(default 100) is refused with the command to inspect them, when another author
wrote one of them: that means the fork point is probably wrong. A branch whose
commits are all yours (author email equal to `git config user.email`) always
passes. Raise the variable for a run that genuinely needs it.

List your mirrors in `LFR_GIT_MASTER_MIRRORS`; each is created if missing (locally,
tracking `<remote>/master`, and on your fork), so a fresh clone just needs the
config. A pair whose fetch fails (missing remote, network) is skipped with a
note, as is a malformed pair (anything not `branch:remote`).

Every command accepts `-h`/`--help` and prints this module's usage.

`lfrGitClean` and `lfrGitCleanDry` accept extra `git clean` arguments, e.g.
`lfrGitClean modules/apps/some-app`.

## The ref change log

`ref-changes-hook.sh` is a Git `reference-transaction` hook. It writes one line
to `LfrGit/logs/ref-changes.log` for each branch or tag change that can lose
commits. Git runs it for each tool and for each command that you type.

| Action | Example |
| --- | --- |
| `delete` | `git branch -D`, `git tag -d`, `lfrWorktreeRemove` |
| `rename` | `git branch -m` (the old name) |
| `move` | a change that is not a fast-forward: `reset --hard`, `commit --amend`, `rebase`, `branch -f` |
| `push-delete` | `git push --delete` (the remote-tracking ref) |

A line has tab-separated fields: the time, the action, the repo, the ref, the
old commit, the new commit, and the git command. To get a deleted branch back,
run `git branch <name> <old commit>`. Git keeps the commits until `git gc`
prunes them, about 2 weeks after the delete. The log is not deleted after 30
days.

The hook does not log a commit, a fast-forward, `fetch`, `clone`, `gc`, or
`pack-refs`. `git stash drop` and `git stash clear` run no transaction, so the
hook cannot see them.

Each new clone gets the hook from the Git template (`init.templateDir =
~/.config/git/template` in `~/.gitconfig`, kept in dev-config). For a clone that
is older than the template, link it by hand. The worktrees of a clone use the
hook of the clone. If the Data drive is not mounted, the link is broken and Git
skips the hook with no error.

```bash
ln -s /media/georgelpop/Data/liferay/repos/lfrTools/LfrGit/ref-changes-hook.sh \
	<clone>/.git/hooks/reference-transaction
```
