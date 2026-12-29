# LfrRepos tools

A small set of shell functions for working with Liferay git repos scattered
across more than one root directory. `lfrRepos` (short alias `lfrr`) jumps between
clones without typing full paths; `lfrWorktree` (short alias `lfrw`) spins up a
worktree for a branch (new off a base ref, or an existing one checked out),
wired to a bundle and database of its own, `lfrWorktreeRename` (short alias
`lfrwn`) moves all of that to another branch name when the ticket turns out to
be a different one, and `lfrWorktreeRemove` (short alias `lfrwr`) takes all
three away again, IntelliJ's project state included.

Both load via the top-level `lfrTools.sh` aggregator (see the repo's top-level
README). They are shell functions, so they must be sourced, not executed: a
script runs in a subshell and its `cd` would not reach your interactive shell.

## Contents

| File | Purpose |
|---|---|
| `lfr-repo.sh` | Defines the `lfrRepos` switcher and its tab-completion. |
| `lfr-worktree.sh` | Defines the `lfrWorktree` creator, `lfrWorktreePull` for the worktree of a pull, the `lfrWorktreeRename` renamer, the `lfrWorktreeRemove` remover, `lfrWorktreeCopyBundle` for giving an existing worktree a built bundle, `lfrWorktreeIdeaClean` for IntelliJ leftovers, `lfrWorktreeIdeaGradleStop` for the Gradle daemons of a closed IntelliJ, and `lfrWorktreeIdeaInit` for giving a worktree an IntelliJ project. |

The repo list, picker, and per-user config live in the shared module
`../LfrCommon/lfr-repo-list.sh` (config in `../LfrCommon/repos.local.conf`),
since `lfrCache` reuses the same picker. `lfr-worktree.sh` also uses
`_lfrRepoBundleDir` from `../LfrBuild/lfr-ant.sh` to resolve a worktree's
bundle, so LfrBuild must be loaded too (the aggregator loads everything).

## Setup

1. Source the top-level aggregator from your shell rc (it defines `lfrRepos`,
   `lfrWorktree`, and the other tools):

   ```bash
   source /path/to/liferay-tools/lfrTools.sh
   ```

2. Create your per-user config from the example and edit it (in `LfrCommon`):

   ```bash
   cp ../LfrCommon/repos.local.conf.example ../LfrCommon/repos.local.conf
   ```

   Set `LFR_REPO_ROOTS` (the directories scanned, in listing order),
   `LFR_REPO_PRIORITY` (name prefixes sorted first in each root of the picker), and the
   `LFR_WORKTREE_*` defaults. The file is gitignored, so your paths stay local.
   When it is missing, the scripts fall back to built-in defaults.

3. (Optional) Install `fzf` for the fuzzy picker. Without it, the numbered menu
   still works.

## Commands

### `lfrRepos`: jump between repos

Scans each directory in `LFR_REPO_ROOTS` for immediate subdirectories that
contain a `.git` entry, then `cd`s into the one you pick. When
[`fzf`](https://github.com/junegunn/fzf) is installed it drives an interactive
fuzzy picker; otherwise it falls back to a numbered `select` menu. Each entry
shows the branch it has checked out and its root in parentheses, so repos that
share a name across roots (such as two `liferay-portal` clones) stay
distinguishable, and a worktree sitting on a branch other than the one its
directory is named after is visible before you jump into it.

```
liferay-portal-LPD-98055    @LPD-100568   (/media/georgelpop/Data/liferay/repos)
```

The branch is part of what the picker searches, so `lfrRepos LPD-100568` finds
the checkout above. A query that matches exactly one repo *name* still wins
outright, so `lfrRepos master` goes to the `masterBrian` clone rather than
opening a picker over every repo parked on `master`.

| Invocation | Behavior |
|---|---|
| `lfrRepos` | Open the picker over every repo in all roots. |
| `lfrRepos <name>` | Jump straight to the only match; with more than one match, open the picker prefiltered by `<name>` (fzf; the numbered fallback lists everything). |
| `lfrRepos -l`, `lfrRepos --list` | List every repo with its branch and its root, without changing directory. |
| `lfrRepos <prefix><Tab>` | Tab-complete repo names. |

```bash
lfrRepos                 # pick interactively
lfrRepos portal          # filter to repos matching "portal"
lfrRepos -l              # just list, stay put
```

Every listing follows the order of `LFR_REPO_ROOTS`. In each root, the repos
whose names match a `LFR_REPO_PRIORITY` prefix come first.

### `lfrWorktree`: create a worktree

Creates a git worktree for a branch, then `cd`s into it. Run it from inside
any `liferay-portal` clone. The worktree goes under `LFR_WORKTREE_ROOT`
(created if missing) as `liferay-portal-<branch>`.

| Invocation | Behavior |
|---|---|
| `lfrWorktree <branch>` | New branch off `LFR_WORKTREE_BASE` (`upstream/master` by default) at `liferay-portal-<branch>`, then `cd` in. If the branch already exists it is checked out instead, and any base argument is ignored. |
| `lfrWorktree <branch> <base-ref>` | Same, but branch off the given base ref: a local branch, a `<remote>/<ref>`, or a sha. |

```bash
lfrWorktree LPD-12345                  # branch LPD-12345 off upstream/master
lfrWorktree LPD-12345 upstream/7.4.x   # branch off a different base
```

A `<remote>/<ref>` base is fetched first so the branch starts current, but only
when the leading segment is a real configured remote; otherwise the whole value
is treated as a local ref (so a branch literally named `feature/x` works) and
must resolve.

It refuses to run when no branch is given, when not inside a git repo, when
the target directory already exists, when the base ref does not resolve, or
when a new branch would start from any `master` in a clone with a remote that
points at `liferay/liferay-portal-ee` (make that branch from a `liferay-portal`
clone, or pr-check gives it the `liferay-portal-ee` settings), leaving no half-made
worktree behind; an existing branch already checked out
elsewhere is refused by git itself. Because the new directory is named
`liferay-portal-*`, it shows up at the top of `lfrRepos` alongside your other
portal clones.

Whether the branch is new or already existed, the invoking clone's per-user
(gitignored) `*.${USER}.properties` are copied in with any
`bundles/liferay-bundle-<x>` path repointed to `bundles/liferay-bundle-<branch>`
(a path not matching that pattern is copied unchanged), so the worktree deploys
to and tests against its own bundle. That bundle directory is created too, with
the invoking bundle's `portal-ext.properties` copied in and its
`jdbc.default.url` pointed at `portal-<branch>`, lowercased, so the two bundles
never share one database. The PostgreSQL database itself is created for you when
`psql` can reach the server (UTF8, from `template0`); with a non-Postgres URL,
no `psql`, or an unreachable server it prints a note and leaves it to the first
startup. Slashes in a branch name become dashes in the worktree folder and
the database name, so `LPD-1/fragment` gets `liferay-portal-LPD-1-fragment`.

A bundle directory already sitting at that path is what an
`lfrWorktreeRemove --keep-bundle` leaves behind, and it used to be adopted in
silence: its `portal-ext.properties` was left alone however stale it had become,
and its database was reused with the previous incarnation's data in it, so the
fresh checkout booted on old data. It is now reported and put to you:

```
lfrWorktree: /media/.../bundles/liferay-bundle-LPD-12345 already holds a bundle from an earlier worktree
  Size     : 3,4G, built (tomcat-10.1.57)
  Config   : portal-ext.properties written 2026-08-11 09:12, differs from /home/.../liferay-bundle-master in 3 properties
  Database : portal-lpd-12345, still holding that bundle's data
lfrWorktree: reuse it as it is? (n moves it aside and wires a fresh one) [y/n]
```

The drift count compares the two `portal-ext.properties` files sorted and
without the two properties that are meant to differ per bundle,
`jdbc.default.url` and `portal.instance.inet.socket.address`, and counts by
property, so one whose value changed counts once. Answer `y` and it is reused as
before. Answer `n` and it is moved to `<dir>.old-<timestamp>`, so nothing is
deleted, and a fresh bundle is wired in its place; the database keeps that name
and its data, so reset it with `lfrBundles -c` or drop it with `dropdb`. Only
`y` and `n` are accepted and anything else asks again, through the shared
`_lfrConfirm`. With no terminal to ask
at it is reused, which is what every run before the prompt did, and the lines
above are printed as the warning that was missing.

#### A copy of a built bundle, in place of `ant all`

A new worktree gets a built bundle by copy, so it does not need `ant all`. The
copy comes from the source clones in `LFR_WORKTREE_SOURCES`. Each source clone
stays clean on its line (master, brian master, EE master), and `lfrAntAll`
writes a stamp in its bundle (`.lfr-build-head`) with the commit that it built.

1. `lfrWorktree` fetches the base, then looks at the stamp of each source.
2. A stamp is valid when the build passed on a tree with no local change, and
   no jar or war was written into the bundle or into the clone's `.m2` after it.
3. It takes the newest valid build whose commit is in the base. Any source
   counts. Thus, while the three lines are on the same commit, one build serves
   all of them.
4. It cuts the new branch from that commit, not from the tip of the base. The
   worktree and its bundle then hold the same code. If the build is behind the
   base, it says by how many commits.
5. It copies the bundle with `rsync`. It does not copy `data/` (except
   `data/license/`), `logs/`, `deploy/`, `osgi/state/`, `reports/`, the Tomcat
   `logs`, `temp`, and `work`, the zips, the old sidecars, and
   `portal-ext.properties`. The new bundle keeps its own `portal-ext.properties`
   and its new database.
6. It copies only the Elasticsearch sidecar that the commit runs
   (`sidecar.version`), not each old one (about 1 GB each).
7. It copies only the Tomcat of `app.server.tomcat.version` at the build
   commit. An old Tomcat of the source bundle stays out.
7. It copies the build state of the clone: each file that git ignores outside
   `modules/` (`.m2`, `lib/development`, `lib/portal`, `tools/sdk`, the Gradle
   distribution, `tmp/lib-pre`, the compiled core). A tracked file is never
   replaced.
8. It writes `.gradle/gradle.properties` with `ant update-gradle-properties` in
   the worktree, so the paths are those of the worktree. If ant fails, it copies
   the file of the source clone, with each path of the source bundle changed to
   the new bundle, and each path of the source clone changed to the worktree.
   Then it checks that `liferay.home` is the new bundle and that the `.m2` is in
   the worktree. If not, it fails and prints the fix. The source file can name
   old paths: on 2026-12-11 the master clone had moved after its build, and a
   copy gave a worktree the old `.m2` and bundle. A deploy then failed, or went
   to a folder outside the worktree with no error.

With no valid build in the base, it says why for each source, and it makes the
worktree as before: an empty bundle that needs `lfrAntAll`. An existing branch
is checked out, and its bundle is copied only when the branch contains a valid
build.

| Option | Behavior |
|---|---|
| `--copy-bundle=<clone>` | Copy only from this clone. Fail if its build is not valid or not in the base. |
| `--no-copy-bundle` | Never copy. |

A copy takes about 20 seconds with the checkout. A module deploy then takes
under a minute, because the Gradle build cache (`lfrCache`) is shared.

Last, once you are standing in the worktree, it offers `lfrWorktreeIdeaInit`:

```
lfrWorktree: create the IntelliJ project too, with the debug profiles (about 17s)? [y/n]
```

The copy stays a command of its own because a worktree you only build from
should not pay those seconds, so the question is asked rather than answered
either way. Set `LFR_WORKTREE_IDEA=1` to always run it and `0` to never ask,
which is also what a scripted run needs, since with no terminal the prompt is
skipped and the command is named instead.

### `lfrWorktreePull`: make a worktree with the branch of a pull

Makes a worktree that holds the head of a pull, so you can review it. Alias
`lfrwp`. `lfrPullsTriage` uses it for each pull that you assign to yourself
(`lfrPullsTriageWorktree` turns that on or off), and
the `worktree-create` skill uses it for a pull link.

| Invocation | Pull |
|---|---|
| `lfrWorktreePull https://github.com/<owner>/<repo>/pull/<n>` | a pull link; a tail such as `/files` is ignored |
| `lfrWorktreePull <owner>/<repo>#<n>` | the same pull, in short form |
| `lfrWorktreePull <n>` | pull `<n>` of your team fork (`LFR_PULLS_TEAM`) |

It does these steps:

1. It reads the head branch and the head SHA of the pull with `gh`.
2. It fetches `pull/<n>/head` from the fork URL into a local branch with the
   name of the head branch. No git remote is needed. If a local branch of that
   name holds other commits, the branch is `<head>-pull-<n>`.
3. It stops if the fetched commit is not the head SHA.
4. It runs `lfrWorktree <branch>` from the source clone with the same name as
   the repo (`liferay-portal-ee` for an EE pull), else from the first clone of
   `LFR_WORKTREE_SOURCES`. The options `--copy-bundle=<clone>` and
   `--no-copy-bundle` go to `lfrWorktree`.

If the worktree is there already, it only moves you into it.

### `lfrWorktreeCopyBundle`: give an existing worktree a built bundle

Run it inside a worktree that has a bundle already, to replace that build with
the build of a source clone (short alias `lfrwcb`). The worktree then needs no
`ant all`.

| Invocation | Behavior |
|---|---|
| `lfrWorktreeCopyBundle` | Copy the newest valid build of a source clone that the branch contains. Ask before the copy. |
| `lfrWorktreeCopyBundle --from=<clone>` | Copy only from this clone, or from the worktree of the branch below in the stack. |
| `lfrWorktreeCopyBundle -y` | Do not ask. |
| `lfrWorktreeCopyBundle --accept-local` | Copy the bundle of the branch below also if it holds local changes of its worktree. |

- It refuses while the bundle runs.
- The branch must contain the commit of the build. If no build fits, it names
  each build. Rebase onto one, then run it again: `lfrGitRebaseOnto <commit>`.
- It replaces the Tomcat, the OSGi modules, the sidecar, and the build state.
  It keeps the database, `data/`, `logs/`, and `portal-ext.properties`. It
  clears `osgi/state` and the Tomcat `work` and `temp`, and it removes each
  Tomcat that is not the one of `app.server.tomcat.version` at the build commit.
- At the end, it lists the modules that the branch changes from the build. The
  bundle runs the build until you deploy them. A portal core directory
  (`portal-kernel`, `portal-impl`, `util-*`) needs
  `ant deploy install-portal-snapshot` and a restart.

**A branch of a stack.** If git config `branch.<branch>.lfrStack` names a branch
below this one, the command first tries the bundle of the worktree of that
branch (`_lfrWorktreeStackSource`). That bundle has the master build and the
deploys of the branch below, so this branch deploys only its own modules. The
command copies it only if all of these are true:

- The stamp is from a clean build, and the build holds the master base of the
  branch below.
- Master does not have all the commits of the branch below. If it has them,
  copy the master build.
- The worktree below has no rebase, merge, or cherry-pick under way, and no
  `gradlew` or `ant` that runs in it.
- The bundle below holds no local change of the worktree below. A local change
  is in the bundle if a deploy of its module came after it. A test file never
  counts. A local change that is newer than each deploy is only a warning,
  because the bundle holds it only if an earlier version of it was deployed.
- This branch contains the head of the branch below. If not, run
  `lfrGitRebaseStack` first.
- Each jar or war newer than the stamp is of a module that the branch below
  changes. The test jars in `osgi/test`, and their copies in `osgi/modules`
  from a start with `-t`, do not count.
- Each module that the branch below changes is `current` in the deploy log
  (`lfrDeployHead check`): a clean deploy with the same content as the head.
  If the log has no such line, the module has a jar newer than each file
  that it changes. A file that a rebase, reset, or checkout wrote again with the
  same content does not count. The check uses file times, because a rebase
  gives each commit a new time. A change that was committed with no deploy and
  then written again by a rebase is not found.

If a check fails, it prints each failed check and copies the master build. If
the only failed check is a local change in the bundle below, the command names
the files and asks if it can copy that bundle. With `-y`, or with no terminal,
it does not ask: it copies the master build and tells you to run it again with
`--accept-local`. Agree to it, or commit the change in the worktree below.
With `--from=<worktree below>`, it stops instead. The bundle below can run:
the copy skips its OSGi state, logs, data, and work folders. The copy adds
`stack_head=<commit>` to the stamp, and it lists the modules that this branch
changes over that commit.

It also runs in a source clone, with one rule: the clone has no local change,
and its head is the same commit as the build of another source. Then that
clone gets the build by copy, with a valid stamp, and needs no `lfrAntAll`. If
the head is different, it refuses and says to run `lfrAntAll` there.

### `lfrWorktreeRename`: rename a worktree

The other way out of a worktree whose name is wrong. A branch that turns out to
be a different ticket used to cost an `lfrWorktreeRemove` and a fresh
`lfrWorktree`, and with it the ten minutes of `ant all` that filled the bundle.
This moves every piece `lfrWorktree` wired under the old name to the new one
instead, so the build, the deployed modules and the data all stay where they
are. Run it from the worktree itself or from any other worktree of the repo.

| Invocation | Behavior |
|---|---|
| `lfrWorktreeRename <new>` | Rename the worktree you are standing in, taking the old name from the branch it has checked out. |
| `lfrWorktreeRename <old> <new>` | Rename the worktree that has `<old>` checked out, from anywhere in the repo. |
| `lfrWorktreeRename <old> <new> --keep-database` | Same, but leave the database named as it is. |

```bash
lfrWorktreeRename LPD-54321              # from inside liferay-portal-LPD-12345
lfrWorktreeRename LPD-12345 LPD-54321    # from anywhere in the repo
```

The old name is the worktree's own, read off its directory rather than off the
branch, because the two disagree exactly when this is worth running. A branch
renamed by hand with `git branch -m` leaves the directory, the bundle, the
per-user and generated Gradle properties and the database on the old ticket, so
giving the command
the name the branch already has moves that rest onto it and leaves the branch
where it is:

```
lfrWorktreeRename: LPD-105724 is the branch already; moving the rest onto it
  Worktree : /media/.../repos/liferay-portal-LPD-104838 -> /media/.../repos/liferay-portal-LPD-105724
  Bundle   : /media/.../bundles/liferay-bundle-LPD-104838 -> /media/.../bundles/liferay-bundle-LPD-105724
  Database : portal-lpd-104838 -> portal-lpd-105724
```

Only a worktree where every piece already carries the name is refused as
nothing to do.

Seven things move: the branch (`git branch -m`), the worktree directory (to
`liferay-portal-<new>`, in the root it already sits in), the bundle directory
(to `liferay-bundle-<new>`), the `bundles/liferay-bundle-<old>` path inside the
worktree's per-user `*.${USER}.properties`, the same path in the worktree's
generated `.gradle/gradle.properties`, the database (renamed with
`alter database`, so its data comes along), and the project IntelliJ offers on
its welcome screen. The `jacocoagent.jar` and `destfile` paths in the bundle's
`tomcat-*/bin/setenv.sh` are repointed too, since the build writes both of them
absolute.

`.gradle/gradle.properties` is the one that has to move or the rename is worse
than useless. `ant` writes it with every path expanded absolute, `liferay.home`
and the `app.server.*.dir` for all four containers among them, and it is what
every Gradle `deploy` reads. Nothing regenerates it on its own, so a rename that
left it behind would send the next deploy into the old bundle path, where it
recreates the directory that just moved and drops the jars there. The deploy
still exits 0 and prints nothing about it, which is how eight modules once
deployed into a bundle that had not existed for an hour. A real one carries 60
spellings of the worktree directory and 54 of the bundle, every one of them
built on the worktree's own path, so both the directory and the bundle name are
rewritten. `ant update-gradle-properties` regenerates the file if you ever need
to repair one by hand.

The bundle's other absolute paths are all in `osgi/state`, which records where
every module resolved from and holds the Elasticsearch sidecar's process config
as a serialized Java object, so there is nothing to rewrite there: the directory
is deleted instead and the first boot rebuilds it. On a
built bundle that is 1.2 GB of cache carrying 180 paths to the old directory,
and leaving it is what breaks the sidecar, whose `--module-path` and
`-javaagent` would still name a directory that is not there.

It says what it is about to move and asks once:

```
lfrWorktreeRename: LPD-12345 -> LPD-54321
  Worktree : /media/.../repos/liferay-portal-LPD-12345 -> /media/.../repos/liferay-portal-LPD-54321
  Bundle   : /media/.../bundles/liferay-bundle-LPD-12345 -> /media/.../bundles/liferay-bundle-LPD-54321
  Database : portal-lpd-12345 -> portal-lpd-54321
lfrWorktreeRename: rename all of that? [y/n]
```

It refuses while a Tomcat is running out of that bundle, when another branch,
the new directory or the new bundle directory already exists, when the old
branch looks like a `master` branch, and when the directory found is the clone
itself rather than a worktree of it. The bundle and its database are left where
they are when the bundle is not this worktree's own: one `lfrShare` pointed it
at, or one whose directory is named after neither the worktree nor the new
name. A database that
cannot be renamed (no `psql`, an unreachable server, or a connection still open
to it, which PostgreSQL refuses to rename around) leaves the bundle pointing at
the name it already had, so nothing is left naming a database that is not there.
When the bundle names a database nothing ever created, the new name is created
instead, exactly as a fresh worktree's is.

IntelliJ only comes into it when it already lists the project, and then it is
the same offer `lfrWorktreeRemove` makes, since the IDE writes its options back
from memory on exit:

```
lfrWorktreeRename: IntelliJ is running and would write the projects back on exit. Close it now? [y/n]
```

Answer yes and the old path's state goes (the welcome-screen entry, the Open
File history and the caches keyed by its hash), the new path is put at the top
of the recent projects, and two things move over to it rather than being
dropped:

- the answer you gave IntelliJ's trust prompt, since a rename changes neither
  the files nor their authors. A `value="false"` is carried across as a false:
  the rename preserves the answer, it does not turn a no into a yes.
- the task state, which a removal is right to delete and a rename is not.

Neither is ever written over something already under the new name. A task zip
there can belong to a project that is still around, because that state is keyed
by a project's name alone, so it is left as it is and the old one is deleted
with the rest.

Answer no and the rename still happens. If `lfrWorktreeIdeaClean --install` set up
the timer, the timer finishes that half within 10 minutes after you close
IntelliJ, and it moves the trust answer and the task state too. An
`lfrWorktreeIdeaInit` that waits for the timer gets the new folder.

Without the timer, the two commands that finish that half are printed:
`lfrWorktreeIdeaClean`, then `lfrWorktreeIdeaInit <new> --recent`. That route drops
the trust answer and the task state along with the rest of the old path's state,
so IntelliJ asks about the renamed project once when you open it.

The remote is left alone: the branch keeps tracking the ref it was pushed to
under its old name, which is printed at the end, so pushing the new name and
deleting the old one stay yours to do.

### `lfrWorktreeRemove`: remove a worktree

Undoes an `lfrWorktree`: removes the worktree, deletes its branch, deletes the
bundle directory that came with it, and makes IntelliJ forget the project. Run
it from any other worktree of the same repo.

| Invocation | Behavior |
|---|---|
| `lfrWorktreeRemove <branch>` | Remove the worktree, delete the branch, and delete the bundle directory, built or not, reporting the space it freed. |
| `lfrWorktreeRemove <branch> --force` | Same, but also when the worktree has changes or the branch is unmerged. |
| `lfrWorktreeRemove <branch> --keep-bundle` | Same, but keep the bundle directory, for the rare case where its logs or data are still wanted. Both flags take any order. |

```bash
lfrWorktreeRemove LPD-12345                # remove worktree, branch and bundle
lfrWorktreeRemove LPD-12345 --force        # discard changes and delete unmerged
lfrWorktreeRemove LPD-12345 --keep-bundle  # keep the bundle dir
```

With no `--force`, it refuses an unmerged branch before it removes anything. A
branch is merged when `git branch -d` accepts it: in its upstream if it has one,
else in `HEAD`. Before 2026-12-03 the check came after the worktree was gone, so
the bundle and the database stayed, and a rerun with `--force` found no worktree.

Each run writes a log to
`LfrRepos/logs/<worktree>/<worktree>_worktree-remove_<YYYYmmdd-HHMMSS>.log`, with
the command, the output, the exit code, and the head of each deleted branch. To
bring a deleted branch back, run `git branch <branch> <commit>` with the commit
from the log. Logs older than 30 days are deleted. Git ignores `LfrRepos/logs/`.

Every deletion here is destructive, so it is deliberately cautious. It finds
the worktree by the branch it has checked out rather than by guessing the path,
and refuses when a Tomcat is running out of that bundle, when the branch looks
like a `master` branch, or when the branch is the one checked out where you ran
it. The bundle goes with the worktree because it belongs to that checkout
alone: with the worktree and the branch gone nothing can deploy into it, and
adopting a built bundle from another branch is a defect rather than a saving.
`--keep-bundle` is the way out, and recreating that worktree later asks before
reusing what it kept.

The database goes too, since an orphaned one is the same leak in PostgreSQL,
but only once nothing can still want it. It is left, with the reason printed,
when its name is master-like (`portal-master*`), when any
`portal-ext.properties` or `portal-setup-wizard.properties` under
`LFR_BUNDLES_DIRS` still names it, or when anything is connected to it; the
drop carries no `FORCE`, so a connection opened in between fails it. A kept
bundle keeps its database with it, and `--keep-database` keeps the database
alone.

### `lfrWorktreeIdeaGradleStop`: stop the Gradle daemons of a closed IntelliJ

When IntelliJ opens a worktree, it asks the Gradle Tooling API for the model of
`modules/settings.gradle`. The Tooling API starts the daemon on the Java of the
caller, which is the JetBrains Runtime of the IDE (`<idea>/jbr/bin/java`). The
daemon stays for its 3 hour idle timeout after the IDE closes, with 512 MB, and
a new one comes each time the IDE opens. On 2026-12-16 there were 8 of them in
one day, and their DEBUG logs used 1.2 GB of `~/.gradle/daemon/7.3.3`.

The command stops (SIGTERM) each Gradle daemon whose Java is under the `jbr/`
of an IntelliJ install. It does nothing while IntelliJ runs, because the IDE
can still use its daemon. A build daemon (another Java) and an Android Studio
daemon never match.

| Invocation | Behavior |
|---|---|
| `lfrWorktreeIdeaGradleStop` | Stop those daemons, if IntelliJ is not running. |
| `lfrWorktreeIdeaGradleStop --dry` | List them as `<pid> <java> Gradle <version>`. Stops nothing. |
| `lfrWorktreeIdeaGradleStop --install` | Write and start the systemd user timer `lfr-idea-gradle-stop.timer`, which runs the command each 10 minutes. |
| `lfrWorktreeIdeaGradleStop --uninstall` | Remove that timer. |

The timer is the fix: a wrapper of the IntelliJ launcher does not work, because
the launcher gives the request to a running IDE and exits at once.

### `lfrWorktreeIdeaClean`: forget projects that are gone

A worktree's `.idea` and `*.iml` go with the directory, but IntelliJ keeps the
rest of a project's state elsewhere, so removing a worktree used to leave it
behind: the Welcome screen kept offering a path that no longer exists, and about
26 MB of caches per Liferay worktree stayed on disk. `lfrWorktreeRemove` now
clears all of it per IDE version. From the config: the `recentProjects.xml`
entry, the `trusted-paths.xml` entry, the `workspace/<id>.xml` that entry names,
the path's line in `other.xml`'s `file.chooser.recent.files` (the Open File
dialog's own history), and the `tasks/<name>.{tasks,contexts}.zip` pair.

A cache is found by hash, not by name: the hash is Java's `String.hashCode` of
the project's absolute path in hex, and every per-project cache carries it in its
own name whatever directory it sits in. Two projects can share a name (a
`liferay-portal` clone plus another one on a second drive), and only the hash
tells their caches apart. Matching on the hash rather than on a list of
directories is also what stopped this missing the ones nobody had thought to
list: `projects`, `compiler`, `editor`, `fileHistory`, `conversion`,
`frameworks/detection`, `index/index-file-filters` (3.5 MB a project, the largest
of them), `index/dirty-file-queues`, `log/indexing-diagnostic`, `Maven/Projects`,
`semantic-search`, `testHistory`, `vcs-log` and `vcs-users` are all covered by
the one rule, along with whatever a later IDE version adds.

Each edit of an IntelliJ options file holds one lock,
`~/.config/JetBrains/.lfr-idea.lock`, so two commands that run at the same time do
not break the file. A command waits for 60 seconds (`LFR_IDEA_LOCK_WAIT` changes
it). If the lock is still taken, the command leaves the file alone and says so.

The task state is the exception, keyed by the project's name with every
non-alphanumeric turned into an underscore (`liferay_portal_LPD_1` for the checkout
`liferay-portal-LPD-1/portal`, which has the name of its home folder), so it is addressable by neither the
path nor the hash. The name alone is the whole key, so the two same-named
projects above share one file, which is why `lfrWorktreeRename` moves that state
but never writes over a copy already sitting under the new name.

A running IntelliJ is the one thing that stops either command, because it rewrites
its options from memory on exit and would put the entry straight back. Both now offer
to close it rather than only refusing:

```
lfrWorktreeRemove: IntelliJ is running and would write the projects back on exit. Close it now? [y/n]
```

Answer yes and it sends SIGTERM, never SIGKILL, so the IDE shuts down the way its own
menu item does and saves open files, then waits for the process to actually disappear.
That wait is the real barrier, since the options are written before the exit. It gives
up after 60 seconds, which usually means the IDE is asking about unsaved work.

Answer no and nothing of IntelliJ's is touched; `lfrWorktreeRemove` still removes the
worktree, the branch and the bundle, and `lfrWorktreeIdeaClean` finishes the other half
whenever you close the IDE: by itself with the timer, or by hand without it. Only `y` and `n` count, so a bare Enter or a typo asks
again rather than deciding for you. With no terminal to ask at, a script or a pipe,
there is no prompt and both fall back to refusing.

`lfrWorktreeRemove` asks before it removes anything, since the useful answer can be
"let me close it myself first" and being asked that once the worktree is gone is no
use.

Worth knowing why this is new: the check used to look for `com.intellij.idea.Main` in
the process list, and from 2024.2 the IDE is a native launcher that loads the JVM
in-process, so that string never appears. The guard was dead on 2024.3 and every
removal quietly had its work undone on the next IDE exit.

| Invocation | Behavior |
|---|---|
| `lfrWorktreeIdeaCleanDry` | List every project IntelliJ still offers whose directory is gone. Deletes nothing. |
| `lfrWorktreeIdeaClean` | Clear the state of those projects. Offers to close IntelliJ first when it is running. |
| `lfrWorktreeIdeaClean --install` | Write and start the systemd user timer `lfr-idea-clean.timer`, which runs `--timer` each 10 minutes. |
| `lfrWorktreeIdeaClean --uninstall` | Remove that timer. |
| `lfrWorktreeIdeaClean --timer` | What the timer runs. Asks nothing and does nothing while IntelliJ runs. Also runs each `lfrWorktreeIdeaInit` that a running IntelliJ stopped. |

While the timer copies the project of a kept `lfrWorktreeIdeaInit`, a desktop
notification tells you not to open that worktree yet. It stays on the screen, and it
changes when the project is ready. A run with nothing to copy sends no notification.

If a run of the timer fails, for example because a kept `lfrWorktreeIdeaInit` failed,
you get a desktop notification. A failed init does not run again by itself. A drive
that is not mounted yet only skips the run. The log of each run:
`journalctl --user -u lfr-idea-clean.service --since today`.

```bash
lfrWorktreeIdeaCleanDry                # preview the leftovers
lfrWorktreeIdeaClean                   # clear them
```

A missing directory alone is not enough to call a project a leftover: with the Data
drive unmounted every project on it is missing, and forgetting all of them over an
unmounted drive is the one failure this command must not have.

- A `portal/` checkout is a leftover if its whole `liferay-portal-<branch>` folder is
  gone, and that folder was directly in `LFR_WORKTREE_ROOT` or in one of
  `LFR_REPO_ROOTS`, and that root exists.
- Any other project (a workspace, an example) is a leftover if its parent folder
  exists and is not empty. An empty parent can be the mount point of a drive.

The timer clears a project only if two runs in a row found it gone. Thus a folder that
moves for a short time, as in `lfrWorktreeRename`, keeps its IntelliJ state. The list of
the last run is in `~/.local/state/lfrTools/idea-gone`.

### `lfrWorktreeIdeaInit`: give a worktree the IntelliJ project a clone has

The mirror of the command above. A fresh worktree opens in IntelliJ as a bare
directory, because almost none of the project model is tracked: of the 3862
`.iml` files a configured `liferay-portal` carries, 10 are in git, and `/.idea`
is gitignored outright. This copies the model across from a clone that already
has one, so the worktree opens configured.

What travels is path-independent, which is why this works at all: `modules.xml`
is written in `$PROJECT_DIR$` terms, the `.iml` files in `$MODULE_DIR$` ones, the
libraries point at the shared `~/.gradle` caches, and a `Remote` debug
configuration holds nothing but a host and a port.

| Invocation | Behavior |
|---|---|
| `lfrWorktreeIdeaInit` | Set up the worktree you are in. |
| `lfrWorktreeIdeaInit <branch\|dir>` | Set up that worktree. |
| `lfrWorktreeIdeaInit <branch\|dir> <src>` | Copy the project from that clone instead. |
| `lfrWorktreeIdeaInit <branch\|dir> --redo` | Replace the project it already has. Without this it refuses rather than write over one. |
| `lfrWorktreeIdeaInit <branch\|dir> --recent` | Only put it back in IntelliJ's recent projects, copying nothing. |

```bash
lfrWorktree LPD-12345                  # create the worktree
lfrWorktreeIdeaInit                    # and give it the project
```

IntelliJ has to be closed before it starts, because the IDE writes its recent
projects back from memory on exit and would drop the entry. When it is running,
you are asked to close it and confirm with `y` or `n`. A `y` is checked and asked
again while the IDE is still up; an `n` stops with nothing done.

After an `n`, or with no terminal to ask at, the command goes into the queue
`~/.local/state/lfrTools/idea-init`, if `lfrWorktreeIdeaClean --install` set up the
timer. The timer runs it within 10 minutes after you close IntelliJ. If the worktree
is gone by then, the timer drops it. `lfrWorktreeRename` uses the same queue, and
`lfrWorktreeIdeaClean` by hand also runs what waits there. A
`--redo` never goes there, because it deletes `.idea`.

The run configurations are written to `.idea/runConfigurations`, one file each,
which is IntelliJ's shared form: it reads them from there and shows them in the
picker, so nothing has to be written into the `workspace.xml` the IDE owns and
rewrites from memory. The `Debug portal and integration tests (8000)` profile is the one to attach
with, 8000 being the JPDA port `start-liferay.sh --debug` takes first.

Left out on purpose: the data sources and their cached schema, which point at the
source bundle's database and are most of the size (38 MB against the 6.6 MB the
model itself takes); the shelf, which holds the source clone's own shelved
changes; a template or throwaway run configuration; and any run configuration
bound to a registered application server (the Tomcat ones), since that
registration names the source clone's bundle and would start the wrong one.
The files the target tracks in git keep the branch's own version, and every other
`.iml` the source has is overwritten, so a `--redo` off a different clone really
replaces the project instead of merging the two. An `.iml` only the previous
source had is left where it is, unreferenced by the new `modules.xml` and ignored.
IntelliJ still indexes the project the first time it opens it.

The source defaults to `LFR_IDEA_TEMPLATE`, else `liferay-portal` in the worktree
root. Set `LFR_IDEA_TEMPLATE` whenever the clone sitting in that root is not the
one carrying your run configurations, which is the whole point of the copy: with
`LFR_WORKTREE_ROOT` on a second drive the fallback picks that drive's clone, and a
clone you have never set run configurations up in copies none.

The `.iml` scan takes the best part of a minute on a Liferay tree, so the command
says what it is doing before each slow step rather than going silent.

Last, the worktree goes into IntelliJ's recent projects, at the top of the welcome
screen. That is the only way in, in practice: `File > Open` reads the IDE's cached
VFS, so a worktree created after IntelliJ last looked at the parent directory is
missing from the chooser, its refresh button included, until the IDE restarts. Every
`IntelliJIdea*` profile under `~/.config/JetBrains` gets the entry, since each version
keeps its own state, the same reason `lfrWorktreeIdeaClean` walks all of them, and one
already carrying the project is left alone.

A running IntelliJ gets no entry, only the command to paste. It owns
`recentProjects.xml` the way it owns `workspace.xml`, writing it back from memory when
it closes, so an entry written underneath it is gone before the restart that would
show it. Opening the project once is the only registration a live IDE keeps, and that
is the launcher line printed instead, leaving the first indexing pass yours to
schedule. `--recent` runs this step alone, which is how a project you removed from the
welcome screen comes back without a `--redo` wiping `.idea` and re-copying every `.iml`
to write one line of XML.

All six commands accept `-h`/`--help`.

## Configuration

All settings live in `../LfrCommon/repos.local.conf` (gitignored; copy the
`.example`). The shared module sources it, and the `LFR_WORKTREE_*` values also
honor an environment override when the config does not set them, except
`LFR_WORKTREE_SOURCES`, which is an array.

| Variable | Default | Override via env? | Purpose |
|---|---|---|---|
| `LFR_REPO_ROOTS` | `$HOME/liferay/repos` | no | Directories scanned for repos, in listing order. |
| `LFR_REPO_PRIORITY` | `liferay-portal` | no | Name prefixes sorted first in each root of the picker, in order. |
| `LFR_WORKTREE_ROOT` | `$HOME/liferay/repos` | yes | Where new worktrees are created. |
| `LFR_WORKTREE_BASE` | `upstream/master` | yes | Default base ref for new branches. |
| `LFR_WORKTREE_SOURCES` | empty (no copy) | no (an array) | The clean source clones whose stamped build `lfrWorktree` and `lfrWorktreeCopyBundle` copy. |
| `LFR_IDEA_TEMPLATE` | `liferay-portal` in `LFR_WORKTREE_ROOT` | yes | The clone `lfrWorktreeIdeaInit` copies the IntelliJ project from. |
