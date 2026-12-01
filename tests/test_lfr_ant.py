#!/usr/bin/env python3
"""Logic tests of LfrBuild/lfr-ant.sh, on fake data only.

lfrAntAll runs a full `ant all`, which takes long and overwrites a bundle. The
tests prove the logic that decides if a build is needed, and the helpers around
the build. Each test makes a fake clone with git init in a temporary folder, and
runs the shell functions in a subprocess with these items:

- a fake HOME, XDG_CONFIG_HOME, XDG_CACHE_HOME, and TMPDIR in the temporary
  folder,
- a PATH with only stubs and links to plain system tools. The stubs of ant,
  gradle, gradlew, java, lfrBundles, and the other outside commands only log
  their arguments. No test runs a real build,
- the lfrTools path variables (LFR_WORKTREE_SOURCES, _LFR_ANT_LOG_DIR, and the
  others) set again to temporary folders after the scripts load. The real
  LfrCommon/repos.local.conf names real folders, so a guard stops the shell if
  one variable is not in the temporary folder.

The tests prove that:

- lfrAntAll refuses to build when a usable build stamp exists, and starts
  nothing.
- lfrAntAllNeeded says yes (exit 1) or no (exit 0) correctly from fake
  commits and build stamps, and picks the newest usable build.
- _lfrAntAllNeededChanges counts the core, API, and service.xml files.
- _lfrAntPrecheckBase and _lfrAntPrecheckStaleCore find the correct base and
  the stale core jars.
- _lfrAntFailureSummary takes only the error lines of a fake log.
- _lfrAntLogFile gives a dated path in a folder for each worktree.
- _lfrAntStampBuild writes the stamp only after a good build, with the correct
  clean flag.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_ant.py
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or "/media/georgelpop/Data/liferay/repos/lfrTools")

# A git hook gives GIT_DIR and GIT_INDEX_FILE of its own repo.
for _name in list(os.environ):
	if _name.startswith("GIT_"):
		del os.environ[_name]

FAKE_USER = "tester"

# The plain tools that the functions use. Only these get a link in the
# sysbin folder, so a real ant, gradle, or java is never on the PATH.
SYSTEM_TOOLS = [
	"awk", "basename", "bash", "cat", "chmod", "cp", "cut", "date", "dirname",
	"env", "find", "git", "grep", "head", "ln", "ls", "mkdir", "mktemp", "mv",
	"readlink", "realpath", "rm", "rmdir", "sed", "sort", "stat", "tail", "tee",
	"touch", "tr", "uniq", "wc", "xargs"]

# Each stub logs its arguments and does nothing more.
LOGGING_STUBS = [
	"ant", "createdb", "curl", "docker", "dropdb", "gh", "gradle", "gradlew",
	"idea", "java", "jira", "lfrBundles", "notify-send", "pgrep", "ps", "psql",
	"rsync", "tmux", "xdg-open", "yarn"]

LOGGING_STUB = """#!/bin/bash
echo "$(basename "$0") $*" >>"${FAKE_LOG}"
exit 0
"""

PRELUDE = r"""
T="${LFR_TEST_ROOT}"
. "${LFRTOOLS}/LfrCommon/lfr-term.sh" || exit 98
. "${LFRTOOLS}/LfrCommon/lfr-log.sh" || exit 98
. "${LFRTOOLS}/LfrCommon/lfr-master.sh" || exit 98
. "${LFRTOOLS}/LfrCommon/lfr-repo-list.sh" || exit 98
. "${LFRTOOLS}/LfrCommon/lfr-bundle-list.sh" || exit 98
. "${LFRTOOLS}/LfrBuild/lfr-ant.sh" || exit 98
. "${LFRTOOLS}/LfrRepos/lfr-worktree.sh" || exit 98
LFR_REPO_ROOTS=("${T}/repos")
LFR_REPO_PRIORITY=("liferay-portal")
LFR_WORKTREE_ROOT="${T}/worktrees"
LFR_BUNDLES_DIRS=("${T}/bundles")
LFR_WORKTREE_SOURCES=()
LFR_WORKTREE_BASE=master
LFR_IDEA_TEMPLATE="${T}/no-template"
_LFR_REPOS_LOG_DIR="${T}/logs"
_LFR_ANT_LOG_DIR="${T}/logs"
if [ -n "${TEST_SOURCES-}" ]; then
	read -r -a LFR_WORKTREE_SOURCES <<<"${TEST_SOURCES}"
fi
for _v in "${LFR_REPO_ROOTS[@]}" "${LFR_WORKTREE_ROOT}" "${LFR_BUNDLES_DIRS[@]}" \
		"${LFR_WORKTREE_SOURCES[@]}" "${LFR_IDEA_TEMPLATE}" "${_LFR_REPOS_LOG_DIR}" \
		"${_LFR_ANT_LOG_DIR}" "${HOME}" "${XDG_CONFIG_HOME}" "${XDG_CACHE_HOME}" \
		"${TMPDIR}"; do
	case "${_v}" in
	"${T}"/*) ;;
	*) echo "UNSAFE PATH ${_v}" >&2; exit 99 ;;
	esac
done
unset _v
"""


def write(path, text=""):
	os.makedirs(os.path.dirname(path), exist_ok=True)

	with open(path, "w", encoding="utf-8") as file:
		file.write(text)


def read(path):
	with open(path, encoding="utf-8") as file:
		return file.read()


def age(path, days):
	"""Set the modification time of the path to some days ago."""

	moment = time.time() - days * 86400

	os.utime(path, (moment, moment))


class LfrAntTestCase(unittest.TestCase):
	"""A temporary root with a fake HOME, the stubs, and a fake clone."""

	@classmethod
	def setUpClass(cls):
		cls.class_folder = tempfile.TemporaryDirectory()
		root = os.path.realpath(cls.class_folder.name)

		cls.sysbin = os.path.join(root, "sysbin")
		cls.stubs = os.path.join(root, "stubs")

		os.makedirs(cls.sysbin)
		os.makedirs(cls.stubs)

		for tool in SYSTEM_TOOLS:
			path = shutil.which(tool, path="/usr/bin:/bin")

			if path:
				os.symlink(path, os.path.join(cls.sysbin, tool))

		for name in LOGGING_STUBS:
			path = os.path.join(cls.stubs, name)

			write(path, LOGGING_STUB)
			os.chmod(path, 0o755)

	@classmethod
	def tearDownClass(cls):
		cls.class_folder.cleanup()

	def setUp(self):
		self.folder = tempfile.TemporaryDirectory()
		self.addCleanup(self.folder.cleanup)

		self.root = os.path.realpath(self.folder.name)
		self.home = os.path.join(self.root, "home")
		self.fake_log = os.path.join(self.root, "fake.log")
		self.gitconfig = os.path.join(self.root, "gitconfig")
		self.logs = os.path.join(self.root, "logs")
		self.tmp = os.path.join(self.root, "tmp")

		for path in (
				self.home, self.tmp, os.path.join(self.root, "xdg-config"),
				os.path.join(self.root, "xdg-cache")):
			os.makedirs(path)

		write(self.fake_log)
		write(
			self.gitconfig,
			"[user]\n\tname = test\n\temail = test@example.com\n"
			"[init]\n\tdefaultBranch = master\n"
			"[commit]\n\tgpgsign = false\n"
			"[tag]\n\tgpgsign = false\n")

		self.sources = []
		self.clone = self.make_clone(os.path.join(self.root, "repos", "liferay-portal"))
		self.bundle = os.path.join(self.root, "repos", "bundles")

	def env(self):
		return {
			"FAKE_LOG": self.fake_log,
			"GIT_CONFIG_GLOBAL": self.gitconfig,
			"GIT_CONFIG_NOSYSTEM": "1",
			"HOME": self.home,
			"LANG": "C.UTF-8",
			"LFR_TEST_ROOT": self.root,
			"LFRTOOLS": LFRTOOLS,
			"PATH": self.stubs + ":" + self.sysbin,
			"TEST_SOURCES": " ".join(self.sources),
			"TMPDIR": self.tmp,
			"USER": FAKE_USER,
			"XDG_CACHE_HOME": os.path.join(self.root, "xdg-cache"),
			"XDG_CONFIG_HOME": os.path.join(self.root, "xdg-config"),
			"_LFR_LOG_RUN": "1",
		}

	def bash(self, script, cwd=None):
		"""Run the script after the prelude, with no terminal and no session."""

		result = subprocess.run(
			["/bin/bash", "-c", PRELUDE + script], capture_output=True,
			cwd=cwd or self.clone, env=self.env(), start_new_session=True,
			stdin=subprocess.DEVNULL, text=True, timeout=60)

		self.assertNotEqual(99, result.returncode, result.stderr)
		self.assertNotEqual(98, result.returncode, result.stderr)

		return result

	def git(self, repo, *args):
		return subprocess.run(
			["git", "-C", repo, *args], capture_output=True, check=True,
			env={**self.env(), "PATH": "/usr/bin:/bin"}, text=True).stdout.strip()

	def make_clone(self, clone):
		"""A clone whose bundle is ../bundles, with the first commit A."""

		write(
			os.path.join(clone, "app.server.properties"),
			"app.server.parent.dir=${project.dir}/../bundles\n")
		os.makedirs(os.path.join(os.path.dirname(clone), "bundles"))

		subprocess.run(
			["git", "init", "-q", clone], check=True,
			env={**self.env(), "PATH": "/usr/bin:/bin"})
		self.git(clone, "add", "-A")
		self.git(clone, "commit", "-q", "-m", "A")

		return clone

	def commit(self, repo, name, path=None):
		write(os.path.join(repo, path or name + ".txt"), name)
		self.git(repo, "add", "-A")
		self.git(repo, "commit", "-q", "-m", name)

		return self.git(repo, "rev-parse", "HEAD")

	def stamp(self, bundle, commit, clean=1):
		write(
			os.path.join(bundle, ".lfr-build-head"),
			"commit=%s\nbranch=master\nrepo=x\nclean=%s\nbuilt=now\n" % (commit, clean))

	def log(self):
		return read(self.fake_log).splitlines()


class LfrAntAllNeededTest(LfrAntTestCase):
	"""A worktree branch LPD-1 (commit C) cut from master at B."""

	def setUp(self):
		super().setUp()

		self.a = self.git(self.clone, "rev-parse", "HEAD")
		self.b = self.commit(self.clone, "B")

		self.git(self.clone, "checkout", "-q", "-b", "LPD-1")

		self.c = self.commit(self.clone, "C")

	def needed(self):
		return self.bash("lfrAntAllNeeded")

	def test_no_build_when_the_bundle_holds_the_base(self):
		self.stamp(self.bundle, self.b)

		result = self.needed()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("Not needed: this bundle holds the build " + self.b[:13], result.stdout)
		self.assertIn("Deploy the changes of the branch after the build:", result.stdout)
		self.assertIn("  1 commits, 1 files", result.stdout)
		self.assertNotIn("uncommitted", result.stdout)

	def test_no_build_when_the_bundle_holds_head(self):
		self.stamp(self.bundle, self.c)

		result = self.needed()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("this bundle holds the build " + self.c[:13], result.stdout)
		self.assertNotIn("Deploy the changes", result.stdout)

	def test_says_to_deploy_uncommitted_changes(self):
		self.stamp(self.bundle, self.c)
		write(os.path.join(self.clone, "C.txt"), "changed")

		result = self.needed()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("Deploy the uncommitted changes too.", result.stdout)

	def test_build_needed_when_the_stamp_is_older_than_the_base(self):
		self.stamp(self.bundle, self.a)

		result = self.needed()

		self.assertEqual(1, result.returncode, result.stderr)
		self.assertIn(
			"Needed: the newest usable build is %s in %s, 1 commits behind %s." % (
				self.a[:13], self.clone, self.b[:13]),
			result.stdout)
		self.assertIn("Next: run lfrAntAll here", result.stdout)

	def test_build_needed_when_the_build_was_not_clean(self):
		self.stamp(self.bundle, self.b, clean=0)

		result = self.needed()

		self.assertEqual(1, result.returncode)
		self.assertIn("Needed: no valid build is in the history of " + self.b[:13], result.stdout)
		self.assertIn("local changes", result.stderr)

	def test_build_needed_without_a_stamp(self):
		result = self.needed()

		self.assertEqual(1, result.returncode)
		self.assertIn("Needed: no valid build", result.stdout)
		self.assertIn("Skip this bundle: ", result.stderr)

	def test_build_needed_when_the_stamp_commit_is_unknown(self):
		self.stamp(self.bundle, "1234567890" * 4)

		result = self.needed()

		self.assertEqual(1, result.returncode)
		self.assertIn("Needed: no valid build", result.stdout)
		self.assertNotIn("fatal", result.stderr)

	def test_build_needed_when_the_stamp_is_on_another_line(self):
		self.git(self.clone, "checkout", "-q", "-b", "other", self.a)

		other = self.commit(self.clone, "X")

		self.git(self.clone, "checkout", "-q", "LPD-1")
		self.stamp(self.bundle, other)

		result = self.needed()

		self.assertEqual(1, result.returncode)
		self.assertIn("Needed: no valid build", result.stdout)

	def test_no_build_when_the_stamp_is_newer_than_the_base(self):
		self.git(self.clone, "checkout", "-q", "master")

		d = self.commit(self.clone, "D")

		self.git(self.clone, "checkout", "-q", "LPD-1")
		self.stamp(self.bundle, d)

		result = self.needed()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn(
			"which is newer than the base %s of this branch" % self.b[:13], result.stdout)
		self.assertIn("lfrGitRebaseOnto " + d[:13], result.stdout)

	def test_a_source_clone_needs_a_build_of_its_head(self):
		self.sources = [self.clone]
		self.stamp(self.bundle, self.b)

		result = self.needed()

		self.assertEqual(1, result.returncode)
		self.assertIn("1 commits behind " + self.c[:13], result.stdout)
		self.assertIn("Next: stop this bundle, then run lfrAntAll here.", result.stdout)

	def test_a_source_clone_with_a_build_of_its_head(self):
		self.sources = [self.clone]
		self.stamp(self.bundle, self.c)

		result = self.needed()

		self.assertEqual(0, result.returncode, result.stderr)

	def test_no_build_when_another_source_holds_the_base(self):
		source = self.clone_source()

		self.stamp(self.source_bundle, self.b)

		result = self.needed()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("Not needed: %s holds the build %s." % (source, self.b[:13]), result.stdout)
		self.assertIn("lfrWorktreeCopyBundle -y", result.stdout)

	def test_picks_the_newest_old_build(self):
		# Master is A, A2, B. The own bundle holds A, the source holds A2.
		self.git(self.clone, "checkout", "-q", "master")
		self.git(self.clone, "reset", "-q", "--hard", self.a)

		a2 = self.commit(self.clone, "A2")
		self.b = self.commit(self.clone, "B")

		self.git(self.clone, "checkout", "-q", "-B", "LPD-1")
		self.commit(self.clone, "C")

		source = self.clone_source()

		self.stamp(self.bundle, self.a)
		self.stamp(self.source_bundle, a2)

		result = self.needed()

		self.assertEqual(1, result.returncode, result.stderr)
		self.assertIn(
			"newest usable build is %s in %s, 1 commits behind" % (a2[:13], source),
			result.stdout)
		self.assertIn("  1 commits, 1 files", result.stdout)
		self.assertIn("Next: stop the bundle of " + source, result.stdout)

		# The order of the candidates does not change the pick.
		self.stamp(self.bundle, a2)
		self.stamp(self.source_bundle, self.a)

		result = self.needed()

		self.assertIn(
			"newest usable build is %s in %s, 1 commits behind" % (a2[:13], self.clone),
			result.stdout)

	def test_says_to_update_a_source_that_is_behind(self):
		source = self.clone_source(at=self.a)

		self.stamp(self.source_bundle, self.a)

		result = self.needed()

		self.assertEqual(1, result.returncode)
		self.assertIn("in " + source, result.stdout)
		self.assertIn("Next: run lfrGitUpdateMaster, then lfrAntAll in " + source, result.stdout)

	def test_outside_a_git_repo(self):
		outside = os.path.join(self.root, "outside")

		os.makedirs(outside)

		result = self.bash("lfrAntAllNeeded", cwd=outside)

		self.assertEqual(2, result.returncode)
		self.assertIn("not in a git repo", result.stderr)

	def clone_source(self, at=None):
		"""A second source clone of the fake clone, on master or at a commit."""

		source = os.path.join(self.root, "sources", "liferay-portal")

		os.makedirs(os.path.dirname(source))
		subprocess.run(
			["git", "clone", "-q", "-b", "master", self.clone, source], check=True,
			env={**self.env(), "PATH": "/usr/bin:/bin"})

		if at:
			self.git(source, "reset", "-q", "--hard", at)

		write(
			os.path.join(source, "app.server.properties"),
			"app.server.parent.dir=${project.dir}/../bundles\n")
		self.git(source, "add", "-A")

		self.source_bundle = os.path.join(self.root, "sources", "bundles")

		os.makedirs(self.source_bundle, exist_ok=True)

		self.sources = [source]

		return source


class LfrAntAllNeededChangesTest(LfrAntTestCase):

	def test_counts_the_core_api_and_service_files(self):
		start = self.git(self.clone, "rev-parse", "HEAD")

		for path in (
				"portal-impl/src/A.java", "portal-kernel/src/B.java",
				"portal-web/docroot/c.jsp", "util-taglib/src/D.java",
				"portal-tools/E.java", "modules/apps/a/a-api/bnd.bnd",
				"modules/apps/a/a-api/src/main/resources/com/a/packageinfo",
				"modules/apps/a/a-service/service.xml", "modules/apps/b/F.java",
				"modules/apps/b/my-service.xml", "modules/apps/b/bnd.bnd.txt",
				"modules/apps/c/portal-kernel/G.java"):
			write(os.path.join(self.clone, path), "x")

		self.git(self.clone, "add", "-A")
		self.git(self.clone, "commit", "-q", "-m", "one")
		self.commit(self.clone, "two")

		result = self.bash('_lfrAntAllNeededChanges "%s" HEAD' % start)

		self.assertEqual(
			[
				"  2 commits, 13 files",
				"  portal core (ant deploy, restart): 4 files",
				"  API versions (packageinfo, bnd.bnd): 2 files",
				"  service.xml: 1 files"],
			result.stdout.splitlines())

	def test_counts_zero_for_no_change(self):
		result = self.bash("_lfrAntAllNeededChanges HEAD HEAD")

		self.assertEqual(
			[
				"  0 commits, 0 files",
				"  portal core (ant deploy, restart): 0 files",
				"  API versions (packageinfo, bnd.bnd): 0 files",
				"  service.xml: 0 files"],
			result.stdout.splitlines())


class LfrAntAllNeededBranchChangesTest(LfrAntTestCase):

	def test_prints_nothing_at_the_build_on_a_clean_tree(self):
		result = self.bash('_lfrAntAllNeededBranchChanges "$(git rev-parse HEAD)"')

		self.assertEqual("", result.stdout)

	def test_ignores_untracked_files(self):
		write(os.path.join(self.clone, "new.txt"), "x")

		result = self.bash('_lfrAntAllNeededBranchChanges "$(git rev-parse HEAD)"')

		self.assertEqual("", result.stdout)

	def test_prints_the_commits_after_the_build(self):
		build = self.git(self.clone, "rev-parse", "HEAD")

		self.commit(self.clone, "B")
		self.commit(self.clone, "C")

		result = self.bash('_lfrAntAllNeededBranchChanges "%s"' % build)

		self.assertIn("Deploy the changes of the branch after the build:", result.stdout)
		self.assertIn("  2 commits, 2 files", result.stdout)


class LfrAntPrecheckBaseTest(LfrAntTestCase):

	def setUp(self):
		super().setUp()

		self.a = self.git(self.clone, "rev-parse", "HEAD")
		self.b = self.commit(self.clone, "B")

	def base(self):
		return self.bash("_lfrAntPrecheckBase")

	def test_merge_base_with_master(self):
		self.git(self.clone, "checkout", "-q", "-b", "LPD-1")
		self.commit(self.clone, "C")
		self.git(self.clone, "checkout", "-q", "master")
		self.commit(self.clone, "D")
		self.git(self.clone, "checkout", "-q", "LPD-1")

		result = self.base()

		self.assertEqual(0, result.returncode)
		self.assertEqual(self.b, result.stdout.strip())

	def test_upstream_master_comes_before_master(self):
		self.git(self.clone, "update-ref", "refs/remotes/upstream/master", self.a)
		self.git(self.clone, "update-ref", "refs/remotes/origin/master", self.b)

		self.assertEqual(self.a, self.base().stdout.strip())

	def test_origin_master_comes_before_master(self):
		self.git(self.clone, "update-ref", "refs/remotes/origin/master", self.a)

		self.assertEqual(self.a, self.base().stdout.strip())

	def test_release_branch_of_a_backport(self):
		self.git(self.clone, "branch", "release-2026.q1", self.a)
		self.git(self.clone, "checkout", "-q", "-b", "LPD-1-release-2026.q1")
		self.commit(self.clone, "C")

		self.assertEqual(self.a, self.base().stdout.strip())

	def test_tag_of_a_patch_branch(self):
		self.git(self.clone, "tag", "2025.q1.22", self.a)
		self.git(self.clone, "checkout", "-q", "-b", "LPD-1-2025.q1.22")

		self.assertEqual(self.a, self.base().stdout.strip())

	def test_no_master_ref(self):
		self.git(self.clone, "branch", "-m", "master", "main")

		result = self.base()

		self.assertEqual(1, result.returncode)
		self.assertEqual("", result.stdout)


class LfrAntPrecheckStaleCoreTest(LfrAntTestCase):

	def core(self, folder, artifact):
		"""A core folder with an old source file, and its path to a jar."""

		source = os.path.join(self.clone, folder, "src", "A.java")

		write(source, "x")
		age(source, 2)

		return os.path.join(
			self.clone, ".m2", "com", "liferay", "portal", artifact, "1.0.0-SNAPSHOT",
			artifact + "-1.0.0-SNAPSHOT.jar")

	def stale(self):
		return self.bash('_lfrAntPrecheckStaleCore "%s"' % self.clone).stdout.split()

	def test_no_folder_with_src(self):
		os.makedirs(os.path.join(self.clone, "portal-kernel"))

		self.assertEqual([], self.stale())

	def test_a_missing_jar_is_stale(self):
		self.core("portal-kernel", "com.liferay.portal.kernel")

		self.assertEqual(["portal-kernel"], self.stale())

	def test_a_jar_newer_than_the_source_is_fresh(self):
		write(self.core("portal-kernel", "com.liferay.portal.kernel"))
		write(self.core("util-java", "com.liferay.util.java"))

		self.assertEqual([], self.stale())

	def test_a_source_newer_than_the_jar_is_stale(self):
		jar = self.core("portal-impl", "com.liferay.portal.impl")

		write(jar)
		age(jar, 3)
		write(self.core("util-taglib", "com.liferay.util.taglib"))

		self.assertEqual(["portal-impl"], self.stale())

	def test_only_a_sources_jar_is_stale(self):
		jar = self.core("portal-kernel", "com.liferay.portal.kernel")

		write(jar.replace(".jar", "-sources.jar"))

		self.assertEqual(["portal-kernel"], self.stale())

	def test_the_newest_jar_counts(self):
		jar = self.core("util-java", "com.liferay.util.java")
		old = jar.replace("1.0.0", "0.9.0")

		write(old)
		age(old, 3)
		write(jar)

		self.assertEqual([], self.stale())


class LfrAntFailureSummaryTest(LfrAntTestCase):

	LOG = (
		"Start  : 2026-11-30 10:00:00\n"
		"     [exec] > Task :apps:foo:compileJava\n"
		"     [exec] compiling 12 files\n"
		"     [exec] /src/Foo.java:12: error: cannot find symbol\n"
		"     [exec]   symbol: Bar\n"
		"     [exec] \n"
		"     [exec] > Task :apps:foo:compileJava FAILED\n"
		"     [exec] noise one\n"
		"     [exec] noise two\n"
		"     [exec] noise three\n"
		"     [exec] noise four\n"
		"     [exec] error Command failed with exit code 1.\n"
		"     [yarn-run] ERR! code ELIFECYCLE\n"
		"     [exec] errors were few\n"
		"     [exec] quiet one\n"
		"     [exec] quiet two\n"
		"     [exec] errorprone ran\n"
		"     [exec] quiet four\n"
		"     [exec] * What went wrong:\n"
		"     [exec] Execution failed for task ':apps:foo:compileJava'.\n"
		"     [exec] * Try:\n"
		"     [exec] Run with --stacktrace\n"
		"     [exec] silent one\n"
		"     [exec] silent two\n"
		"     [exec] silent three\n"
		"     [exec] silent four\n"
		"BUILD FAILED\n"
		"/build.xml:12: exit code 1\n")

	def summary(self, text):
		log = os.path.join(self.root, "ant.log")

		write(log, text)

		result = self.bash('_lfrAntFailureSummary "%s"' % log)

		self.assertEqual("", result.stdout)

		return log, result.stderr.splitlines()

	def test_takes_the_error_lines(self):
		log, lines = self.summary(self.LOG)

		self.assertEqual(["", "lfrAntAll: FAILED. The error lines of the log:"], lines[:2])
		self.assertEqual("  Full log: " + log, lines[-1])

		body = lines[2:-1]

		for line in (
				"/src/Foo.java:12: error: cannot find symbol", "  symbol: Bar",
				"> Task :apps:foo:compileJava FAILED",
				"error Command failed with exit code 1.", "ERR! code ELIFECYCLE",
				"* What went wrong:",
				"Execution failed for task ':apps:foo:compileJava'.",
				"BUILD FAILED", "/build.xml:12: exit code 1"):
			self.assertIn(line, body)

		for line in body:
			self.assertNotRegex(line, r"\[exec\]|\[yarn-run\]")
			self.assertNotRegex(line, r"^(\* Try:|--|\s*)$")
			self.assertNotIn("Start  :", line)
			self.assertNotIn("four", line)

		# A task that did not fail, and a line before the first match, stay out.
		self.assertNotIn("> Task :apps:foo:compileJava", body)
		self.assertNotIn("compiling 12 files", body)

		# "error" needs a space after it, so this line is no match.
		self.assertNotIn("errorprone ran", body)

	def test_no_error_lines(self):
		log, lines = self.summary("all good\nnothing here\n")

		self.assertEqual(
			["", "lfrAntAll: FAILED. The error lines of the log:", "  Full log: " + log],
			lines)

	def test_keeps_at_most_40_lines(self):
		log, lines = self.summary(
			"".join("Foo%d.java:1: error: bad\n" % number for number in range(60)))

		self.assertEqual(43, len(lines))
		self.assertEqual("Foo39.java:1: error: bad", lines[-2])


class LfrAntLogFileTest(LfrAntTestCase):

	PATTERN = r"_(\d{8}-\d{6})\.log"

	def log_file(self, kind="ant-all", cwd=None):
		result = self.bash("_lfrAntLogFile " + kind, cwd=cwd)

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.strip()

	def test_a_dated_path_in_the_folder_of_the_worktree(self):
		before = time.strftime("%Y%m%d-%H%M%S")
		path = self.log_file()
		after = time.strftime("%Y%m%d-%H%M%S")

		folder = os.path.join(self.logs, "liferay-portal")

		self.assertEqual(folder, os.path.dirname(path))
		self.assertTrue(os.path.isdir(folder))

		match = re.fullmatch(
			re.escape(folder + "/liferay-portal_ant-all") + self.PATTERN, path)

		self.assertTrue(match, path)
		self.assertTrue(before <= match.group(1) <= after)
		self.assertFalse(os.path.exists(path))

	def test_the_kind_goes_before_the_time(self):
		path = self.log_file("precheck")

		self.assertRegex(
			path, re.escape(self.logs + "/liferay-portal/liferay-portal_precheck") + self.PATTERN)

	# Each log name holds the action, so a log with no kind is refused.
	def test_a_log_without_a_kind_is_refused(self):
		result = self.bash("_lfrAntLogFile")

		self.assertNotEqual(0, result.returncode)
		self.assertEqual("", result.stdout)
		self.assertIn("a log needs a kind", result.stderr)

	def test_the_subfolder_of_the_clone(self):
		sub = os.path.join(self.clone, "modules", "apps")

		os.makedirs(sub)

		self.assertTrue(
			self.log_file(cwd=sub).startswith(self.logs + "/liferay-portal/liferay-portal_"))

	def test_a_flat_worktree_has_its_own_folder(self):
		worktree = os.path.join(self.root, "worktrees", "liferay-portal-LPD-1")

		self.git(self.clone, "worktree", "add", "-q", "-b", "LPD-1", worktree)

		self.assertRegex(
			self.log_file(cwd=worktree),
			re.escape(self.logs + "/liferay-portal-LPD-1/liferay-portal-LPD-1_ant-all") + self.PATTERN)

	# Each nested worktree (liferay-portal-<branch>/portal, with the marker) gets
	# the folder of its home, not one shared logs/portal folder.
	def test_each_nested_worktree_has_its_own_folder(self):
		folders = set()

		for branch in ("LPD-1", "LPD-2"):
			home = os.path.join(self.root, "worktrees", "liferay-portal-" + branch)
			worktree = os.path.join(home, "portal")

			self.git(self.clone, "worktree", "add", "-q", "-b", branch, worktree)

			write(os.path.join(home, ".lfr-worktree"), "branch=" + branch + "\n")

			folders.add(os.path.dirname(self.log_file(cwd=worktree)))

		self.assertEqual(
			{
				os.path.join(self.logs, "liferay-portal-LPD-1"),
				os.path.join(self.logs, "liferay-portal-LPD-2")
			},
			folders)

	def test_a_clone_named_portal_keeps_its_folder(self):
		clone = os.path.join(self.root, "other", "portal")

		self.git(self.clone, "worktree", "add", "-q", "-b", "LPD-1", clone)

		self.assertRegex(
			self.log_file(cwd=clone),
			re.escape(self.logs + "/portal/portal_ant-all") + self.PATTERN)

	def test_outside_a_repo_uses_the_current_folder(self):
		outside = os.path.join(self.root, "outside")

		os.makedirs(outside)

		self.assertTrue(self.log_file(cwd=outside).startswith(self.logs + "/outside/outside_"))

	def test_deletes_only_logs_older_than_30_days(self):
		old = os.path.join(self.logs, "other", "old.log")
		recent = os.path.join(self.logs, "other", "recent.log")
		text = os.path.join(self.logs, "other", "old.txt")

		for path in (old, recent, text):
			write(path, "x")

		age(old, 31)
		age(recent, 29)
		age(text, 31)

		self.log_file()

		self.assertFalse(os.path.exists(old))
		self.assertTrue(os.path.exists(recent))
		self.assertTrue(os.path.exists(text))


class LfrAntStampBuildTest(LfrAntTestCase):

	def setUp(self):
		super().setUp()

		self.head = self.git(self.clone, "rev-parse", "HEAD")
		self.stamp_path = os.path.join(self.bundle, ".lfr-build-head")

	def stamp_values(self):
		return dict(line.split("=", 1) for line in read(self.stamp_path).splitlines())

	def run_build(self, command="ant all -Dx=1", bundle=None):
		return self.bash(
			'_lfrAntStampBuild "%s" %s' % (self.bundle if bundle is None else bundle, command))

	def test_stamps_a_good_build_of_a_clean_tree(self):
		result = self.run_build()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(["ant all -Dx=1"], self.log())

		values = self.stamp_values()

		self.assertEqual(self.head, values["commit"])
		self.assertEqual("master", values["branch"])
		self.assertEqual(self.clone, values["repo"])
		self.assertEqual("1", values["clean"])
		self.assertIn("clean=1", result.stderr)

	def test_a_tracked_change_makes_it_not_clean(self):
		write(os.path.join(self.clone, "app.server.properties"), "changed\n")

		self.run_build()

		self.assertEqual("0", self.stamp_values()["clean"])

	def test_an_untracked_file_keeps_it_clean(self):
		write(os.path.join(self.clone, "new.txt"), "x")

		self.run_build()

		self.assertEqual("1", self.stamp_values()["clean"])

	def test_a_change_during_the_build_makes_it_not_clean(self):
		result = self.bash(
			'build() { echo changed >app.server.properties; }\n'
			'_lfrAntStampBuild "%s" build' % self.bundle)

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual("0", self.stamp_values()["clean"])

	def test_a_commit_during_the_build_keeps_the_old_head(self):
		result = self.bash(
			'build() { echo x >b.txt; git add b.txt; git commit -q -m b; }\n'
			'_lfrAntStampBuild "%s" build' % self.bundle)

		self.assertEqual(0, result.returncode, result.stderr)

		values = self.stamp_values()

		self.assertEqual(self.head, values["commit"])
		self.assertEqual("0", values["clean"])

	def test_a_failed_build_removes_the_old_stamp(self):
		write(self.stamp_path, "commit=old\nclean=1\n")

		result = self.bash('_lfrAntStampBuild "%s" bash -c "exit 7"' % self.bundle)

		self.assertEqual(7, result.returncode)
		self.assertFalse(os.path.exists(self.stamp_path))

	def test_a_detached_head(self):
		self.git(self.clone, "checkout", "-q", "--detach")

		self.run_build()

		self.assertEqual("detached", self.stamp_values()["branch"])

	def test_no_bundle_runs_the_build_without_a_stamp(self):
		result = self.run_build(bundle="")

		self.assertEqual(0, result.returncode)
		self.assertEqual(["ant all -Dx=1"], self.log())
		self.assertFalse(os.path.exists(self.stamp_path))

	def test_a_missing_bundle_runs_the_build_without_a_stamp(self):
		result = self.run_build(bundle=os.path.join(self.root, "none"))

		self.assertEqual(0, result.returncode)
		self.assertEqual(["ant all -Dx=1"], self.log())
		self.assertEqual("", result.stderr)
		self.assertFalse(os.path.exists(os.path.join(self.root, "none")))

	def test_a_missing_bundle_keeps_the_exit_code(self):
		result = self.bash(
			'_lfrAntStampBuild "%s/none" bash -c "exit 3"' % self.root)

		self.assertEqual(3, result.returncode)


class LfrAntAllRefusalTest(LfrAntTestCase):
	"""lfrAntAll on a worktree branch whose bundle holds the build of its base."""

	def setUp(self):
		super().setUp()

		self.b = self.commit(self.clone, "B")

		self.git(self.clone, "checkout", "-q", "-b", "LPD-1")
		self.commit(self.clone, "C")
		self.stamp(self.bundle, self.b)

	def test_refuses_when_a_usable_build_exists(self):
		result = self.bash("LFR_ANT_PRECHECK=0 lfrAntAll -nc")

		self.assertEqual(5, result.returncode, result.stderr)
		self.assertIn("lfrAntAll: no build is needed. Pass --rebuild", result.stderr)
		self.assertIn("  Not needed: this bundle holds the build " + self.b[:13], result.stderr)
		self.assertEqual("", result.stdout)

		# Nothing started: no ant, no lock, no log, and the stamp stays.
		self.assertEqual([], self.log())
		self.assertEqual([], os.listdir(self.tmp))
		self.assertFalse(os.path.exists(self.logs))
		self.assertIn("commit=" + self.b, read(os.path.join(self.bundle, ".lfr-build-head")))

	def test_refuses_also_with_extra_ant_args(self):
		result = self.bash("LFR_ANT_PRECHECK=0 lfrAntAll -nc -Dfoo=bar")

		self.assertEqual(5, result.returncode, result.stderr)
		self.assertEqual([], self.log())


if __name__ == "__main__":
	unittest.main()
