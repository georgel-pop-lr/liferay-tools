#!/usr/bin/env python3
"""Logic tests of LfrCommon/lfr-master.sh, on fake data only.

lfr-master.sh says if a ticket key is in master. A logic bug says "NOT merged"
for a fix that Brian merged, or "merged" for a fix that is not there. Each test
makes its own git repos in a temporary folder: fake bare "upstream" and
"brian" repos, a full clone, and a shallow clone (the EE case). No test reads
or changes a real repo, and each fetch goes to a fake bare repo.

- lfrGitMerged: merged and NOT merged, the refs that hold the commit, the key
  boundaries, the fetch and -n, -C, the default clone, and the errors.
- lfrGitMerged in a shallow clone: it reads master from the full clone when
  the two clones have the same upstream/master, and else from the shallow one.
- _lfrMasterDir, _lfrMasterRefs, _lfrMasterFetch, and _lfrBranchBase.

Each function runs in "bash -c" with a fake HOME, a temporary gitconfig, and
stubs first on PATH. LFR_REPO_ROOTS and LFR_REPO_PRIORITY point at the fake
full clone.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_master.py
"""

import os
import re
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
	"ant", "createdb", "curl", "docker", "dropdb", "gh", "gradlew", "idea",
	"jira", "lfrBundles", "notify-send", "psql", "ssh", "tmux", "xdg-open",
	"yarn"]

# The source of the tool, then the settings that point the full clone at the
# fake data.
PRELUDE = """
source "${LFRTOOLS}/LfrCommon/lfr-master.sh" || exit 90
LFR_REPO_ROOTS=("${TEST_ROOTS}")
LFR_REPO_PRIORITY=("full")
"""


def write(path, text="x\n"):
	os.makedirs(os.path.dirname(path), exist_ok=True)

	with open(path, "w", encoding="utf-8") as file:
		file.write(text)


class LfrMasterTestCase(unittest.TestCase):
	"""A fake HOME, a gitconfig of its own, stubs, and a bash runner."""

	def setUp(self):
		self.folder = tempfile.TemporaryDirectory(prefix="test-lfr-master-")
		self.addCleanup(self.folder.cleanup)

		self.root = os.path.realpath(self.folder.name)

		home = os.path.join(self.root, "home")
		stubs = os.path.join(self.root, "stubs")
		tmp = os.path.join(self.root, "tmp")

		self.roots = os.path.join(self.root, "roots")

		for folder in (home, stubs, tmp, self.roots):
			os.makedirs(folder)

		self.stub_log = os.path.join(self.root, "stub.log")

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
			"[advice]\n\tdetachedHead = false\n"
			"[protocol \"file\"]\n\tallow = always\n")

		self.env = {
			"GIT_CONFIG_GLOBAL": config,
			"GIT_CONFIG_NOSYSTEM": "1",
			"GIT_CEILING_DIRECTORIES": self.root,
			"HOME": home,
			"LANG": "C",
			"LC_ALL": "C",
			"LFRTOOLS": LFRTOOLS,
			"PATH": stubs + ":/usr/bin:/bin",
			"TEST_ROOTS": self.roots,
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

	def bare(self, name):
		path = os.path.join(self.root, name)

		subprocess.run(
			["git", "init", "-q", "--bare", path], check=True, env=self.env)

		return path

	def clone(self, source, path, *args):
		subprocess.run(
			["git", "clone", "-q", "-o", "upstream", *args, source, path],
			capture_output=True, check=True, env=self.env)

		return path

	def commit(self, repo, message):
		name = re.sub(r"\W+", "-", message)

		write(os.path.join(repo, name + ".txt"), message + "\n")
		self.git(repo, "add", "-A")
		self.git(repo, "commit", "-q", "-m", message)

		return self.git(repo, "rev-parse", "HEAD")

	def head(self, repo, ref):
		return self.git(repo, "rev-parse", "--verify", "-q", ref)

	def init(self, name):
		repo = os.path.join(self.root, name)

		subprocess.run(["git", "init", "-q", repo], check=True, env=self.env)

		return repo

	def stub_calls(self):
		if not os.path.exists(self.stub_log):
			return []

		with open(self.stub_log, encoding="utf-8") as file:
			return file.read().splitlines()


class MasterFixture(LfrMasterTestCase):
	"""Fake upstream and brian repos, a full clone, and a shallow clone.

	upstream/master: LPD-1 old fix, LPD-12 other fix, LPD-2 first, LPD-2
	second. brian/master: the same, plus LPD-9 brian only.
	"""

	def setUp(self):
		super().setUp()

		self.upstream = self.bare("upstream.git")
		self.brian = self.bare("brian.git")

		self.seed = self.init("seed")

		self.old = self.commit(self.seed, "LPD-1 old fix")
		self.commit(self.seed, "LPD-12 other fix")
		self.commit(self.seed, "LPD-2 first")
		self.second = self.commit(self.seed, "LPD-2 second")

		self.git(self.seed, "push", "-q", self.upstream, "master")
		self.git(self.seed, "push", "-q", self.brian, "master")

		self.brianOnly = self.commit(self.seed, "LPD-9 brian only")

		self.git(self.seed, "push", "-q", self.brian, "master")
		self.git(self.seed, "reset", "-q", "--hard", self.second)

		# The full clone, at the path of LFR_REPO_ROOTS and LFR_REPO_PRIORITY.
		self.full = self.clone(
			self.upstream, os.path.join(self.roots, "full"))

		self.git(self.full, "remote", "add", "brian", self.brian)
		self.git(self.full, "fetch", "-q", "brian")

		# The EE clone: shallow, one commit deep.
		self.ee = self.clone(
			"file://" + self.upstream, os.path.join(self.root, "ee"),
			"--depth", "1")

		self.assertEqual(
			"true",
			self.git(self.ee, "rev-parse", "--is-shallow-repository"))

	def merged(self, cwd, arguments):
		result = self.bash(cwd, "lfrGitMerged " + arguments)

		return result.returncode, result.stdout.splitlines(), result.stderr


class MergedTest(MasterFixture):
	"""lfrGitMerged on a full clone."""

	def testKeyInBothMastersShowsBothRefs(self):
		status, lines, stderr = self.merged(self.full, "-n LPD-1")

		self.assertEqual(0, status, stderr)
		self.assertEqual(1, len(lines), lines)
		self.assertRegex(
			lines[0],
			r"^LPD-1 merged %s \d{4}-\d{2}-\d{2} "
			r"upstream/master,brian/master  LPD-1 old fix$" % self.old[:7])

	def testKeyOnlyInBrianIsMergedInBrianOnly(self):
		status, lines, stderr = self.merged(self.full, "-n LPD-9")

		self.assertEqual(0, status, stderr)
		self.assertRegex(
			lines[0],
			r"^LPD-9 merged %s \S+ brian/master  LPD-9 brian only$" %
			self.brianOnly[:7])

	def testMissingKeyIsNotMerged(self):
		status, lines, stderr = self.merged(self.full, "-n LPD-404")

		self.assertEqual(0, status, stderr)
		self.assertEqual(["LPD-404 NOT merged"], lines)

	def testKeyMatchesOnlyAWholeKey(self):
		# LPD-12 is in master, LPD-123 and PD-12 are not.
		status, lines, stderr = self.merged(
			self.full, "-n LPD-123 PD-12 LPD-12")

		self.assertEqual(0, status, stderr)
		self.assertEqual("LPD-123 NOT merged", lines[0])
		self.assertEqual("PD-12 NOT merged", lines[1])
		self.assertTrue(lines[2].startswith("LPD-12 merged "), lines)
		self.assertEqual(3, len(lines), lines)

	def testLowerCaseKeyIsUpperCasedAndEachKeyGetsALine(self):
		status, lines, stderr = self.merged(self.full, "-n lpd-1 LPD-404")

		self.assertEqual(0, status, stderr)
		self.assertEqual(2, len(lines), lines)
		self.assertTrue(lines[0].startswith("LPD-1 merged "), lines)
		self.assertEqual("LPD-404 NOT merged", lines[1])

	def testNewestCommitOfTheKeyIsShown(self):
		status, lines, stderr = self.merged(self.full, "-n LPD-2")

		self.assertEqual(0, status, stderr)
		self.assertIn(" %s " % self.second[:7], lines[0])
		self.assertTrue(lines[0].endswith("  LPD-2 second"), lines)

	def testFetchFindsAKeyThatBrianMergedAfterTheLastFetch(self):
		new = self.commit(self.seed, "LPD-50 new on brian")

		self.git(self.seed, "push", "-q", "-f", self.brian, "master")

		# The local brian/master is old: -n reads it as it is.
		status, lines, stderr = self.merged(self.full, "-n LPD-50")

		self.assertEqual(["LPD-50 NOT merged"], lines)

		status, lines, stderr = self.merged(self.full, "LPD-50")

		self.assertEqual(0, status, stderr)
		self.assertEqual("", stderr)
		self.assertRegex(
			lines[0], r"^LPD-50 merged %s \S+ brian/master  " % new[:7])
		self.assertEqual(new, self.head(self.full, "brian/master"))

	def testFailedFetchWarnsAndStillAnswers(self):
		self.git(
			self.full, "remote", "set-url", "brian",
			os.path.join(self.root, "missing.git"))

		status, lines, stderr = self.merged(self.full, "LPD-1")

		self.assertEqual(0, status, stderr)
		self.assertIn("could not fetch brian/master", stderr)
		self.assertNotIn("could not fetch upstream/master", stderr)
		self.assertTrue(lines[0].startswith("LPD-1 merged "), lines)

	def testDashCReadsTheGivenClone(self):
		status, lines, stderr = self.merged(
			self.root, "-n -C %s LPD-9" % self.full)

		self.assertEqual(0, status, stderr)
		self.assertTrue(lines[0].startswith("LPD-9 merged "), lines)

	def testOutsideARepoReadsTheFirstPriorityClone(self):
		status, lines, stderr = self.merged(self.root, "-n LPD-9")

		self.assertEqual(0, status, stderr)
		self.assertTrue(lines[0].startswith("LPD-9 merged "), lines)

	def testNoKeyUnknownFlagAndNotARepoFail(self):
		status, lines, stderr = self.merged(self.full, "-n")

		self.assertEqual(1, status)
		self.assertIn("no ticket key", stderr)

		status, lines, stderr = self.merged(self.full, "-x LPD-1")

		self.assertEqual(1, status)
		self.assertIn("unknown flag '-x'", stderr)

		status, lines, stderr = self.merged(
			self.full, "-n -C %s LPD-1" % os.path.join(self.root, "nothing"))

		self.assertEqual(1, status)
		self.assertIn("is not a git repo", stderr)
		self.assertEqual([], lines)

	def testHelpReadsNothing(self):
		status, lines, stderr = self.merged(self.full, "-h LPD-1")

		self.assertEqual(0, status, stderr)
		self.assertIn("lfrGitMerged [-n] [-C dir] KEY...", lines[0])
		self.assertNotIn("LPD-1 merged", "\n".join(lines))

	def testCloneWithoutMasterRefFails(self):
		empty = self.init("empty")

		self.commit(empty, "LPD-1 local only")

		status, lines, stderr = self.merged(empty, "-n LPD-1")

		self.assertEqual(1, status)
		self.assertIn("has no master ref", stderr)
		self.assertEqual([], lines)

	def testOriginMasterIsTheFallbackRef(self):
		other = os.path.join(self.root, "other")

		subprocess.run(
			["git", "clone", "-q", self.upstream, other], capture_output=True,
			check=True, env=self.env)

		status, lines, stderr = self.merged(other, "-n LPD-1")

		self.assertEqual(0, status, stderr)
		self.assertRegex(lines[0], r"^LPD-1 merged \S+ \S+ origin/master  ")

	def testNoOutsideCommandIsCalled(self):
		self.merged(self.full, "LPD-1")

		self.assertEqual([], self.stub_calls())


class ShallowMergedTest(MasterFixture):
	"""lfrGitMerged in a shallow EE clone reads the full clone if it can."""

	def testOldKeyIsMergedThroughTheFullClone(self):
		status, lines, stderr = self.merged(self.ee, "-n LPD-1")

		self.assertEqual(0, status, stderr)
		self.assertIn(
			"%s is a shallow clone: master is read from %s." % (
				self.ee, self.full),
			stderr)

		# The full clone also has brian/master.
		self.assertRegex(
			lines[0],
			r"^LPD-1 merged %s \S+ upstream/master,brian/master  " %
			self.old[:7])

	def testFetchGoesToTheFullClone(self):
		new = self.commit(self.seed, "LPD-60 new on both")

		for bare in (self.upstream, self.brian):
			self.git(self.seed, "push", "-q", "-f", bare, "master")

		status, lines, stderr = self.merged(self.ee, "LPD-60")

		# The two clones have the same old head, so the check reads the full
		# clone and fetches there. The shallow clone does not move.
		self.assertEqual(0, status, stderr)
		self.assertIn("is a shallow clone", stderr)
		self.assertTrue(lines[0].startswith("LPD-60 merged "), lines)
		self.assertEqual(new, self.head(self.full, "upstream/master"))
		self.assertEqual(new, self.head(self.full, "brian/master"))
		self.assertEqual(self.second, self.head(self.ee, "upstream/master"))

	def testFullCloneWithAnotherHeadIsNotUsed(self):
		self.commit(self.seed, "LPD-70 later")
		self.git(self.seed, "push", "-q", "-f", self.upstream, "master")
		self.git(self.full, "fetch", "-q", "upstream")

		status, lines, stderr = self.merged(self.ee, "-n LPD-1")

		self.assertEqual(0, status, stderr)
		self.assertNotIn("is a shallow clone", stderr)

		# The shallow clone does not hold the old commit.
		self.assertEqual(["LPD-1 NOT merged"], lines)

	def testMissingFullCloneReadsTheShallowClone(self):
		self.env["TEST_ROOTS"] = os.path.join(self.root, "nowhere")

		status, lines, stderr = self.merged(self.ee, "-n LPD-1 LPD-2")

		self.assertEqual(0, status, stderr)
		self.assertEqual("LPD-1 NOT merged", lines[0])
		self.assertRegex(
			lines[1], r"^LPD-2 merged %s \S+ upstream/master  " %
			self.second[:7])


class MasterDirTest(MasterFixture):
	"""_lfrMasterDir: the clone itself, or the full clone."""

	def masterDir(self, cwd, dir):
		result = self.bash(cwd, '_lfrMasterDir "%s"' % dir)

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.strip(), result.stderr

	def testFullCloneIsItself(self):
		self.assertEqual((self.full, ""), self.masterDir(self.root, self.full))

	def testShallowCloneWithTheSameHeadIsTheFullClone(self):
		dir, stderr = self.masterDir(self.root, self.ee)

		self.assertEqual(self.full, dir)
		self.assertIn("is a shallow clone", stderr)

	def testShallowCloneWithAnotherHeadIsItself(self):
		self.git(
			self.full, "update-ref", "refs/remotes/upstream/master",
			self.old)

		self.assertEqual((self.ee, ""), self.masterDir(self.root, self.ee))

	def testShallowCloneWithoutUpstreamMasterIsItself(self):
		self.git(self.ee, "update-ref", "-d", "refs/remotes/upstream/master")
		self.git(self.full, "update-ref", "-d", "refs/remotes/upstream/master")

		# Both heads are empty, but an empty head never picks the full clone.
		self.assertEqual((self.ee, ""), self.masterDir(self.root, self.ee))

	def testFullPathInsideTheShallowRepoIsItself(self):
		# The full path is a worktree of the shallow clone: the same repo.
		os.rename(self.full, os.path.join(self.root, "full-moved"))
		self.git(
			self.ee, "worktree", "add", "-q", "--detach",
			os.path.join(self.roots, "full"))

		self.assertEqual((self.ee, ""), self.masterDir(self.root, self.ee))

	def testDefaultFullPathIsUnderHome(self):
		home = self.env["HOME"]
		default = os.path.join(home, "liferay", "repos", "liferay-portal")

		os.makedirs(os.path.dirname(default))
		os.rename(self.full, default)

		result = self.bash(
			self.root,
			'unset LFR_REPO_ROOTS LFR_REPO_PRIORITY\n_lfrMasterDir "%s"' %
			self.ee)

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(default, result.stdout.strip())

	def testNoArgumentFails(self):
		result = self.bash(self.root, "_lfrMasterDir")

		self.assertNotEqual(0, result.returncode)
		self.assertIn("no dir", result.stderr)


class MasterRefsTest(LfrMasterTestCase):
	"""_lfrMasterRefs: upstream and brian, else origin, else nothing."""

	def setUp(self):
		super().setUp()

		self.repo = self.init("repo")
		self.start = self.commit(self.repo, "start")

	def setRefs(self, *remotes):
		for remote in remotes:
			self.git(
				self.repo, "update-ref", "refs/remotes/%s/master" % remote,
				self.start)

	def refs(self):
		result = self.bash(self.root, '_lfrMasterRefs "%s"' % self.repo)

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.splitlines()

	def testCases(self):
		cases = [
			((), []),
			(("origin",), ["origin/master"]),
			(("brian",), ["brian/master"]),
			(("upstream",), ["upstream/master"]),
			(("upstream", "origin"), ["upstream/master"]),
			(("brian", "origin"), ["brian/master"]),
			(("upstream", "brian", "origin"),
			 ["upstream/master", "brian/master"]),
		]

		for remotes, expected in cases:
			with self.subTest(remotes=remotes):
				for ref in self.git(
						self.repo, "for-each-ref", "--format=%(refname)",
						"refs/remotes/").splitlines():
					self.git(self.repo, "update-ref", "-d", ref)

				self.setRefs(*remotes)

				self.assertEqual(expected, self.refs())


class MasterFetchTest(LfrMasterTestCase):
	"""_lfrMasterFetch fetches only master, only from upstream and brian."""

	def setUp(self):
		super().setUp()

		self.seed = self.init("seed")
		self.first = self.commit(self.seed, "first")

		self.bares = {}

		for name in ("upstream", "brian", "origin"):
			self.bares[name] = os.path.join(self.root, name + ".git")

			subprocess.run(
				["git", "init", "-q", "--bare", self.bares[name]], check=True,
				env=self.env)
			self.git(self.seed, "push", "-q", self.bares[name], "master")

		self.repo = self.init("repo")

		for name, bare in self.bares.items():
			self.git(self.repo, "remote", "add", name, bare)
			self.git(self.repo, "fetch", "-q", name)

		# Each source moves on, and upstream gets a second branch.
		self.second = self.commit(self.seed, "second")

		for bare in self.bares.values():
			self.git(self.seed, "push", "-q", bare, "master")

		self.git(self.seed, "push", "-q", self.bares["upstream"], "master:side")

	def fetch(self):
		return self.bash(self.root, '_lfrMasterFetch "%s"' % self.repo)

	def remoteRefs(self):
		return self.git(
			self.repo, "for-each-ref", "--format=%(refname) %(objectname)",
			"refs/remotes/*/master").splitlines()

	def testFetchesMasterOfUpstreamAndBrianOnly(self):
		result = self.fetch()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual("", result.stderr)
		self.assertEqual(
			[
				"refs/remotes/brian/master " + self.second,
				"refs/remotes/origin/master " + self.first,
				"refs/remotes/upstream/master " + self.second],
			self.remoteRefs())

		# The other branch of upstream is not fetched.
		self.assertEqual(
			"",
			self.git(
				self.repo, "for-each-ref", "refs/remotes/upstream/side"))

	def testFailedFetchReturnsOneAndFetchesTheOther(self):
		self.git(
			self.repo, "remote", "set-url", "upstream",
			os.path.join(self.root, "missing.git"))

		result = self.fetch()

		self.assertEqual(1, result.returncode)
		self.assertIn(
			"could not fetch upstream/master in %s: the answer can be stale." %
			self.repo,
			result.stderr)
		self.assertNotIn("brian", result.stderr)
		self.assertEqual(self.second, self.head(self.repo, "brian/master"))
		self.assertEqual(self.first, self.head(self.repo, "upstream/master"))

	def testCloneWithoutTheRemotesFetchesNothing(self):
		for name in ("upstream", "brian"):
			self.git(self.repo, "remote", "remove", name)

		result = self.fetch()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			["refs/remotes/origin/master " + self.first], self.remoteRefs())

	def testNoArgumentFails(self):
		result = self.bash(self.root, "_lfrMasterFetch")

		self.assertNotEqual(0, result.returncode)
		self.assertIn("no dir", result.stderr)


class BranchBaseTest(LfrMasterTestCase):
	"""_lfrBranchBase: the tag of a patch, the release of a backport."""

	def setUp(self):
		super().setUp()

		self.repo = self.init("repo")
		self.start = self.commit(self.repo, "start")

		self.git(self.repo, "tag", "2025.q1.22")

	def ref(self, name):
		self.git(self.repo, "update-ref", name, self.start)

	def base(self, branch=""):
		result = self.bash(self.repo, "_lfrBranchBase %s" % branch)

		return result.returncode, result.stdout.strip()

	def testPatchBranchIsItsTag(self):
		self.assertEqual((0, "2025.q1.22"), self.base("LPD-1-2025.q1.22"))

	def testPatchWithoutTagFallsBackToItsRelease(self):
		self.ref("refs/remotes/upstream/release-2025.q1")

		self.assertEqual(
			(0, "upstream/release-2025.q1"), self.base("LPD-1-2025.q1.23"))

	def testPatchWithoutTagOrReleaseFails(self):
		self.assertEqual((1, ""), self.base("LPD-1-2025.q1.23"))

	def testBackportPrefersUpstreamThenOriginThenLocal(self):
		branch = "LPD-1-release-2026.q1"

		self.assertEqual((1, ""), self.base(branch))

		self.ref("refs/heads/release-2026.q1")
		self.assertEqual((0, "release-2026.q1"), self.base(branch))

		self.ref("refs/remotes/origin/release-2026.q1")
		self.assertEqual((0, "origin/release-2026.q1"), self.base(branch))

		self.ref("refs/remotes/upstream/release-2026.q1")
		self.assertEqual((0, "upstream/release-2026.q1"), self.base(branch))

	def testOtherReleaseIsNotUsed(self):
		self.ref("refs/remotes/upstream/release-2026.q2")

		self.assertEqual((1, ""), self.base("LPD-1-release-2026.q1"))

	def testMasterBranchFails(self):
		self.ref("refs/remotes/upstream/release-2026.q1")

		self.assertEqual((1, ""), self.base("LPD-1"))
		self.assertEqual((1, ""), self.base("LPD-2026"))

	def testNoArgumentReadsTheCurrentBranch(self):
		self.ref("refs/remotes/upstream/release-2026.q1")

		self.git(self.repo, "checkout", "-q", "-b", "LPD-5-release-2026.q1")
		self.assertEqual((0, "upstream/release-2026.q1"), self.base())

		self.git(self.repo, "checkout", "-q", "-b", "LPD-5-2025.q1.22")
		self.assertEqual((0, "2025.q1.22"), self.base())

		self.git(self.repo, "checkout", "-q", "-b", "LPD-5")
		self.assertEqual((1, ""), self.base())


if __name__ == "__main__":
	unittest.main()
