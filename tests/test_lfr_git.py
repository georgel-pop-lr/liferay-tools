#!/usr/bin/env python3
"""Logic tests of LfrGit/lfr-git.sh, on fake data only.

The functions of lfr-git.sh delete files, move branches, and push to the fork.
A logic bug loses files or commits, or pushes to the wrong remote. Each test
makes its own git repos in a temporary folder: fake bare "upstream", "brian",
and "fork" repos, and clones of them. No test reads or changes a real repo,
branch, or worktree, and no test calls the network.

- lfrGitClean and lfrGitCleanDry: the files that go and the files that stay.
  lfrGitClean deletes files, not branches: each branch stays.
- _lfrGitWorktreeBusy: the message for each git operation under way.
- lfrGitRebaseStack: the rebase onto the new head of the pull below, the stop
  when the base holds commits that the pull below does not have, -f, -n, the
  backup of each branch before its rebase, and the stops for a worktree that
  is missing, dirty, or busy.
- _lfrGitForkPoint, _lfrGitRebaseTarget, and _lfrGitMirrors.
- lfrGitUpdateMaster: it updates only the mirror branches, on the fake fork and
  in the local repo. The fake upstream and brian repos refuse each push.

Each function runs in "bash -c" with a fake HOME, a temporary gitconfig, stubs
first on PATH (gh and the other outside commands), and the log folder of
lfr-git.sh moved to the temporary folder. The bash runs in a new session, so
that it has no terminal and _lfrStep shows no spinner.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_git.py
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

for _name in list(os.environ):
	if _name.startswith("GIT_"):
		del os.environ[_name]

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or
	"/media/georgelpop/Data/liferay/repos/lfrTools")

STUBS = [
	"ant", "clear", "createdb", "curl", "docker", "dropdb", "gh", "gradlew",
	"idea", "jira", "lfrBundles", "notify-send", "psql", "ssh", "tmux",
	"xdg-open", "yarn"]

# The source of the tools, then the settings that point each path and remote
# at fake data. lfr-git.sh reads lfr-git.local.conf when it loads, so the
# settings come after it and replace its values.
PRELUDE = """
source "${LFRTOOLS}/LfrCommon/lfr-log.sh" || exit 90
source "${LFRTOOLS}/LfrCommon/lfr-term.sh" || exit 90
source "${LFRTOOLS}/LfrGit/lfr-git.sh" || exit 90
_LFR_GIT_LOG_DIR="${TEST_LOG_DIR}"
LFR_GIT_FORK_ORG="fake-org"
LFR_GIT_UPSTREAM_ORG="fake-upstream"
LFR_GIT_UPSTREAM_REMOTE="upstream"
LFR_GIT_MASTER_MIRRORS=("master:upstream" "masterBrian:brian")
LFR_GIT_MASTER_MIRRORS_EE=("master:upstream")
LFR_GIT_UPDATE_REPOS=()
LFR_GIT_REBASE_ALL_EXCLUDE=("KEEP-*")
"""

# A pre-receive hook for the fake source repos: a mirror is never pushed to
# the repo that it copies.
REFUSE_HOOK = """#!/bin/sh
echo "push to $(pwd)" >>"%s"
exit 1
"""


def write(path, text="x\n"):
	os.makedirs(os.path.dirname(path), exist_ok=True)

	with open(path, "w", encoding="utf-8") as file:
		file.write(text)


def read(path):
	with open(path, encoding="utf-8") as file:
		return file.read()


class LfrGitTestCase(unittest.TestCase):
	"""A fake HOME, a gitconfig of its own, stubs, and a bash runner."""

	def setUp(self):
		self.folder = tempfile.TemporaryDirectory(prefix="test-lfr-git-")
		self.addCleanup(self.folder.cleanup)

		self.root = os.path.realpath(self.folder.name)

		home = os.path.join(self.root, "home")
		stubs = os.path.join(self.root, "stubs")
		tmp = os.path.join(self.root, "tmp")

		for folder in (home, stubs, tmp):
			os.makedirs(folder)

		self.log_dir = os.path.join(self.root, "logs")
		self.stub_log = os.path.join(self.root, "stub.log")
		self.refused_log = os.path.join(self.root, "refused.log")

		for name in STUBS:
			path = os.path.join(stubs, name)

			write(
				path,
				'#!/bin/sh\necho "%s $*" >>"%s"\nexit 0\n' % (
					name, self.stub_log))
			os.chmod(path, 0o755)

		config = os.path.join(self.root, "gitconfig")

		write(
			config,
			"[user]\n\tname = test\n\temail = test@example.com\n"
			"[init]\n\tdefaultBranch = master\n"
			"[commit]\n\tgpgsign = false\n"
			"[tag]\n\tgpgsign = false\n"
			"[advice]\n\tdetachedHead = false\n")

		self.env = {
			"GIT_CONFIG_GLOBAL": config,
			"GIT_CONFIG_NOSYSTEM": "1",
			"HOME": home,
			"LANG": "C",
			"LC_ALL": "C",
			"LFRTOOLS": LFRTOOLS,
			"PATH": stubs + ":/usr/bin:/bin",
			"TEST_LOG_DIR": self.log_dir,
			"TMPDIR": tmp,
			"USER": "fakeuser",
			"XDG_CONFIG_HOME": os.path.join(home, ".config"),
		}

	def git(self, repo, *args):
		return subprocess.run(
			["git", "-C", repo, *args], capture_output=True, check=True,
			env=self.env, text=True).stdout.strip()

	def bash(self, cwd, body):
		return subprocess.run(
			["bash", "-c", PRELUDE + body], capture_output=True, cwd=cwd,
			env=self.env, start_new_session=True, text=True, timeout=60)

	def commit(self, repo, name, text=None):
		write(os.path.join(repo, name + ".txt"), text or name + "\n")
		self.git(repo, "add", "-A")
		self.git(repo, "commit", "-q", "-m", name)

		return self.git(repo, "rev-parse", "HEAD")

	def head(self, repo, ref):
		return self.git(repo, "rev-parse", "--verify", "-q", ref)

	def init(self, name):
		repo = os.path.join(self.root, name)

		subprocess.run(
			["git", "init", "-q", repo], check=True, env=self.env)

		return repo

	def stub_calls(self):
		if not os.path.exists(self.stub_log):
			return []

		return read(self.stub_log).splitlines()


class CleanTest(LfrGitTestCase):
	"""lfrGitClean deletes files, never branches, and keeps the excludes."""

	KEPT = [
		".idea/workspace.xml", "app.server.fakeuser.properties",
		"build.fakeuser.properties", "module/sub.iml", "portal.iml",
		"test.fakeuser.properties", "tracked.txt"]
	REMOVED = [
		"app.server.other.properties", "build/out.class", "notes.txt",
		"run.log"]

	def setUp(self):
		super().setUp()

		self.repo = self.init("portal")

		write(os.path.join(self.repo, ".gitignore"), "build/\n*.log\n")
		write(os.path.join(self.repo, "tracked.txt"))
		self.git(self.repo, "add", "-A")
		self.git(self.repo, "commit", "-q", "-m", "Start")

		# A merged branch, an unmerged branch, and a branch of a worktree.
		self.git(self.repo, "branch", "merged")
		self.git(self.repo, "checkout", "-q", "-b", "unmerged")
		self.commit(self.repo, "own")
		self.git(self.repo, "checkout", "-q", "master")
		self.git(
			self.repo, "worktree", "add", "-q", "-b", "in-worktree",
			os.path.join(self.root, "wt"))

		for name in self.KEPT[:-1] + self.REMOVED:
			write(os.path.join(self.repo, name))

		self.branches = self.git(
			self.repo, "for-each-ref", "--format=%(refname) %(objectname)")

	def assertExist(self, names, exist):
		for name in names:
			self.assertEqual(
				exist, os.path.exists(os.path.join(self.repo, name)), name)

	def testCleanDeletesOnlyTheFilesThatAreNotKept(self):
		result = self.bash(self.repo, "lfrGitClean")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertExist(self.KEPT, True)
		self.assertExist(self.REMOVED, False)

		# The clean does not touch a branch or a worktree.
		self.assertEqual(
			self.branches,
			self.git(
				self.repo, "for-each-ref",
				"--format=%(refname) %(objectname)"))
		self.assertTrue(os.path.isdir(os.path.join(self.root, "wt")))

	def testCleanWritesTheRemovedFilesToALogInTheLogFolder(self):
		result = self.bash(self.repo, "lfrGitClean")

		self.assertEqual(0, result.returncode, result.stderr)

		logs = os.listdir(os.path.join(self.log_dir, "portal"))

		self.assertEqual(1, len(logs), logs)
		self.assertRegex(logs[0], r"^portal_clean_\d{8}-\d{6}\.log$")

		log = read(os.path.join(self.log_dir, "portal", logs[0]))

		self.assertIn("command: lfrGitClean", log)
		self.assertIn("Removing notes.txt", log)
		self.assertNotIn("portal.iml", log)
		self.assertIn("exit: 0", log)

	def testCleanGivesItsArgumentsToGitClean(self):
		result = self.bash(self.repo, "lfrGitClean build")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertExist(["build/out.class"], False)
		self.assertExist(["notes.txt", "run.log"], True)

	def testCleanHelpDeletesNothing(self):
		result = self.bash(self.repo, "lfrGitClean -h")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("lfrGit* - Liferay git helpers.", result.stdout)
		self.assertExist(self.KEPT + self.REMOVED, True)
		self.assertFalse(os.path.exists(self.log_dir))

	def testCleanDryListsTheSameFilesAndDeletesNothing(self):
		result = self.bash(self.repo, "lfrGitCleanDry")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertExist(self.KEPT + self.REMOVED, True)

		listed = sorted(
			line.split(" ", 2)[2] for line in result.stdout.splitlines()
			if line.startswith("Would remove "))

		self.assertEqual(
			[
				"app.server.other.properties", "build/", "notes.txt",
				"run.log"],
			listed)

		# A dry run writes no log.
		self.assertFalse(os.path.exists(self.log_dir))


class WorktreeBusyTest(LfrGitTestCase):
	"""_lfrGitWorktreeBusy gives one reason for each git operation."""

	CASES = [
		("BISECT_LOG", "a bisect is under way there"),
		("CHERRY_PICK_HEAD", "a cherry-pick is under way there"),
		("MERGE_HEAD", "a merge is under way there"),
		("REVERT_HEAD", "a revert is under way there"),
		("index.lock", "a git command holds its index.lock"),
		("rebase-apply", "a rebase is under way there"),
		("rebase-merge", "a rebase is under way there"),
	]

	def setUp(self):
		super().setUp()

		self.repo = self.init("portal")

		self.commit(self.repo, "start")

		self.wt = os.path.join(self.root, "wt")

		self.git(self.repo, "worktree", "add", "-q", "-b", "other", self.wt)

	def busy(self, path):
		result = self.bash(self.repo, '_lfrGitWorktreeBusy "%s"' % path)

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.strip()

	def testCleanWorktreeIsNotBusy(self):
		self.assertEqual("", self.busy(self.repo))
		self.assertEqual("", self.busy(self.wt))

	def testEachOperationOfALinkedWorktree(self):
		for op, reason in self.CASES:
			with self.subTest(op=op):
				path = self.git(
					self.wt, "rev-parse", "--path-format=absolute",
					"--git-path", op)

				if op.startswith("rebase-"):
					os.makedirs(path)
				else:
					write(path)

				try:
					self.assertEqual(reason, self.busy(self.wt))

					# The operation is in the worktree, not in the main one.
					self.assertEqual("", self.busy(self.repo))
				finally:
					if os.path.isdir(path):
						shutil.rmtree(path)
					else:
						os.remove(path)


class MirrorsTest(LfrGitTestCase):
	"""_lfrGitMirrors: the mirror list of a portal and of an EE checkout."""

	def setUp(self):
		super().setUp()

		self.portal = self.init("portal")
		self.ee = self.init("ee")

		self.git(
			self.portal, "remote", "add", "upstream",
			"git@github.com:liferay/liferay-portal.git")
		self.git(
			self.ee, "remote", "add", "upstream",
			"git@github.com:liferay/liferay-portal-ee.git")

	def mirrors(self, repo, settings=""):
		result = self.bash(repo, settings + "\n_lfrGitMirrors")

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.splitlines()

	def testPortalUsesTheMasterMirrors(self):
		self.assertEqual(
			["master:upstream", "masterBrian:brian"], self.mirrors(self.portal))

	def testPortalWithoutMirrorsUsesUpstreamMaster(self):
		self.assertEqual(
			["master:upstream"],
			self.mirrors(self.portal, "LFR_GIT_MASTER_MIRRORS=()"))
		self.assertEqual(
			["master:upstream"],
			self.mirrors(self.portal, "unset LFR_GIT_MASTER_MIRRORS"))

	def testPortalWithOneMirror(self):
		self.assertEqual(
			["masterBrian:brian"],
			self.mirrors(
				self.portal, 'LFR_GIT_MASTER_MIRRORS=("masterBrian:brian")'))

	def testEEUsesTheEEMirrors(self):
		self.assertEqual(
			["master:upstream", "masterEE:other"],
			self.mirrors(
				self.ee,
				'LFR_GIT_MASTER_MIRRORS_EE=("master:upstream" '
				'"masterEE:other")'))

	def testEEWithoutEEMirrorsDoesNotUseThePortalMirrors(self):
		self.assertEqual(
			["master:upstream"],
			self.mirrors(self.ee, "LFR_GIT_MASTER_MIRRORS_EE=()"))
		self.assertEqual(
			["master:upstream"],
			self.mirrors(self.ee, "unset LFR_GIT_MASTER_MIRRORS_EE"))


class RebaseTargetTest(LfrGitTestCase):
	"""_lfrGitRebaseTarget: empty, a remote, a branch, and a missing ref."""

	def setUp(self):
		super().setUp()

		self.repo = self.init("portal")
		start = self.commit(self.repo, "start")

		for remote in ("upstream", "brian"):
			self.git(
				self.repo, "remote", "add", remote,
				os.path.join(self.root, remote + ".git"))
			self.git(
				self.repo, "update-ref", "refs/remotes/%s/master" % remote,
				start)

		self.git(self.repo, "branch", "masterBrian")

	def target(self, argument):
		return self.bash(self.repo, "_lfrGitRebaseTarget %s" % argument)

	def testEmptyIsUpstreamMaster(self):
		result = self.target("")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual("upstream/master", result.stdout.strip())

	def testRemoteIsItsMaster(self):
		result = self.target("brian")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual("brian/master", result.stdout.strip())

	def testBranchOrRefStaysAsItIs(self):
		for argument in ("masterBrian", "brian/master"):
			with self.subTest(argument=argument):
				result = self.target(argument)

				self.assertEqual(0, result.returncode, result.stderr)
				self.assertEqual(argument, result.stdout.strip())

	def testMissingTargetFails(self):
		result = self.target("nothing")

		self.assertEqual(1, result.returncode)
		self.assertEqual("", result.stdout)
		self.assertIn("rebase target 'nothing' not found.", result.stderr)

	def testRemoteWithoutMasterFails(self):
		self.git(
			self.repo, "remote", "add", "empty",
			os.path.join(self.root, "empty.git"))

		result = self.target("empty")

		self.assertEqual(1, result.returncode)
		self.assertIn("'empty/master' not found", result.stderr)


class ForkPointTest(LfrGitTestCase):
	"""_lfrGitForkPoint: the mirror that leaves the fewest commits to replay."""

	def setUp(self):
		super().setUp()

		self.repo = self.init("portal")
		self.start = self.commit(self.repo, "start")

		self.git(self.repo, "checkout", "-q", "-b", "masterBrian")

		for name in ("brian1", "brian2", "brian3"):
			self.brian = self.commit(self.repo, name)

	def forkPoint(self, target):
		result = self.bash(self.repo, "_lfrGitForkPoint %s" % target)

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.strip()

	def testBranchOnBrianForksFromBrian(self):
		self.git(self.repo, "checkout", "-q", "-b", "LPD-1")
		self.commit(self.repo, "own")

		# merge-base(master, HEAD) leaves 4 commits, masterBrian leaves 1.
		self.assertEqual(self.brian, self.forkPoint("master"))

	def testBranchOnMasterForksFromMaster(self):
		self.git(self.repo, "checkout", "-q", "-b", "LPD-1", "master")
		self.commit(self.repo, "own")

		self.assertEqual(self.start, self.forkPoint("master"))
		self.assertEqual(self.start, self.forkPoint("masterBrian"))

	def testMissingMirrorRefIsSkipped(self):
		self.git(self.repo, "checkout", "-q", "-b", "LPD-1")
		self.commit(self.repo, "own")

		# upstream/master and brian/master do not exist here.
		result = self.bash(
			self.repo,
			'LFR_GIT_MASTER_MIRRORS=("master:upstream")\n'
			"_lfrGitForkPoint master")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(self.start, result.stdout.strip())

	def testMissingTargetFails(self):
		result = self.bash(self.repo, "_lfrGitForkPoint nothing")

		self.assertNotEqual(0, result.returncode)
		self.assertEqual("", result.stdout.strip())


class RebaseStackTest(LfrGitTestCase):
	"""lfrGitRebaseStack: each pull onto the new head of the pull below."""

	def setUp(self):
		super().setUp()

		self.repo = self.init("portal")

		self.commit(self.repo, "start")

	def backups(self):
		return self.git(
			self.repo, "for-each-ref", "--format=%(refname:short) %(objectname)",
			"refs/heads/backup/").splitlines()

	def base(self, branch):
		return self.git(
			self.repo, "config", "--get", "branch.%s.lfrScopeBase" % branch)

	def stack(self, *branches):
		"""Record the stack on each branch of it. The lowest is checked out."""

		for branch in branches:
			self.git(
				self.repo, "config", "branch.%s.lfrStack" % branch,
				" ".join(branches))

	def worktree(self, branch):
		path = os.path.join(self.root, "wt-" + branch)

		self.git(self.repo, "worktree", "add", "-q", path, branch)

		return path

	def twoPulls(self):
		"""A with a1 a2, B with b1 b2 on A, B in its own worktree."""

		self.git(self.repo, "checkout", "-q", "-b", "A")
		self.commit(self.repo, "a1")
		self.oldA = self.commit(self.repo, "a2")
		self.git(self.repo, "checkout", "-q", "-b", "B")
		self.commit(self.repo, "b1")
		self.oldB = self.commit(self.repo, "b2")
		self.git(self.repo, "checkout", "-q", "A")
		self.git(self.repo, "config", "branch.B.lfrScopeBase", self.oldA)
		self.stack("A", "B")

		self.wtB = self.worktree("B")

	def rewordA(self):
		self.git(self.repo, "commit", "-q", "--amend", "-m", "a2 reworded")

		return self.head(self.repo, "A")

	def assertOnto(self, branch, base, count):
		self.git(self.repo, "merge-base", "--is-ancestor", base, branch)
		self.assertEqual(
			str(count),
			self.git(self.repo, "rev-list", "--count", base + ".." + branch))

	def testRebasesOntoTheNewHeadAndKeepsABackup(self):
		self.twoPulls()

		newA = self.rewordA()
		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertOnto("B", newA, 2)
		self.assertEqual(newA, self.base("B"))

		# The old head of A is not under B any more.
		self.assertNotEqual(
			0,
			subprocess.run(
				["git", "-C", self.repo, "merge-base", "--is-ancestor",
				 self.oldA, "B"], env=self.env).returncode)

		# The worktree of B moved with its branch.
		self.assertEqual(self.head(self.repo, "B"), self.head(self.wtB, "HEAD"))

		backups = self.backups()

		self.assertEqual(1, len(backups), backups)
		self.assertRegex(backups[0], r"^backup/B-pre-stack-\d{8}-\d{6} ")
		self.assertEqual(self.oldB, backups[0].split()[1])
		self.assertIn("git -C %s reset --hard backup/B-pre-stack-" % self.wtB,
			result.stdout)

		# The log is in the temporary log folder.
		logs = os.listdir(os.path.join(self.log_dir, "portal"))

		self.assertEqual(1, len(logs), logs)

		log = read(os.path.join(self.log_dir, "portal", logs[0]))

		self.assertIn("B: base %s found in the reflog of refs/heads/A" %
			self.oldA, log)
		self.assertIn("B: backup backup/B-pre-stack-", log)
		self.assertTrue(log.endswith("done\n"), log)

		# Nothing was pushed: the stub log is empty.
		self.assertEqual([], self.stub_calls())

	def testEachBranchGetsABackupOfItsOldHead(self):
		self.git(self.repo, "checkout", "-q", "-b", "A")
		oldA = self.commit(self.repo, "a1")
		self.git(self.repo, "checkout", "-q", "-b", "B")
		oldB = self.commit(self.repo, "b1")
		self.git(self.repo, "checkout", "-q", "-b", "C")
		oldC = self.commit(self.repo, "c1")
		self.git(self.repo, "checkout", "-q", "A")
		self.git(self.repo, "config", "branch.B.lfrScopeBase", oldA)
		self.git(self.repo, "config", "branch.C.lfrScopeBase", oldB)
		self.stack("A", "B", "C")
		self.worktree("B")
		self.worktree("C")

		newA = self.rewordA()
		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(0, result.returncode, result.stderr)

		newB = self.head(self.repo, "B")

		self.assertOnto("B", newA, 1)
		self.assertOnto("C", newB, 1)
		self.assertEqual(newA, self.base("B"))
		self.assertEqual(newB, self.base("C"))

		backups = dict(
			(line.split()[0].split("-pre-stack-")[0], line.split()[1])
			for line in self.backups())

		self.assertEqual({"backup/B": oldB, "backup/C": oldC}, backups)

	def testStopsWhenTheBaseHoldsCommitsThatTheLowerPullDoesNotHave(self):
		self.git(self.repo, "checkout", "-q", "-b", "A")
		self.commit(self.repo, "a1")

		# B is built on x, a commit on top of A that A never had.
		self.git(self.repo, "checkout", "-q", "-b", "B")
		x = self.commit(self.repo, "x")
		oldB = self.commit(self.repo, "b1")
		self.git(self.repo, "checkout", "-q", "A")
		self.git(self.repo, "config", "branch.B.lfrScopeBase", x)
		self.stack("A", "B")
		self.worktree("B")
		self.rewordA()

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode, result.stdout)
		self.assertIn("The rebase would drop them:", result.stderr)
		self.assertIn(x[:7], result.stderr)
		self.assertEqual(oldB, self.head(self.repo, "B"))
		self.assertEqual(x, self.base("B"))
		self.assertEqual([], self.backups())

		log = read(os.path.join(
			self.log_dir, "portal", os.listdir(
				os.path.join(self.log_dir, "portal"))[0]))

		self.assertIn("B: STOP, the rebase would drop: " + x, log)

	def testForceRebasesAndDropsTheCommitsUnderTheBase(self):
		self.git(self.repo, "checkout", "-q", "-b", "A")
		self.commit(self.repo, "a1")
		self.git(self.repo, "checkout", "-q", "-b", "B")
		x = self.commit(self.repo, "x")
		oldB = self.commit(self.repo, "b1")
		self.git(self.repo, "checkout", "-q", "A")
		self.git(self.repo, "config", "branch.B.lfrScopeBase", x)
		self.stack("A", "B")
		self.worktree("B")

		newA = self.rewordA()
		result = self.bash(self.repo, "lfrGitRebaseStack -f")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertOnto("B", newA, 1)
		self.assertEqual(
			"b1", self.git(self.repo, "log", "--format=%s", "-1", "B"))

		backups = self.backups()

		self.assertEqual(1, len(backups), backups)
		self.assertEqual(oldB, backups[0].split()[1])

	def testBaseOutOfTheReflogWithAllCommitsInTheLowerPullRebases(self):
		self.twoPulls()

		newA = self.rewordA()

		# The reflog of A is gone, so the check uses git cherry. The old a1
		# and a2 have the same patch as the new ones, so no commit is lost.
		os.remove(os.path.join(self.repo, ".git", "logs", "refs", "heads", "A"))

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertOnto("B", newA, 2)
		self.assertEqual(1, len(self.backups()))

	def testBaseInTheReflogOfTheRemoteBranchRebases(self):
		self.twoPulls()

		# A new a2 with another patch: git cherry gives "+" for the old a2.
		self.git(self.repo, "reset", "-q", "--hard", "HEAD~1")
		write(os.path.join(self.repo, "a2.txt"), "changed\n")
		self.git(self.repo, "add", "-A")
		self.git(self.repo, "commit", "-q", "-m", "a2 changed")

		newA = self.head(self.repo, "A")

		os.remove(os.path.join(self.repo, ".git", "logs", "refs", "heads", "A"))

		without = self.bash(self.repo, "lfrGitRebaseStack -n")

		self.assertEqual(1, without.returncode, without.stdout)
		self.assertIn(self.oldA[:7], without.stderr)

		# The reflog of origin/A holds the old head, so the base is an old
		# head of A and the rebase goes on.
		for head in (self.oldA, newA):
			self.git(
				self.repo, "update-ref", "-m", "push", "refs/remotes/origin/A",
				head)

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertOnto("B", newA, 2)
		self.assertEqual(newA, self.base("B"))

	def testDryRunMovesNothing(self):
		self.twoPulls()
		self.rewordA()

		result = self.bash(self.repo, "lfrGitRebaseStack -n")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("B: replay its 2 own commit(s)", result.stdout)
		self.assertIn("Dry run: nothing was rebased.", result.stdout)
		self.assertEqual(self.oldB, self.head(self.repo, "B"))
		self.assertEqual(self.oldA, self.base("B"))
		self.assertEqual([], self.backups())

	def testBranchAlreadyOnTheLowerPullIsLeftAlone(self):
		self.twoPulls()

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("B: already on A", result.stdout)
		self.assertEqual(self.oldB, self.head(self.repo, "B"))
		self.assertEqual([], self.backups())

	def testStopsWhenTheBranchHasNoWorktree(self):
		self.twoPulls()
		self.git(self.repo, "worktree", "remove", self.wtB)
		self.rewordA()

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode)
		self.assertIn("B is not checked out in a worktree", result.stderr)
		self.assertEqual(self.oldB, self.head(self.repo, "B"))
		self.assertEqual([], self.backups())

	def testStopsWhenTheWorktreeIsDirty(self):
		self.twoPulls()
		self.rewordA()
		write(os.path.join(self.wtB, "b1.txt"), "changed\n")

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode)
		self.assertIn("uncommitted changes in " + self.wtB, result.stderr)
		self.assertEqual(self.oldB, self.head(self.repo, "B"))
		self.assertEqual([], self.backups())

	def testStopsWhenTheWorktreeIsBusy(self):
		self.twoPulls()
		self.rewordA()
		write(self.git(
			self.wtB, "rev-parse", "--path-format=absolute", "--git-path",
			"MERGE_HEAD"))

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode)
		self.assertIn("not rebasing B: a merge is under way there",
			result.stderr)
		self.assertEqual([], self.backups())

	def testStopsOnAConflictAndKeepsTheBackup(self):
		self.twoPulls()

		# The new A changes the line that b1 adds, so b1 conflicts.
		write(os.path.join(self.repo, "b1.txt"), "from A\n")
		self.git(self.repo, "add", "-A")
		self.git(self.repo, "commit", "-q", "-m", "a3")

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode)
		self.assertIn("B stopped on a conflict", result.stderr)

		# The base is not recorded, and the backup holds the old head.
		self.assertEqual(self.oldA, self.base("B"))
		self.assertEqual(self.oldB, self.backups()[0].split()[1])

		self.git(self.wtB, "rebase", "--abort")

	def testNoStackOrNoBaseFails(self):
		self.twoPulls()

		self.git(self.repo, "config", "--unset", "branch.B.lfrScopeBase")

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode)
		self.assertIn("B has no recorded base commit", result.stderr)

		self.git(self.repo, "config", "--unset", "branch.A.lfrStack")

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode)
		self.assertIn("A has no stack", result.stderr)

	def testBaseThatIsNotUnderTheBranchFails(self):
		self.twoPulls()

		other = self.git(
			self.repo, "commit-tree", "-m", "other",
			self.git(self.repo, "rev-parse", "HEAD^{tree}"))

		self.git(self.repo, "config", "branch.B.lfrScopeBase", other)

		result = self.bash(self.repo, "lfrGitRebaseStack")

		self.assertEqual(1, result.returncode)
		self.assertIn("is not under B", result.stderr)
		self.assertEqual(self.oldB, self.head(self.repo, "B"))


class UpdateMasterTest(LfrGitTestCase):
	"""lfrGitUpdateMaster updates only the mirrors, on the fake fork."""

	def setUp(self):
		super().setUp()

		self.upstream = self.bare("upstream.git")
		self.brian = self.bare("brian.git")
		self.fork = self.bare("fork.git")

		seed = os.path.join(self.root, "seed")

		subprocess.run(
			["git", "clone", "-q", self.upstream, seed], capture_output=True,
			check=True, env=self.env)
		self.commit(seed, "start")

		for remote in (self.upstream, self.brian, self.fork):
			self.git(seed, "push", "-q", remote, "master")

		# The work clone: origin is the fork, master tracks upstream/master.
		self.work = os.path.join(self.root, "portal")

		subprocess.run(
			["git", "clone", "-q", self.fork, self.work], capture_output=True,
			check=True, env=self.env)
		self.git(self.work, "remote", "add", "upstream", self.upstream)
		self.git(self.work, "remote", "add", "brian", self.brian)
		self.git(self.work, "fetch", "-q", "upstream")
		self.git(self.work, "branch", "-q", "-u", "upstream/master", "master")
		self.git(self.work, "checkout", "-q", "-b", "LPD-1")
		self.commit(self.work, "own")
		self.git(self.work, "push", "-q", "origin", "LPD-1")
		self.feature = self.head(self.work, "LPD-1")

		# The sources move on.
		self.newUpstream = self.commit(seed, "upstream1")
		self.git(seed, "push", "-q", self.upstream, "master")
		self.newBrian = self.commit(seed, "brian1")
		self.git(seed, "push", "-q", self.brian, "master")

		for bare in (self.upstream, self.brian):
			hook = os.path.join(bare, "hooks", "pre-receive")

			write(hook, REFUSE_HOOK % self.refused_log)
			os.chmod(hook, 0o755)

		self.sources = self.refs(self.upstream) + self.refs(self.brian)

	def bare(self, name):
		path = os.path.join(self.root, name)

		subprocess.run(
			["git", "init", "-q", "--bare", path], check=True, env=self.env)

		return path

	def refs(self, repo):
		return self.git(repo, "for-each-ref", "--format=%(refname) %(objectname)")

	def assertSourcesUntouched(self):
		self.assertEqual(
			self.sources, self.refs(self.upstream) + self.refs(self.brian))
		self.assertFalse(
			os.path.exists(self.refused_log),
			os.path.exists(self.refused_log) and read(self.refused_log))

	def testUpdatesOnlyTheMirrorsOfTheFork(self):
		result = self.bash(self.work, "lfrGitUpdateMaster")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)

		# The fork mirrors are the source heads, and LPD-1 did not move.
		self.assertEqual(self.newUpstream, self.head(self.fork, "master"))
		self.assertEqual(self.newBrian, self.head(self.fork, "masterBrian"))
		self.assertEqual(self.feature, self.head(self.fork, "LPD-1"))
		self.assertEqual(
			["refs/heads/LPD-1", "refs/heads/master", "refs/heads/masterBrian"],
			sorted(line.split()[0] for line in self.refs(self.fork).splitlines()))

		# The local mirrors moved, and the branch of the work did not.
		self.assertEqual(self.newUpstream, self.head(self.work, "master"))
		self.assertEqual(self.newBrian, self.head(self.work, "masterBrian"))
		self.assertEqual(self.feature, self.head(self.work, "LPD-1"))
		self.assertEqual(
			"refs/heads/LPD-1", self.git(self.work, "symbolic-ref", "HEAD"))

		self.assertSourcesUntouched()

		# The fork sync goes to the stub of gh, with the fake org.
		self.assertEqual(
			[
				"gh repo sync fake-org/liferay-portal --source "
				"fake-upstream/liferay-portal"],
			self.stub_calls())

		logs = os.listdir(os.path.join(self.log_dir, "portal"))

		self.assertEqual(1, len(logs), logs)
		self.assertIn("_update-master_", logs[0])

	def testForkThatDivergedIsForceUpdated(self):
		# The fork holds a master commit that the source does not have.
		other = os.path.join(self.root, "other")

		subprocess.run(
			["git", "clone", "-q", self.fork, other], capture_output=True,
			check=True, env=self.env)
		self.commit(other, "stray")
		self.git(other, "push", "-q", "origin", "master")
		self.git(self.work, "fetch", "-q", "origin")

		result = self.bash(self.work, "lfrGitUpdateMaster")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertIn("force-updating with --force-with-lease", result.stdout)
		self.assertEqual(self.newUpstream, self.head(self.fork, "master"))
		self.assertSourcesUntouched()

	def testMirrorCheckedOutInAWorktreeMovesThere(self):
		wt = os.path.join(self.root, "wt-master")

		self.git(self.work, "worktree", "add", "-q", wt, "master")

		result = self.bash(self.work, "lfrGitUpdateMaster")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertEqual(self.newUpstream, self.head(wt, "HEAD"))
		self.assertTrue(os.path.exists(os.path.join(wt, "upstream1.txt")))
		self.assertEqual("", self.git(wt, "status", "--porcelain"))

	def testBadMirrorSpecIsSkipped(self):
		result = self.bash(
			self.work,
			'LFR_GIT_MASTER_MIRRORS=("broken" "master:upstream")\n'
			"lfrGitUpdateMaster")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertIn("bad mirror spec 'broken'", result.stdout)
		self.assertEqual(self.newUpstream, self.head(self.fork, "master"))
		self.assertIsNone(self.headOrNone(self.fork, "masterBrian"))

	def headOrNone(self, repo, ref):
		result = subprocess.run(
			["git", "-C", repo, "rev-parse", "--verify", "-q", ref],
			capture_output=True, env=self.env, text=True)

		return result.stdout.strip() or None

	def testUpdateReposUpdatesTheOtherRepoOnce(self):
		# An EE checkout: its remotes name liferay-portal-ee.
		eeUpstream = self.bare("liferay-portal-ee-upstream.git")
		eeFork = self.bare("liferay-portal-ee-fork.git")
		eeSeed = os.path.join(self.root, "ee-seed")

		subprocess.run(
			["git", "clone", "-q", eeUpstream, eeSeed], capture_output=True,
			check=True, env=self.env)
		self.commit(eeSeed, "ee-start")
		self.git(eeSeed, "push", "-q", eeFork, "master")
		eeNew = self.commit(eeSeed, "ee-new")
		self.git(eeSeed, "push", "-q", eeUpstream, "master")

		ee = os.path.join(self.root, "ee")

		subprocess.run(
			["git", "clone", "-q", eeFork, ee], capture_output=True,
			check=True, env=self.env)
		self.git(ee, "remote", "add", "upstream", eeUpstream)
		self.git(ee, "checkout", "-q", "-b", "LPD-2")

		# The work repo itself (also as a worktree path) and a missing path
		# are skipped.
		wt = os.path.join(self.root, "wt-other")

		self.git(self.work, "worktree", "add", "-q", "-b", "other", wt)

		result = self.bash(
			self.work,
			'LFR_GIT_UPDATE_REPOS=("%s" "%s" "%s" "%s")\nlfrGitUpdateMaster' % (
				ee, os.path.join(self.root, "missing"), self.work, wt))

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertIn("is not a git repo; skipping.", result.stdout)
		self.assertEqual(eeNew, self.head(eeFork, "master"))
		self.assertEqual(eeNew, self.head(ee, "master"))

		# The EE checkout uses LFR_GIT_MASTER_MIRRORS_EE: no masterBrian.
		self.assertIsNone(self.headOrNone(eeFork, "masterBrian"))
		self.assertEqual(
			[
				"gh repo sync fake-org/liferay-portal --source "
				"fake-upstream/liferay-portal",
				"gh repo sync fake-org/liferay-portal-ee --branch master "
				"--source fake-upstream/liferay-portal-ee --branch master"],
			self.stub_calls())
		self.assertSourcesUntouched()

	def testUnknownFlagAndTargetWithoutRebaseFail(self):
		result = self.bash(self.work, "lfrGitUpdateMaster -x")

		self.assertEqual(1, result.returncode)
		self.assertIn("unknown flag '-x'", result.stderr)

		result = self.bash(self.work, "lfrGitUpdateMaster -a -p")

		self.assertEqual(1, result.returncode)
		self.assertIn("does not combine with -a", result.stdout)

		# Both refusals come before a fetch or a push.
		self.assertEqual(self.feature, self.head(self.fork, "LPD-1"))
		self.assertNotEqual(self.newUpstream, self.head(self.fork, "master"))
		self.assertEqual([], self.stub_calls())

	def allowPushToUpstream(self):
		os.remove(os.path.join(self.upstream, "hooks", "pre-receive"))

	def seedClone(self):
		seed = os.path.join(self.root, "seed")

		self.git(seed, "fetch", "-q", self.upstream, "master")

		return seed

	def testPatchBranchOnAnUpdateTagIsNotSynced(self):
		# An update tag on a line of its own, and a branch built on it whose
		# name does not say that it is a patch.
		self.allowPushToUpstream()

		seed = self.seedClone()

		self.git(seed, "checkout", "-q", "-b", "patchline", "master~2")
		self.commit(seed, "update-fix")
		self.git(seed, "tag", "2026.q1.3")
		self.git(seed, "push", "-q", self.upstream, "refs/tags/2026.q1.3")
		self.git(self.work, "fetch", "-q", "upstream", "refs/tags/2026.q1.3:refs/tags/2026.q1.3")
		self.git(self.work, "checkout", "-q", "-b", "LPD-3-hotfix", "2026.q1.3")
		patch = self.commit(self.work, "patch-own")

		result = self.bash(self.work, "lfrGitUpdateMaster -r")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertIn("is a patch or build patch branch", result.stdout)
		self.assertEqual(patch, self.head(self.work, "LPD-3-hotfix"))

		# An explicit master target does not change that.
		result = self.bash(self.work, "lfrGitUpdateMaster -r upstream")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertEqual(patch, self.head(self.work, "LPD-3-hotfix"))

	def testBuildPatchBranchWithFixPackMergeIsNotSynced(self):
		self.git(self.work, "checkout", "-q", "-b", "fp", "master")
		self.commit(self.work, "fp-fix")
		self.git(self.work, "tag", "fix-pack-fix-1")
		self.git(self.work, "checkout", "-q", "-b", "LPP-9-build", "master")
		self.git(
			self.work, "merge", "-q", "--no-ff", "-m",
			"Merge tag 'fix-pack-fix-1' into 1", "fix-pack-fix-1")
		build = self.head(self.work, "LPP-9-build")

		result = self.bash(self.work, "lfrGitUpdateMaster -r")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertIn("is a patch or build patch branch", result.stdout)
		self.assertEqual(build, self.head(self.work, "LPP-9-build"))

	def testReleaseBranchIsUpdatedFirstThenRebasedOntoIt(self):
		self.allowPushToUpstream()

		seed = self.seedClone()

		self.git(seed, "checkout", "-q", "-b", "release-2026.q1", "master~2")
		self.commit(seed, "release1")
		self.git(seed, "push", "-q", self.upstream, "release-2026.q1")
		self.git(self.work, "fetch", "-q", "upstream", "release-2026.q1")
		self.git(
			self.work, "checkout", "-q", "-b", "LPD-4-release-2026.q1",
			"upstream/release-2026.q1")
		self.commit(self.work, "backport-own")

		# The release moves on after the branch was made.
		newRelease = self.commit(seed, "release2")
		self.git(seed, "push", "-q", self.upstream, "release-2026.q1")

		result = self.bash(self.work, "lfrGitUpdateMaster -r")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)

		# The release was updated (local and fork), and the branch sits on it,
		# not on master.
		self.assertEqual(newRelease, self.head(self.work, "release-2026.q1"))
		self.assertEqual(newRelease, self.head(self.fork, "release-2026.q1"))
		self.assertEqual(
			newRelease, self.head(self.work, "LPD-4-release-2026.q1~1"))
		self.assertNotEqual(
			"0", self.git(
				self.work, "rev-list", "--count",
				"LPD-4-release-2026.q1..upstream/master"))

		# A master target is refused for a release branch.
		result = self.bash(self.work, "lfrGitUpdateMaster -r upstream")

		self.assertEqual(1, result.returncode)
		self.assertIn("syncs only with upstream/release-2026.q1", result.stdout)

	def testMaintenanceBranchIsUpdatedFirstThenRebasedOntoIt(self):
		self.allowPushToUpstream()

		seed = self.seedClone()

		self.git(seed, "checkout", "-q", "-b", "7.3.x", "master~2")
		self.commit(seed, "maintenance1")
		self.git(seed, "push", "-q", self.upstream, "7.3.x")
		self.git(self.work, "fetch", "-q", "upstream", "7.3.x")
		self.git(
			self.work, "checkout", "-q", "-b", "LPS-5-7.3.x", "upstream/7.3.x")
		self.commit(self.work, "backport73-own")
		newMaintenance = self.commit(seed, "maintenance2")
		self.git(seed, "push", "-q", self.upstream, "7.3.x")

		result = self.bash(self.work, "lfrGitUpdateMaster -r")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertEqual(newMaintenance, self.head(self.work, "7.3.x"))
		self.assertEqual(newMaintenance, self.head(self.work, "LPS-5-7.3.x~1"))
		self.assertNotEqual(
			"0", self.git(
				self.work, "rev-list", "--count", "LPS-5-7.3.x..upstream/master"))

	def testPatchBranchOnAFixPackTagIsNotSynced(self):
		self.allowPushToUpstream()

		seed = self.seedClone()

		self.git(seed, "checkout", "-q", "-b", "fixpackline", "master~2")
		self.commit(seed, "fix-pack-content")
		self.git(seed, "tag", "fix-pack-dxp-36-7310")
		self.git(seed, "push", "-q", self.upstream, "refs/tags/fix-pack-dxp-36-7310")
		self.git(
			self.work, "fetch", "-q", "upstream",
			"refs/tags/fix-pack-dxp-36-7310:refs/tags/fix-pack-dxp-36-7310")
		self.git(
			self.work, "checkout", "-q", "-b", "LPS-6-hotfix",
			"fix-pack-dxp-36-7310")
		patch = self.commit(self.work, "fixpack-own")

		result = self.bash(self.work, "lfrGitUpdateMaster -r")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertIn("is a patch or build patch branch", result.stdout)
		self.assertEqual(patch, self.head(self.work, "LPS-6-hotfix"))

	def pushMaintenanceLine(self, seed, commits):
		self.git(seed, "checkout", "-q", "-b", "7.3.x", "master~2")

		for index in range(commits):
			self.commit(seed, "maintenance-line-%d" % index)

		self.git(seed, "push", "-q", self.upstream, "7.3.x")
		self.git(self.work, "fetch", "-q", "upstream", "7.3.x")

	def testBranchBaseFromTheNameTheTagsAndTheCommits(self):
		self.allowPushToUpstream()

		seed = self.seedClone()

		self.pushMaintenanceLine(seed, 3)

		# A GA tag on a line of its own.
		self.git(seed, "checkout", "-q", "-b", "galine", "master~2")
		self.commit(seed, "ga-content")
		self.git(seed, "tag", "7.3.10-ga1")
		self.git(seed, "push", "-q", self.upstream, "refs/tags/7.3.10-ga1")
		self.git(
			self.work, "fetch", "-q", "upstream",
			"refs/tags/7.3.10-ga1:refs/tags/7.3.10-ga1")
		self.git(self.work, "branch", "-q", "LPS-8-hotfix", "7.3.10-ga1")

		# A branch on 7.3.x whose name does not end with the release.
		self.git(self.work, "checkout", "-q", "-b", "7.3.x_LPS-7", "upstream/7.3.x")
		self.commit(self.work, "misnamed-own")
		self.git(self.work, "checkout", "-q", "LPD-1")

		cases = {
			"LPD-1": "master",
			"LPD-4-release-2026.q2": "release release-2026.q2",
			"LPS-9-7.3.x": "release 7.3.x",
			"LPS-9-7.3.x-private": "release 7.3.x-private",
			"LPS-8-hotfix": "patch",
			"LPS-10-fix-pack-dxp-16-7110": "patch",
			"7.3.x_LPS-7": "release 7.3.x",
		}

		for branch, expected in cases.items():
			with self.subTest(branch=branch):
				result = self.bash(
					self.work,
					"LFR_GIT_REBASE_MAX=2\n_lfrGitBranchBase '%s'" % branch)

				self.assertEqual(
					expected, result.stdout.strip(),
					result.stdout + result.stderr)

	def testBranchWithNoReleaseInTheNameIsRebasedOntoItsRelease(self):
		self.allowPushToUpstream()

		seed = self.seedClone()

		self.pushMaintenanceLine(seed, 3)
		self.git(self.work, "checkout", "-q", "-b", "7.3.x_LPS-7", "upstream/7.3.x")
		self.commit(self.work, "misnamed-own")
		newMaintenance = self.commit(seed, "maintenance-new")
		self.git(seed, "push", "-q", self.upstream, "7.3.x")

		result = self.bash(
			self.work, "LFR_GIT_REBASE_MAX=2\nlfrGitUpdateMaster -r")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertEqual(newMaintenance, self.head(self.work, "7.3.x"))
		self.assertEqual(newMaintenance, self.head(self.work, "7.3.x_LPS-7~1"))

	def testAllSkipsPatchBranchAndRebasesTheOthers(self):
		wt = os.path.join(self.root, "wt-build")

		self.git(self.work, "tag", "fix-pack-fix-2", "LPD-1")
		self.git(self.work, "worktree", "add", "-q", "-b", "LPP-8-build", wt, "master")
		self.git(
			wt, "merge", "-q", "--no-ff", "-m",
			"Merge tag 'fix-pack-fix-2' into 2", "fix-pack-fix-2")
		build = self.head(wt, "LPP-8-build")

		result = self.bash(self.work, "lfrGitUpdateMaster -a")

		self.assertEqual(0, result.returncode, result.stdout + result.stderr)
		self.assertIn(
			"skipped  LPP-8-build in wt-build: a patch or build patch branch",
			result.stdout)
		self.assertIn(
			"rebased  LPD-1 in portal onto upstream/master", result.stdout)
		self.assertEqual(build, self.head(wt, "LPP-8-build"))
		self.assertEqual(self.newUpstream, self.head(self.work, "LPD-1~1"))


if __name__ == "__main__":
	unittest.main()
