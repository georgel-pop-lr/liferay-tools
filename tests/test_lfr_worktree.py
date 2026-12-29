#!/usr/bin/env python3
"""Logic tests of LfrRepos/lfr-worktree.sh, on fake data only.

lfrWorktreeRemove and lfrWorktreeRename delete and move worktrees, branches,
bundles, and databases. A logic bug removes the wrong one. Each test makes a
fake clone with git init in a temporary folder, and runs the shell functions
in a subprocess with these items:

- a fake HOME, XDG_CONFIG_HOME, XDG_CACHE_HOME, and TMPDIR in the temporary
  folder,
- a PATH with only stubs and links to plain system tools. The PATH has no
  real psql, dropdb, createdb, idea, lfrBundles, gradle, ant, gh, or curl,
- a fake psql that keeps the list of databases in a file and logs each call,
- a fake ps and pgrep, so that no real Tomcat or IntelliJ is seen,
- the lfrTools path variables (LFR_WORKTREE_ROOT, LFR_BUNDLES_DIRS, and the
  others) set again to temporary folders after the scripts load. The
  real LfrCommon/repos.local.conf names real folders, so a guard stops the
  shell if one variable is not in the temporary folder.

The tests prove that:

- lfrWorktree makes liferay-portal-<branch>/portal, bundles/, and the marker,
  on the database portal-<branch in lowercase>.
- lfrWorktreeRemove deletes only its own worktree, branch, bundle, database,
  and IntelliJ caches. A database that another bundle uses stays.
- lfrWorktreeRename moves the home folder, the branch, and the database, and
  keeps the database name with --keep-database.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_worktree.py
"""

import datetime
import fcntl
import os
import pty
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import xml.dom.minidom

sys.dont_write_bytecode = True

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or "/media/georgelpop/Data/liferay/repos/lfrTools")

# A git hook gives GIT_DIR and GIT_INDEX_FILE of its own repo.
for _name in list(os.environ):
	if _name.startswith("GIT_"):
		del os.environ[_name]

FAKE_USER = "tester"

# The plain tools that the functions use. Only these get a link in the
# sysbin folder, so a real psql, idea, or gradle is never on the PATH.
SYSTEM_TOOLS = [
	"awk", "basename", "bash", "cat", "chmod", "cmp", "comm", "cp", "cut", "date",
	"diff", "dirname", "du", "env", "find", "flock", "git", "grep", "head", "ln",
	"ls", "mkdir", "mktemp", "mv", "readlink", "realpath", "rm", "rmdir", "sed", "seq",
	"sh", "sleep", "sort", "stat", "tail", "tar", "tee", "touch", "tr",
	"truncate", "uniq", "wc", "xargs"]

# Each stub logs its arguments and does nothing more.
LOGGING_STUBS = [
	"ant", "createdb", "curl", "docker", "dropdb", "gh", "gradle", "gradlew",
	"idea", "jira", "lfrBundles", "notify-send", "rsync", "tmux", "xdg-open",
	"yarn"]

PSQL_STUB = r"""#!/bin/bash
# A fake psql. The databases are the lines of $FAKE_STATE/dbs.
echo "psql $*" >>"${FAKE_LOG}"
sql="${@: -1}"
dbs="${FAKE_STATE}/dbs"
touch "${dbs}"
case "${sql}" in
*"from pg_database where datname"*)
	name="$(printf '%s' "${sql}" | sed -E "s/.*datname = '([^']*)'.*/\1/")"
	grep -qxF -- "${name}" "${dbs}" && echo 1
	exit 0
	;;
*pg_stat_activity*)
	cat "${FAKE_STATE}/connections" 2>/dev/null || echo 0
	exit 0
	;;
*pg_size_pretty*)
	echo "8 MB"
	exit 0
	;;
esac
[ -f "${FAKE_STATE}/psql_fail" ] && exit 1
case "${sql}" in
"create database "*)
	printf '%s\n' "$(printf '%s' "${sql}" | sed -E 's/^create database "([^"]*)".*/\1/')" >>"${dbs}"
	;;
"drop database "*)
	name="$(printf '%s' "${sql}" | sed -E 's/^drop database "([^"]*)".*/\1/')"
	grep -vxF -- "${name}" "${dbs}" >"${dbs}.new"
	mv "${dbs}.new" "${dbs}"
	;;
"alter database "*)
	old="$(printf '%s' "${sql}" | sed -E 's/^alter database "([^"]*)".*/\1/')"
	new="$(printf '%s' "${sql}" | sed -E 's/.* rename to "([^"]*)".*/\1/')"
	sed -i "s/^${old}\$/${new}/" "${dbs}"
	;;
esac
exit 0
"""

PS_STUB = """#!/bin/bash
echo "ps $*" >>"${FAKE_LOG}"
cat "${FAKE_STATE}/ps" 2>/dev/null
exit 0
"""

PGREP_STUB = """#!/bin/bash
echo "pgrep $*" >>"${FAKE_LOG}"
exit 1
"""

LOGGING_STUB = """#!/bin/bash
echo "$(basename "$0") $*" >>"${FAKE_LOG}"
exit 0
"""

PRELUDE = r"""
T="${LFR_TEST_ROOT}"
. "${LFRTOOLS}/LfrCommon/lfr-term.sh" || exit 98
. "${LFRTOOLS}/LfrCommon/lfr-repo-list.sh" || exit 98
. "${LFRTOOLS}/LfrCommon/lfr-bundle-list.sh" || exit 98
. "${LFRTOOLS}/LfrBuild/lfr-ant.sh" || exit 98
. "${LFRTOOLS}/LfrBuild/lfr-deploy-head.sh" || exit 98
. "${LFRTOOLS}/LfrRepos/lfr-worktree.sh" || exit 98
LFR_REPO_ROOTS=("${T}/repos")
LFR_WORKTREE_ROOT="${T}/worktrees"
LFR_BUNDLES_DIRS=("${T}/worktrees" "${T}/bundles")
LFR_WORKTREE_SOURCES=()
LFR_WORKTREE_BASE=master
LFR_IDEA_TEMPLATE="${T}/no-template"
_LFR_REPOS_LOG_DIR="${T}/logs"
_LFR_ANT_LOG_DIR="${T}/logs"
for _v in "${LFR_REPO_ROOTS[@]}" "${LFR_WORKTREE_ROOT}" "${LFR_BUNDLES_DIRS[@]}" \
		"${LFR_IDEA_TEMPLATE}" "${_LFR_REPOS_LOG_DIR}" "${HOME}" "${XDG_CONFIG_HOME}" \
		"${XDG_CACHE_HOME}" "${TMPDIR}"; do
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


def idea_hash(path):
	"""The Java String.hashCode of the path, in hex, as _lfrWorktreeIdeaHash."""

	value = 0

	for char in path:
		value = (31 * value + ord(char)) % 4294967296

	return "%x" % value


def portal_ext(database, host="localhost", port="5432"):
	return (
		"jdbc.default.driverClassName=org.postgresql.Driver\n"
		"jdbc.default.url=jdbc:postgresql://%s:%s/%s?useUnicode=true\n"
		"jdbc.default.username=liferay\n"
		"jdbc.default.password=secret\n" % (host, port, database))


class LfrWorktreeTestCase(unittest.TestCase):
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

		stubs = {name: LOGGING_STUB for name in LOGGING_STUBS}

		stubs.update({"pgrep": PGREP_STUB, "ps": PS_STUB, "psql": PSQL_STUB})

		for name, text in stubs.items():
			path = os.path.join(cls.stubs, name)

			write(path, text)
			os.chmod(path, 0o755)

	@classmethod
	def tearDownClass(cls):
		cls.class_folder.cleanup()

	def setUp(self):
		self.folder = tempfile.TemporaryDirectory()
		self.addCleanup(self.folder.cleanup)

		self.root = os.path.realpath(self.folder.name)
		self.home = os.path.join(self.root, "home")
		self.state = os.path.join(self.root, "state")
		self.fake_log = os.path.join(self.root, "fake.log")
		self.worktrees = os.path.join(self.root, "worktrees")
		self.bundles = os.path.join(self.root, "bundles")
		self.gitconfig = os.path.join(self.root, "gitconfig")

		for path in (
				self.home, self.state, self.worktrees, self.bundles,
				os.path.join(self.root, "tmp"), os.path.join(self.root, "xdg-config"),
				os.path.join(self.root, "xdg-cache")):
			os.makedirs(path)

		write(self.fake_log)
		write(os.path.join(self.state, "dbs"))
		write(
			self.gitconfig,
			"[user]\n\tname = test\n\temail = test@example.com\n"
			"[init]\n\tdefaultBranch = master\n"
			"[commit]\n\tgpgsign = false\n"
			"[tag]\n\tgpgsign = false\n")

		self.clone = self.make_clone()

	def env(self):
		return {
			"FAKE_LOG": self.fake_log,
			"FAKE_STATE": self.state,
			"GIT_CONFIG_GLOBAL": self.gitconfig,
			"GIT_CONFIG_NOSYSTEM": "1",
			"HOME": self.home,
			"LANG": "C.UTF-8",
			"LFR_TEST_ROOT": self.root,
			"LFR_WORKTREE_IDEA": "0",
			"LFRTOOLS": LFRTOOLS,
			"PATH": self.stubs + ":" + self.sysbin,
			"TMPDIR": os.path.join(self.root, "tmp"),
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

	def make_clone(self):
		clone = os.path.join(self.root, "repos", "liferay-portal")

		write(
			os.path.join(clone, "app.server.properties"),
			"app.server.parent.dir=${project.dir}/../bundles\n")
		write(
			os.path.join(clone, "build.properties"),
			"build.binaries.cache.repository.name=liferay-binaries-cache-2020\n")
		write(
			os.path.join(clone, ".gitignore"),
			"*.%s.properties\n/.gradle/\n" % FAKE_USER)

		subprocess.run(
			["git", "init", "-q", clone], check=True,
			env={**self.env(), "PATH": "/usr/bin:/bin"})
		self.git(clone, "add", "-A")
		self.git(clone, "commit", "-q", "-m", "Start")

		# The per-user files of the clone, which lfrWorktree copies.
		self.source_bundle = os.path.join(self.root, "source-bundle")

		write(
			os.path.join(clone, "app.server.%s.properties" % FAKE_USER),
			"app.server.parent.dir=%s\n" % self.source_bundle)
		write(
			os.path.join(self.source_bundle, "portal-ext.properties"),
			portal_ext("lportal"))

		# The shared binaries cache next to the clone.
		os.makedirs(os.path.join(self.root, "repos", "liferay-binaries-cache-2020"))

		return clone

	def log(self):
		return read(self.fake_log).splitlines()

	def psql_calls(self, word):
		return [line for line in self.log() if line.startswith("psql ") and word in line]

	def dbs(self):
		return read(os.path.join(self.state, "dbs")).split()

	def home_of(self, branch):
		return os.path.join(self.worktrees, "liferay-portal-" + branch)

	def branches(self):
		return self.git(self.clone, "branch", "--format=%(refname:short)").split()

	def make_worktree(self, branch):
		result = self.bash('lfrWorktree "%s"' % branch)

		self.assertEqual(0, result.returncode, result.stderr)

		return self.home_of(branch)


class LfrWorktreeTest(LfrWorktreeTestCase):

	def test_makes_the_nested_layout_on_its_own_database(self):
		home = self.make_worktree("LPD-1")

		self.assertTrue(os.path.isfile(os.path.join(home, "portal", "app.server.properties")))
		self.assertIn("LPD-1", self.branches())
		self.assertIn(
			"jdbc:postgresql://localhost:5432/portal-lpd-1?useUnicode=true",
			read(os.path.join(home, "bundles", "portal-ext.properties")))

		# The source bundle keeps its own database.
		self.assertIn(
			"/lportal?", read(os.path.join(self.source_bundle, "portal-ext.properties")))
		self.assertEqual(["portal-lpd-1"], self.dbs())
		self.assertEqual(1, len(self.psql_calls('create database "portal-lpd-1"')))

	def test_makes_one_home_for_a_branch_with_a_slash(self):
		result = self.bash('lfrWorktree "LPD-1/map-fragment"')

		self.assertEqual(0, result.returncode, result.stderr)

		home = self.home_of("LPD-1-map-fragment")

		self.assertTrue(os.path.isfile(os.path.join(home, "portal", "app.server.properties")))
		self.assertFalse(os.path.exists(self.home_of("LPD-1")))
		self.assertIn("LPD-1/map-fragment", self.branches())
		self.assertEqual(["portal-lpd-1-map-fragment"], self.dbs())

	def test_writes_the_marker(self):
		home = self.make_worktree("LPD-1")

		marker = dict(
			line.split("=", 1)
			for line in read(os.path.join(home, ".lfr-worktree")).splitlines())

		self.assertEqual(self.clone, marker["repo"])
		self.assertEqual("LPD-1", marker["branch"])
		self.assertEqual("portal-lpd-1", marker["database"])
		self.assertEqual("", marker["source"])
		self.assertTrue(marker["created"])

	def test_points_the_per_user_properties_at_its_bundle(self):
		home = self.make_worktree("LPD-1")

		self.assertEqual(
			"app.server.parent.dir=${project.dir}/../bundles\n",
			read(os.path.join(home, "portal", "app.server.%s.properties" % FAKE_USER)))
		self.assertEqual(
			os.path.join(self.root, "repos", "liferay-binaries-cache-2020"),
			os.readlink(os.path.join(home, "liferay-binaries-cache-2020")))

	def test_does_not_make_a_database_that_exists(self):
		write(os.path.join(self.state, "dbs"), "portal-lpd-1\n")

		self.make_worktree("LPD-1")

		self.assertEqual([], self.psql_calls("create database"))

	def test_refuses_a_home_that_exists(self):
		home = self.home_of("LPD-1")

		write(os.path.join(home, "keep.txt"), "mine")

		result = self.bash("lfrWorktree LPD-1")

		self.assertEqual(1, result.returncode)
		self.assertIn("already exists", result.stderr)
		self.assertEqual("mine", read(os.path.join(home, "keep.txt")))
		self.assertNotIn("LPD-1", self.branches())

	def test_refuses_an_unknown_base(self):
		result = self.bash("lfrWorktree LPD-1 no-such-base")

		self.assertEqual(1, result.returncode)
		self.assertIn("base ref 'no-such-base' not found", result.stderr)
		self.assertFalse(os.path.exists(self.home_of("LPD-1")))

	def add_ee_upstream(self):
		ee = os.path.join(self.root, "github", "liferay", "liferay-portal-ee.git")

		subprocess.run(
			["git", "clone", "-q", "--bare", self.clone, ee], check=True,
			env={**self.env(), "PATH": "/usr/bin:/bin"})
		self.git(ee, "branch", "release-2026.q1", "master")
		self.git(self.clone, "remote", "add", "upstream", ee)

	def test_refuses_a_master_branch_in_the_ee_clone(self):
		self.add_ee_upstream()

		result = self.bash("lfrWorktree LPD-1 upstream/master")

		self.assertEqual(1, result.returncode)
		self.assertIn("from a liferay-portal clone", result.stderr)
		self.assertFalse(os.path.exists(self.home_of("LPD-1")))
		self.assertNotIn("LPD-1", self.branches())

	def test_refuses_a_public_master_branch_in_the_ee_clone(self):
		self.add_ee_upstream()
		self.git(self.clone, "remote", "rename", "upstream", "upstream-ee")
		public = os.path.join(self.root, "github", "liferay", "liferay-portal.git")
		subprocess.run(
			["git", "clone", "-q", "--bare", self.clone, public], check=True,
			env={**self.env(), "PATH": "/usr/bin:/bin"})
		self.git(self.clone, "remote", "add", "upstream", public)
		self.git(self.clone, "fetch", "-q", "upstream")

		result = self.bash("lfrWorktree LPD-1 upstream/master")

		self.assertEqual(1, result.returncode)
		self.assertIn("from a liferay-portal clone", result.stderr)
		self.assertFalse(os.path.exists(self.home_of("LPD-1")))
		self.assertNotIn("LPD-1", self.branches())

	def test_makes_a_release_branch_in_the_ee_clone(self):
		self.add_ee_upstream()

		result = self.bash("lfrWorktree LPD-1-release-2026.q1 upstream/release-2026.q1")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("LPD-1-release-2026.q1", self.branches())

	def test_checks_out_a_branch_that_exists(self):
		self.git(self.clone, "branch", "LPD-2")

		result = self.bash("lfrWorktree LPD-2 no-such-base")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			"LPD-2",
			self.git(os.path.join(self.home_of("LPD-2"), "portal"), "branch", "--show-current"))

	def test_needs_a_branch(self):
		result = self.bash("lfrWorktree")

		self.assertEqual(1, result.returncode)
		self.assertIn("usage", result.stderr)


class WriteMarkerTest(LfrWorktreeTestCase):

	def test_no_bundle_gives_an_empty_database(self):
		home = os.path.join(self.root, "w", "liferay-portal-x")

		os.makedirs(home)

		result = self.bash('_lfrWorktreeWriteMarker "%s" /src/repo LPD-9 /src/source' % home)

		self.assertEqual(0, result.returncode, result.stderr)

		lines = read(os.path.join(home, ".lfr-worktree")).splitlines()

		self.assertEqual(
			["repo=/src/repo", "branch=LPD-9", "database=", "source=/src/source"],
			lines[:4])
		self.assertTrue(lines[4].startswith("created="))

	def test_reads_the_database_of_the_bundle(self):
		home = os.path.join(self.root, "w", "liferay-portal-x")

		write(os.path.join(home, "bundles", "portal-ext.properties"), portal_ext("portal-abc"))

		self.bash('_lfrWorktreeWriteMarker "%s" "%s" LPD-9' % (home, self.clone))

		self.assertIn("database=portal-abc\n", read(os.path.join(home, ".lfr-worktree")))
		self.assertTrue(os.path.islink(os.path.join(home, "liferay-binaries-cache-2020")))


class CacheLinksTest(LfrWorktreeTestCase):

	def test_links_only_the_caches_that_exist(self):
		home = os.path.join(self.root, "w", "liferay-portal-x")

		os.makedirs(home)

		self.bash('_lfrWorktreeCacheLinks "%s" "%s"' % (home, self.clone))

		self.assertEqual(["liferay-binaries-cache-2020"], sorted(os.listdir(home)))

	def test_leaves_an_entry_that_exists(self):
		home = os.path.join(self.root, "w", "liferay-portal-x")
		dangling = os.path.join(home, "liferay-binaries-cache-2020")

		os.makedirs(home)
		os.symlink("/nonexistent-cache", dangling)

		self.bash('_lfrWorktreeCacheLinks "%s" "%s"' % (home, self.clone))

		self.assertEqual("/nonexistent-cache", os.readlink(dangling))


class NestedPropertiesTest(LfrWorktreeTestCase):

	def run_nested(self, clone_files):
		src = os.path.join(self.root, "src", "clone")
		dst = os.path.join(self.root, "dst")

		os.makedirs(dst)

		for name, text in clone_files.items():
			write(os.path.join(src, name), text)

		result = self.bash('_lfrWorktreeNestedProperties "%s" "%s"' % (src, dst))

		self.assertEqual(0, result.returncode, result.stderr)

		return dst, result

	def test_known_cache_becomes_relative(self):
		dst, _ = self.run_nested({
			"app.server.tester.properties": "app.server.parent.dir=/elsewhere\nkeep=1\n",
			"build.tester.properties": "build.binaries.cache.dir=/a/liferay-binaries-cache-2017\n",
		})

		self.assertEqual(
			"app.server.parent.dir=${project.dir}/../bundles\nkeep=1\n",
			read(os.path.join(dst, "app.server.tester.properties")))
		self.assertEqual(
			"build.binaries.cache.dir=../liferay-binaries-cache-2017\n",
			read(os.path.join(dst, "build.tester.properties")))

	def test_other_cache_stays_absolute(self):
		dst, result = self.run_nested({
			"build.tester.properties": "build.binaries.cache.dir=../my-cache\n",
		})

		self.assertEqual(
			"build.binaries.cache.dir=%s\n" % os.path.join(self.root, "src", "my-cache"),
			read(os.path.join(dst, "build.tester.properties")))
		self.assertIn("does not exist", result.stderr)

	def test_default_cache_comes_from_build_properties(self):
		dst, _ = self.run_nested({
			"build.properties": "build.binaries.cache.repository.name=liferay-binaries-cache-2020\n",
		})

		self.assertEqual(
			"build.binaries.cache.dir=../liferay-binaries-cache-2020\n",
			read(os.path.join(dst, "build.tester.properties")))
		self.assertEqual(
			"app.server.parent.dir=${project.dir}/../bundles\n",
			read(os.path.join(dst, "app.server.tester.properties")))

	def test_no_cache_writes_no_cache_file(self):
		dst, result = self.run_nested({"other.txt": "x"})

		self.assertFalse(os.path.exists(os.path.join(dst, "build.tester.properties")))
		self.assertIn("binaries cache -> not set", result.stderr)

	def test_copies_only_the_files_of_the_user(self):
		dst, _ = self.run_nested({
			"portal-ext.properties": "x=1\n",
			"test.tester.properties": "a=b\n",
			"test.someone.properties": "a=c\n",
		})

		self.assertEqual(
			["app.server.tester.properties", "test.tester.properties"], sorted(os.listdir(dst)))


class GradlePropertiesTest(LfrWorktreeTestCase):
	"""_lfrWorktreeGradleProperties, after a copy of a source build.

	On 2026-12-11 the master clone had moved after its build. Its
	.gradle/gradle.properties still named the old .m2 and bundle, and the
	copy put them in a worktree.
	"""

	def setUp(self):
		super().setUp()

		self.src = os.path.join(self.root, "src", "portal")
		self.src_bundle = os.path.join(self.root, "src", "bundles")
		self.dir = os.path.join(self.root, "wt", "portal")
		self.dst_bundle = os.path.join(self.root, "wt", "bundles")
		self.gradle = os.path.join(self.dir, ".gradle", "gradle.properties")
		self.bin = os.path.join(self.root, "bin")

		for path in (self.src, self.src_bundle, self.dir, self.dst_bundle, self.bin):
			os.makedirs(path)

		write(os.path.join(self.dir, "build.xml"), "<project />\n")

	def source_file(self, clone, bundle):
		write(
			os.path.join(self.src, ".gradle", "gradle.properties"),
			"liferay.home=%s\nsdk.dir=%s/tools/sdk\n"
			"jacoco.agent.jar=-javaagent\\:%s/lib/jacoco.jar\n"
			"systemProp.maven.repo.local=%s/.m2\n" % (bundle, clone, clone, clone))

	def ant(self, home):
		"""An ant that writes the file with liferay.home=<home>."""

		path = os.path.join(self.bin, "ant")

		write(
			path,
			'#!/bin/bash\necho "ant $*" >>"${FAKE_LOG}"\nmkdir -p .gradle\n'
			'printf "liferay.home=%%s\\nsystemProp.maven.repo.local=%%s\\n" '
			'"%s" "$PWD/.m2" >.gradle/gradle.properties\n' % home)
		os.chmod(path, 0o755)

	def run_function(self):
		return self.bash(
			'PATH="%s:${PATH}" _lfrWorktreeGradleProperties "%s" "%s" "%s" "%s"' % (
				self.bin, self.src, self.dir, self.src_bundle, self.dst_bundle))

	def test_ant_writes_the_paths_of_the_worktree(self):
		self.source_file("/old/liferay-portal", "/old/bundles/liferay-bundle-master")
		self.ant(self.dst_bundle)

		result = self.run_function()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("ant -q update-gradle-properties", self.log())
		self.assertEqual(
			"liferay.home=%s\nsystemProp.maven.repo.local=%s/.m2\n" % (
				self.dst_bundle, self.dir),
			read(self.gradle))

	def test_without_ant_rewrites_the_paths_of_the_source(self):
		self.source_file(self.src, self.src_bundle)

		result = self.run_function()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			"liferay.home=%s\nsdk.dir=%s/tools/sdk\n"
			"jacoco.agent.jar=-javaagent\\:%s/lib/jacoco.jar\n"
			"systemProp.maven.repo.local=%s/.m2\n" % (
				self.dst_bundle, self.dir, self.dir, self.dir),
			read(self.gradle))

	def test_without_ant_refuses_the_paths_of_a_moved_source(self):
		self.source_file("/old/liferay-portal", "/old/bundles/liferay-bundle-master")

		result = self.run_function()

		self.assertEqual(1, result.returncode)
		self.assertIn("liferay.home=/old/bundles/liferay-bundle-master", result.stderr)
		self.assertIn("would not go to %s" % self.dst_bundle, result.stderr)

	def test_a_wrong_ant_result_falls_back_to_the_rewrite(self):
		self.source_file(self.src, self.src_bundle)
		self.ant("/somewhere/else")

		result = self.run_function()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("liferay.home=%s\n" % self.dst_bundle, read(self.gradle))

	def test_refuses_an_m2_outside_the_worktree(self):
		write(
			os.path.join(self.src, ".gradle", "gradle.properties"),
			"liferay.home=%s\nsystemProp.maven.repo.local=/old/liferay-portal/.m2\n" % (
				self.src_bundle))

		result = self.run_function()

		self.assertEqual(1, result.returncode)
		self.assertIn("systemProp.maven.repo.local=/old/liferay-portal/.m2", result.stderr)


class IdeaInitImlTest(LfrWorktreeTestCase):

	def test_copies_the_untracked_iml_files_in_any_locale(self):
		"""The locale puts app/ before app-api/, and comm wants the byte order."""

		target = os.path.join(self.root, "target")

		write(os.path.join(self.clone, "tracked", "tracked.iml"), "branch")
		self.git(self.clone, "add", "-A")
		self.git(self.clone, "commit", "-q", "-m", "Track")
		self.git(self.clone, "worktree", "add", "-q", target)

		write(os.path.join(self.clone, "tracked", "tracked.iml"), "source")
		write(os.path.join(self.clone, ".idea", "modules.xml"))

		untracked = [
			"account-vies/account-vies.iml",
			"account-vies-api/account-vies-api.iml"]

		for name in untracked:
			write(os.path.join(self.clone, name), "source")

		result = self.bash(
			"""
			export LANG=en_US.UTF-8
			_lfrWorktreeIdeaName() { :; }
			_lfrWorktreeIdeaRecentProject() { :; }
			_lfrWorktreeIdeaRunConfigurations() { :; }
			_lfrWorktreeIdeaTrustProject() { :; }
			_lfrWorktreeIdeaWaitClosed() { :; }
			lfrWorktreeIdeaInit "%s" "%s"
			""" % (target, self.clone))

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertNotIn("sorted order", result.stderr)

		for name in untracked:
			self.assertEqual("source", read(os.path.join(target, name)))

		self.assertEqual(
			"branch", read(os.path.join(target, "tracked", "tracked.iml")))


class IdeaInitLaterTest(LfrWorktreeTestCase):
	"""The timer runs the lfrWorktreeIdeaInit that a running IntelliJ stopped."""

	RUNNING = "return 0"
	CLOSED = "return 1"

	def setUp(self):
		super().setUp()

		self.target = os.path.join(self.root, "target")
		self.recent_file = os.path.join(
			self.root, "xdg-config", "JetBrains", "IntelliJIdea2025.1", "options",
			"recentProjects.xml")
		self.queue = os.path.join(self.root, "xdg-state", "lfrTools", "idea-init")
		self.timer_unit = os.path.join(
			self.root, "xdg-config", "systemd", "user", "lfr-idea-clean.timer")

		self.git(self.clone, "worktree", "add", "-q", self.target)
		write(os.path.join(self.clone, ".idea", "modules.xml"), "source")
		write(self.recent_file, "<application>\n  <map>\n  </map>\n</application>")
		write(self.timer_unit)

	def run_idea(self, running, command):
		# The stub of rsync copies nothing, so copy the one file that matters.
		return self.bash(
			'export XDG_STATE_HOME="${T}/xdg-state"\n'
			"_lfrWorktreeIdeaRunning() { %s; }\n"
			"_lfrWorktreeIdeaRunConfigurations() { :; }\n"
			'rsync() { cp "${@: -2:1}modules.xml" "${@: -1}"; }\n'
			"%s" % (running, command))

	def init(self, running, *args):
		return self.run_idea(
			running, "lfrWorktreeIdeaInit \"%s\" \"%s\" %s </dev/null" % (
				self.target, self.clone, " ".join(args)))

	def timer(self, running):
		result = self.run_idea(running, "lfrWorktreeIdeaClean --timer")

		self.assertEqual(0, result.returncode, result.stderr)

		return result

	def has_project(self):
		return (
			os.path.exists(os.path.join(self.target, ".idea", "modules.xml")),
			self.target in read(self.recent_file))

	def test_runs_after_intellij_closes(self):
		result = self.init(self.RUNNING)

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("within 10 minutes after you close it", result.stderr)
		self.assertEqual((False, False), self.has_project())

		self.timer(self.RUNNING)

		self.assertEqual((False, False), self.has_project())

		self.timer(self.CLOSED)

		self.assertEqual((True, True), self.has_project())
		self.assertFalse(os.path.exists(self.queue))
		self.assertFalse(os.path.exists(self.queue + ".run"))

	def test_drops_a_worktree_that_is_gone(self):
		self.init(self.RUNNING)
		self.git(self.clone, "worktree", "remove", "--force", self.target)

		result = self.timer(self.CLOSED)

		self.assertIn("is gone, so it gets no IntelliJ project", result.stderr)
		self.assertFalse(os.path.exists(self.target))
		self.assertNotIn(self.target, read(self.recent_file))
		self.assertFalse(os.path.exists(self.queue))

	def test_drops_a_worktree_that_left_only_its_gradle_folder(self):
		self.init(self.RUNNING)
		self.git(self.clone, "worktree", "remove", "--force", self.target)
		write(os.path.join(self.target, ".gradle", "daemon", "registry.bin"))

		self.timer(self.CLOSED)

		self.assertEqual((False, False), self.has_project())

	def test_adds_only_the_entry_for_recent(self):
		write(os.path.join(self.target, ".idea", "modules.xml"), "own")

		self.init(self.RUNNING, "--recent")
		self.timer(self.CLOSED)

		self.assertEqual((True, True), self.has_project())
		self.assertEqual("own", read(os.path.join(self.target, ".idea", "modules.xml")))

	def test_keeps_no_redo_for_later(self):
		write(os.path.join(self.target, ".idea", "modules.xml"), "own")

		result = self.init(self.RUNNING, "--redo")

		self.assertEqual(1, result.returncode)
		self.assertFalse(os.path.exists(self.queue))

	def test_refuses_without_the_timer(self):
		os.remove(self.timer_unit)

		result = self.init(self.RUNNING)

		self.assertEqual(1, result.returncode)
		self.assertFalse(os.path.exists(self.queue))

	def test_runs_each_kept_init_and_a_run_that_was_cut_short(self):
		other = os.path.join(self.root, "other")

		self.git(self.clone, "worktree", "add", "-q", other)
		self.init(self.RUNNING)
		write(self.queue + ".run", "%s\t%s\t\n" % (other, self.clone))

		self.timer(self.CLOSED)

		self.assertEqual((True, True), self.has_project())
		self.assertIn(other, read(self.recent_file))

	def test_keeps_the_entry_when_intellij_starts_during_the_copy(self):
		# Closed until the copy made modules.xml, then running.
		self.init('[ -f "%s/.idea/modules.xml" ]' % self.target)

		self.assertEqual((True, False), self.has_project())

		self.timer(self.CLOSED)

		self.assertEqual((True, True), self.has_project())

	def test_rename_adds_the_new_folder_later(self):
		home = self.make_worktree("LPD-1")

		write(os.path.join(home, "portal", ".idea", "modules.xml"))
		write(
			self.recent_file,
			"<application>\n  <map>\n    <entry key=\"%s/portal\">\n      <value />\n"
			"    </entry>\n  </map>\n</application>" % home)

		result = self.run_idea(
			self.RUNNING, "lfrWorktreeRename LPD-1 LPD-2 </dev/null")
		new_home = home.replace("LPD-1", "LPD-2")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("lfrWorktreeRename: IntelliJ is running, so", result.stderr)

		self.timer(self.CLOSED)
		self.timer(self.CLOSED)

		self.assertIn(new_home + "/portal", read(self.recent_file))
		self.assertNotIn(home + "/portal", read(self.recent_file))

	def listed_worktree(self, branch="LPD-1"):
		"""A worktree that IntelliJ lists, with its trust answer and its task state."""

		home = self.make_worktree(branch)
		options = os.path.dirname(self.recent_file)

		write(os.path.join(home, "portal", ".idea", "modules.xml"))
		write(
			self.recent_file,
			"<application>\n  <map>\n    <entry key=\"%s/portal\">\n      <value />\n"
			"    </entry>\n  </map>\n</application>" % home)
		write(
			os.path.join(options, "trusted-paths.xml"),
			"<application>\n  <map>\n    <entry key=\"%s\" value=\"true\" />\n"
			"    <entry key=\"%s/portal\" value=\"false\" />\n  </map>\n</application>" % (
				self.clone, home))
		write(self.task_file(branch), "tasks of " + branch)

		return home

	def task_file(self, branch):
		return os.path.join(
			os.path.dirname(os.path.dirname(self.recent_file)), "tasks",
			"liferay_portal_%s.tasks.zip" % branch.replace("-", "_"))

	def rename(self, running, old, new):
		result = self.run_idea(
			running, "LFR_IDEA_TEMPLATE=\"%s\" lfrWorktreeRename %s %s </dev/null" % (
				self.clone, old, new))

		self.assertEqual(0, result.returncode, result.stderr)

		return result

	def assert_moved(self, home, new_home, branch, new_branch):
		trusted = read(os.path.join(os.path.dirname(self.recent_file), "trusted-paths.xml"))

		self.assertIn(new_home + "/portal\"", read(self.recent_file))
		self.assertNotIn(home + "/portal\"", read(self.recent_file))
		self.assertIn("<entry key=\"%s/portal\" value=\"false\" />" % new_home, trusted)
		self.assertNotIn(home + "/portal\"", trusted)
		self.assertEqual("tasks of " + branch, read(self.task_file(new_branch)))
		self.assertFalse(os.path.exists(self.task_file(branch)))

	def test_rename_moves_the_trust_answer_and_the_task_state_later(self):
		home = self.listed_worktree()

		self.rename(self.RUNNING, "LPD-1", "LPD-2")
		self.timer(self.RUNNING)

		self.assertTrue(os.path.exists(self.task_file("LPD-1")))

		self.timer(self.CLOSED)
		self.timer(self.CLOSED)

		self.assert_moved(home, self.home_of("LPD-2"), "LPD-1", "LPD-2")

	def test_two_renames_move_the_state_to_the_last_name(self):
		home = self.listed_worktree()

		self.rename(self.RUNNING, "LPD-1", "LPD-2")
		self.rename(self.RUNNING, "LPD-2", "LPD-3")
		self.timer(self.CLOSED)
		self.timer(self.CLOSED)

		self.assert_moved(home, self.home_of("LPD-3"), "LPD-1", "LPD-3")

	def test_a_manual_clean_moves_the_state_before_it_clears_the_old_project(self):
		home = self.listed_worktree()

		self.rename(self.RUNNING, "LPD-1", "LPD-2")

		result = self.run_idea(self.CLOSED, "lfrWorktreeIdeaClean")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assert_moved(home, self.home_of("LPD-2"), "LPD-1", "LPD-2")
		self.assertFalse(os.path.exists(self.queue))

	def test_keeps_the_rename_when_intellij_starts_before_its_turn(self):
		home = self.listed_worktree()

		self.rename(self.RUNNING, "LPD-1", "LPD-2")

		before = read(self.queue)

		# Closed at the first check of the timer, then running.
		self.timer('[ -e "${T}/checked" ] || { : >"${T}/checked"; return 1; }')

		self.assertEqual(before, read(self.queue))
		self.assertTrue(os.path.exists(self.task_file("LPD-1")))

		self.timer(self.CLOSED)
		self.timer(self.CLOSED)

		self.assert_moved(home, self.home_of("LPD-2"), "LPD-1", "LPD-2")

	def test_a_failed_init_fails_the_run_but_stops_nothing_else(self):
		broken = os.path.join(self.root, "broken")
		gone = os.path.join(self.root, "gone")

		self.git(self.clone, "worktree", "add", "-q", broken)

		for command in ("lfrWorktreeIdeaClean --timer", "lfrWorktreeIdeaClean"):
			with self.subTest(command=command):
				shutil.rmtree(os.path.join(broken, ".idea"), ignore_errors=True)
				write(
					self.recent_file,
					"<application>\n  <map>\n    <entry key=\"%s\">\n      <value />\n"
					"    </entry>\n  </map>\n</application>" % gone)
				write(os.path.join(os.path.dirname(self.queue), "idea-gone"), gone + "\n")

				# The clone "broken" has no project to copy, so the first init fails.
				write(
					self.queue,
					"%s\t%s\t\t\n%s\t%s\t\t\n" % (
						self.target, broken, broken, self.clone))

				result = self.run_idea(self.CLOSED, command)

				self.assertEqual(1, result.returncode)
				self.assertIn(
					"%s did not get its IntelliJ project" % self.target, result.stderr)
				self.assertNotIn(
					"%s did not get its IntelliJ project" % broken, result.stderr)
				self.assertIn(broken, read(self.recent_file))
				self.assertNotIn(gone, read(self.recent_file))
				self.assertFalse(os.path.exists(self.queue))
				self.assertFalse(os.path.exists(self.queue + ".run"))

	def notifications(self, command="lfrWorktreeIdeaClean --timer", running=CLOSED):
		"""Run the command, and give the arguments of each notification: the fake ID is 7."""

		path = os.path.join(self.root, "notifications")

		write(path)

		result = self.run_idea(
			running,
			"notify-send() { echo \"$*\" >>\"%s\"; echo 7; }\n%s" % (path, command))

		self.assertNotIn("\n7\n", "\n" + result.stdout)

		return result, read(path).splitlines()

	def test_the_timer_tells_when_the_project_is_not_ready_and_when_it_is(self):
		self.init(self.RUNNING)

		_, lines = self.notifications(running=self.RUNNING)

		self.assertEqual([], lines)

		result, lines = self.notifications()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(2, len(lines), lines)
		self.assertIn("--urgency=critical", lines[0])
		self.assertIn("Do not open target in IntelliJ yet", lines[0])
		self.assertIn("--urgency=critical", lines[1])
		self.assertIn("--replace-id=7", lines[1])
		self.assertIn("target is ready for IntelliJ", lines[1])

		_, lines = self.notifications()

		self.assertEqual([], lines)

	def test_the_timer_tells_that_a_failed_project_is_not_ready(self):
		broken = os.path.join(self.root, "broken")

		os.makedirs(broken)
		write(self.queue, "%s\t%s\t\t\n" % (self.target, broken))

		result, lines = self.notifications()

		self.assertEqual(1, result.returncode)
		self.assertEqual(2, len(lines), lines)
		self.assertIn("--replace-id=7", lines[1])
		self.assertIn("target did not get its IntelliJ project", lines[1])

	def test_the_timer_does_not_say_ready_when_intellij_starts_before_the_copy(self):
		self.init(self.RUNNING)

		_, lines = self.notifications(running='[ -s "${T}/notifications" ]')

		self.assertEqual((False, False), self.has_project())
		self.assertEqual(2, len(lines), lines)
		self.assertIn("target still waits for its IntelliJ project", lines[1])
		self.assertTrue(os.path.exists(self.queue))

	def test_no_notification_for_an_entry_alone_or_a_clean_by_hand(self):
		self.init(self.RUNNING)

		_, lines = self.notifications("lfrWorktreeIdeaClean")

		self.assertEqual((True, True), self.has_project())
		self.assertEqual([], lines)

		self.init(self.RUNNING, "--recent")

		_, lines = self.notifications()

		self.assertEqual([], lines)

	def test_a_failed_notification_does_not_stop_the_init(self):
		self.init(self.RUNNING)

		result = self.run_idea(
			self.CLOSED, "notify-send() { return 1; }\nlfrWorktreeIdeaClean --timer")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual((True, True), self.has_project())

	def test_a_project_made_by_hand_meanwhile_is_not_a_failure(self):
		self.init(self.RUNNING)
		write(os.path.join(self.target, ".idea", "modules.xml"), "own")

		self.timer(self.CLOSED)

		self.assertEqual((True, True), self.has_project())
		self.assertEqual("own", read(os.path.join(self.target, ".idea", "modules.xml")))

	def test_clears_nothing_while_another_command_holds_the_queue(self):
		self.listed_worktree()
		self.rename(self.RUNNING, "LPD-1", "LPD-2")
		self.timer(self.RUNNING)

		with open(os.path.join(os.path.dirname(self.queue), ".idea-init.lock"), "w") as lock:
			fcntl.flock(lock, fcntl.LOCK_EX)

			for command in ("lfrWorktreeIdeaClean --timer", "lfrWorktreeIdeaClean"):
				result = self.run_idea(self.CLOSED, "LFR_IDEA_LOCK_WAIT=1 " + command)

				self.assertEqual(1, result.returncode)
				self.assertIn("another lfrTools command", result.stderr)

		self.assertTrue(os.path.exists(self.task_file("LPD-1")))
		self.assertTrue(os.path.exists(self.queue))

	def test_rename_keeps_an_init_that_waits(self):
		# One rename with IntelliJ open, and one after it closed but before the timer ran.
		for running, old, new in (
				(self.RUNNING, "LPD-4", "LPD-5"), (self.CLOSED, "LPD-6", "LPD-7")):
			with self.subTest(old=old):
				home = self.make_worktree(old)

				self.run_idea(
					self.RUNNING, "lfrWorktreeIdeaInit \"%s/portal\" \"%s\" </dev/null" % (
						home, self.clone))
				self.rename(running, old, new)

				result = self.timer(self.CLOSED)
				new_dir = os.path.join(self.home_of(new), "portal")

				self.assertNotIn("is gone", result.stderr)
				self.assertTrue(
					os.path.exists(os.path.join(new_dir, ".idea", "modules.xml")))
				self.assertIn(new_dir, read(self.recent_file))

	def test_rename_leaves_the_init_of_another_worktree(self):
		self.make_worktree("LPD-1")
		self.make_worktree("LPD-10")

		line = "%s/portal\t%s\t\t\n" % (self.home_of("LPD-10"), self.clone)

		write(self.queue, line)

		self.rename(self.RUNNING, "LPD-1", "LPD-2")

		self.assertEqual(line, read(self.queue))

	def test_remove_names_the_timer_only_when_it_is_installed(self):
		self.make_worktree("LPD-1")
		self.make_worktree("LPD-2")

		result = self.run_idea(self.RUNNING, "lfrWorktreeRemove LPD-1 </dev/null")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("lfr-idea-clean.timer clears", result.stderr)
		self.assertNotIn("run lfrWorktreeIdeaClean", result.stderr)

		os.remove(self.timer_unit)

		result = self.run_idea(self.RUNNING, "lfrWorktreeRemove LPD-2 </dev/null")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("run lfrWorktreeIdeaClean", result.stderr)

	def test_task_state_follows_the_name_of_the_project(self):
		home = self.listed_worktree()
		portal = os.path.join(os.path.dirname(self.task_file("LPD-1")), "portal.tasks.zip")

		# A project with the name "portal" and another worktree own these.
		write(portal, "other")
		write(self.task_file("LPD-10"), "other")

		self.rename(self.CLOSED, "LPD-1", "LPD-2")
		self.assert_moved(home, self.home_of("LPD-2"), "LPD-1", "LPD-2")

		result = self.run_idea(self.CLOSED, "lfrWorktreeRemove LPD-2 --force </dev/null")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertFalse(os.path.exists(self.task_file("LPD-2")))
		self.assertEqual("other", read(portal))
		self.assertEqual("other", read(self.task_file("LPD-10")))


class IdeaLockTest(LfrWorktreeTestCase):
	"""Commands that run at the same time do not break or lose the IntelliJ settings."""

	COUNT = 12

	def setUp(self):
		super().setUp()

		self.jetbrains = os.path.join(self.root, "xdg-config", "JetBrains")
		self.options = os.path.join(self.jetbrains, "IntelliJIdea2025.1", "options")

		# The names differ in length, so that a short write over a long one leaves a tail.
		self.dirs = [
			"/worktrees/liferay-portal-%d%s/portal" % (i, "-x" * i)
			for i in range(self.COUNT)]

	def option_file(self, name, entries=()):
		path = os.path.join(self.options, name)

		write(
			path,
			"<application>\n  <map>\n%s  </map>\n</application>" % "".join(entries))

		return path

	def run_together(self, command):
		return self.bash(
			"_lfrWorktreeIdeaRunning() { return 1; }\n" +
			"".join("%s &\n" % (command % path) for path in self.dirs) + "wait\n")

	def keys(self, path):
		return [
			entry.getAttribute("key")
			for entry in xml.dom.minidom.parse(path).getElementsByTagName("entry")]

	def trust(self, prefix=""):
		return self.bash(
			prefix + "_lfrWorktreeIdeaLocked _lfrWorktreeIdeaTrustProject /source \"%s\" test" % self.dirs[0])

	def trusted_paths(self):
		return self.option_file(
			"trusted-paths.xml", ["        <entry key=\"/source\" value=\"true\" />\n"])

	def test_adds_each_project(self):
		source = os.path.join(self.root, "source")

		os.makedirs(source)

		self.dirs = [self.root + path for path in self.dirs]

		for path in self.dirs:
			write(os.path.join(path, ".idea", "modules.xml"))

		recent = self.option_file("recentProjects.xml")
		trusted = self.option_file(
			"trusted-paths.xml",
			["        <entry key=\"%s\" value=\"true\" />\n" % source])

		self.run_together("lfrWorktreeIdeaInit \"%%s\" \"%s\" --recent" % source)

		self.assertEqual(sorted(self.dirs), sorted(self.keys(recent)))
		self.assertEqual(sorted([source] + self.dirs), sorted(self.keys(trusted)))

	def test_each_call_of_a_write_function_takes_the_lock(self):
		calls = [
			line.strip()
			for line in read(os.path.join(LFRTOOLS, "LfrRepos", "lfr-worktree.sh")).splitlines()
			if re.search(
				r"^[^#]*_lfrWorktree(IdeaTrustProject|IdeaRecentProject|RemoveIdeaEntry|"
				r"RemoveIdeaRecentFile) ", line)]

		self.assertTrue(calls)
		self.assertEqual([], [call for call in calls if "_lfrWorktreeIdeaLocked " not in call])

	def test_removes_each_project(self):
		recent = self.option_file(
			"recentProjects.xml",
			[
				"    <entry key=\"%s\">\n      <value />\n    </entry>\n" % path
				for path in ["/keep"] + self.dirs])
		trusted = self.option_file(
			"trusted-paths.xml",
			[
				"    <entry key=\"%s\" value=\"true\" />\n" % path
				for path in ["/keep"] + self.dirs])
		other = os.path.join(self.options, "other.xml")

		write(
			other,
			"<application>\n&quot;file.chooser.recent.files&quot;: [\n%s\n]\n</application>" %
			",\n".join("&quot;%s&quot;" % path for path in ["/keep"] + self.dirs))

		self.run_together("_lfrWorktreeRemoveIdeaProject \"%s\" test")

		self.assertEqual(["/keep"], self.keys(recent))
		self.assertEqual(["/keep"], self.keys(trusted))
		self.assertEqual(
			"<application>\n&quot;file.chooser.recent.files&quot;: [\n"
			"&quot;/keep&quot;\n]\n</application>", read(other))

	def test_leaves_the_file_alone_when_the_lock_stays_taken(self):
		path = self.trusted_paths()
		before = read(path)

		with open(os.path.join(self.jetbrains, ".lfr-idea.lock"), "w") as lock:
			fcntl.flock(lock, fcntl.LOCK_EX)

			result = self.trust("LFR_IDEA_LOCK_WAIT=1\n")

		self.assertEqual(1, result.returncode)
		self.assertIn("another lfrTools command", result.stderr)
		self.assertEqual(before, read(path))

	def test_writes_without_a_lock_where_flock_is_missing(self):
		path = self.trusted_paths()

		result = self.trust(
			"command() { [ \"$2\" != flock ] && builtin command \"$@\"; }\n")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(["/source", self.dirs[0]], self.keys(path))
		self.assertFalse(os.path.exists(os.path.join(self.jetbrains, ".lfr-idea.lock")))

	def test_does_nothing_without_an_intellij_config(self):
		result = self.trust()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertFalse(os.path.exists(self.jetbrains))


class IdeaReplaceTest(LfrWorktreeTestCase):
	"""An IntelliJ that starts during a write reads the full old file or the full new file."""

	ENTRY = "        <entry key=\"%s\" value=\"true\" />\n"

	WRITES = {
		"other.xml": "_lfrWorktreeRemoveIdeaRecentFile \"%s\" /gone",
		"recentProjects.xml": "_lfrWorktreeIdeaRecentProject /new test",
		"trusted-paths.xml": "_lfrWorktreeIdeaTrustProject /gone /new test",
		"trusted-paths.xml ": "_lfrWorktreeRemoveIdeaEntry \"%s\" /gone",
	}

	def setUp(self):
		super().setUp()

		self.options = os.path.join(
			self.root, "xdg-config", "JetBrains", "IntelliJIdea2025.1", "options")

	def option_file(self, name):
		path = os.path.join(self.options, name.strip())

		if name == "other.xml":
			text = (
				"<application>\n&quot;file.chooser.recent.files&quot;: [\n"
				"&quot;/gone&quot;,\n&quot;/keep&quot;\n]\n</application>")
		else:
			text = "<application>\n  <map>\n%s%s  </map>\n</application>" % (
				self.ENTRY % "/gone", self.ENTRY % "/keep")

		write(path, text)
		os.chmod(path, 0o640)

		return path, text

	def run_write(self, name, path, prefix=""):
		command = self.WRITES[name]

		return self.bash(
			"_lfrWorktreeIdeaRunning() { return 1; }\n" + prefix +
			(command % path if "%s" in command else command))

	def test_a_reader_of_the_old_file_keeps_the_full_text(self):
		for name in self.WRITES:
			with self.subTest(name=name):
				path, text = self.option_file(name)

				with open(path, encoding="utf-8") as reader:
					result = self.run_write(name, path)

					self.assertEqual(0, result.returncode, result.stderr)
					self.assertNotEqual(text, read(path))
					self.assertEqual(text, reader.read())

				xml.dom.minidom.parse(path)

				self.assertIn("/keep", read(path))
				self.assertEqual(0o640, os.stat(path).st_mode & 0o777)
				self.assertEqual([name.strip()], os.listdir(self.options))

				os.remove(path)

	def test_keeps_a_file_that_is_a_link(self):
		for name in self.WRITES:
			with self.subTest(name=name):
				path, text = self.option_file(name)
				target = os.path.join(self.root, "target.xml")

				os.rename(path, target)
				os.symlink(target, path)

				self.run_write(name, path)

				self.assertTrue(os.path.islink(path))
				self.assertNotEqual(text, read(target))

				os.remove(path)
				os.remove(target)

	def test_a_failed_write_leaves_the_old_file_and_no_copy(self):
		for name in self.WRITES:
			with self.subTest(name=name):
				path, text = self.option_file(name)

				result = self.run_write(name, path, "mv() { return 1; }\n")

				self.assertEqual(1, result.returncode)
				self.assertEqual(text, read(path))
				self.assertEqual([name.strip()], os.listdir(self.options))

				os.remove(path)


class IdeaCleanTest(LfrWorktreeTestCase):
	"""lfrWorktreeIdeaClean forgets each project that is gone, and no other one."""

	def setUp(self):
		super().setUp()

		self.options = os.path.join(
			self.root, "xdg-config", "JetBrains", "IntelliJIdea2025.1", "options")
		self.workspaces = os.path.join(self.root, "workspaces")

		os.makedirs(os.path.join(self.workspaces, "kept"))
		os.makedirs(os.path.join(self.root, "worktrees"), exist_ok=True)

	def list_projects(self, *paths):
		write(
			os.path.join(self.options, "recentProjects.xml"),
			"<application>\n  <map>\n%s  </map>\n</application>" % "".join(
				"    <entry key=\"%s\">\n      <value />\n    </entry>\n" % path
				for path in paths))

	def dry(self, prefix=""):
		result = self.bash(prefix + "lfrWorktreeIdeaCleanDry")

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.splitlines()

	def test_lists_a_deleted_project_that_is_not_a_worktree(self):
		gone = os.path.join(self.workspaces, "gone")

		self.list_projects(gone, os.path.join(self.workspaces, "kept"))

		self.assertEqual([gone], self.dry())

	def test_lists_a_deleted_project_when_no_worktree_root_exists(self):
		gone = os.path.join(self.workspaces, "gone")
		missing = os.path.join(self.root, "missing")

		self.list_projects(
			gone, os.path.join(missing, "liferay-portal-LPD-1", "portal"))

		self.assertEqual(
			[gone],
			self.dry("LFR_WORKTREE_ROOT=\"%s\"\nLFR_REPO_ROOTS=()\n" % missing))

	def test_lists_a_deleted_project_in_the_home_folder(self):
		result = self.bash(
			"mkdir -p \"${HOME}/workspaces/kept\"\nprintf '%s' \"${HOME}\"")

		self.list_projects("$USER_HOME$/workspaces/gone")

		self.assertEqual([result.stdout + "/workspaces/gone"], self.dry())

	def test_leaves_a_project_on_a_drive_that_is_not_mounted(self):
		mount_point = os.path.join(self.root, "drive")

		os.makedirs(mount_point)

		self.list_projects(
			os.path.join(mount_point, "gone"),
			os.path.join(mount_point, "workspaces", "gone"))

		self.assertEqual([], self.dry())

	def test_lists_a_worktree_only_when_its_home_folder_is_gone(self):
		gone = os.path.join(self.root, "worktrees", "liferay-portal-LPD-1", "portal")
		home = os.path.join(self.root, "worktrees", "liferay-portal-LPD-2")

		os.makedirs(os.path.join(home, "bundles"))

		self.list_projects(gone, os.path.join(home, "portal"))

		self.assertEqual([gone], self.dry())

	def test_clears_a_deleted_project_that_is_not_a_worktree(self):
		gone = os.path.join(self.workspaces, "gone")
		kept = os.path.join(self.workspaces, "kept")
		index = os.path.join(
			self.root, "xdg-cache", "JetBrains", "IntelliJIdea2025.1", "index")

		for path in (gone, kept):
			os.makedirs(os.path.join(index, "project." + idea_hash(path)))

		self.list_projects(gone, kept)

		result = self.bash(
			"_lfrWorktreeIdeaRunning() { return 1; }\nlfrWorktreeIdeaClean")

		self.assertEqual(0, result.returncode, result.stderr)

		recent = read(os.path.join(self.options, "recentProjects.xml"))

		self.assertNotIn(gone, recent)
		self.assertIn(kept, recent)
		self.assertEqual(["project." + idea_hash(kept)], os.listdir(index))

	def clean(self, *args, running="return 1"):
		return self.bash(
			'export XDG_STATE_HOME="${T}/xdg-state"\n'
			'systemctl() { echo "systemctl $*" >>"${FAKE_LOG}"; }\n'
			'_lfrToolsEntry="${T}/lfrTools.sh"; touch "${_lfrToolsEntry}"\n'
			"_lfrWorktreeIdeaRunning() { %s; }\n"
			"lfrWorktreeIdeaClean %s" % (running, " ".join(args)))

	def recent(self):
		return read(os.path.join(self.options, "recentProjects.xml"))

	def test_timer_clears_a_project_that_two_runs_found_gone(self):
		gone = os.path.join(self.workspaces, "gone")
		later = os.path.join(self.workspaces, "later")

		self.list_projects(gone)

		result = self.clean("--timer")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual("", result.stderr)
		self.assertIn(gone, self.recent())

		self.list_projects(gone, later)

		result = self.clean("--timer")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertNotIn(gone, self.recent())
		self.assertIn(later, self.recent())

	def test_timer_keeps_a_project_that_came_back(self):
		moved = os.path.join(self.workspaces, "moved")

		self.list_projects(moved)
		self.clean("--timer")
		os.makedirs(moved)
		self.clean("--timer")
		os.rmdir(moved)
		self.clean("--timer")

		self.assertIn(moved, self.recent())

	def test_timer_does_nothing_while_intellij_runs(self):
		gone = os.path.join(self.workspaces, "gone")

		self.list_projects(gone)

		for _ in range(2):
			result = self.clean("--timer", running="return 0")

			self.assertEqual(0, result.returncode, result.stderr)
			self.assertEqual("", result.stderr)

		self.assertIn(gone, self.recent())

		self.clean("--timer")

		self.assertNotIn(gone, self.recent())

	def test_refuses_without_a_terminal_while_intellij_runs(self):
		gone = os.path.join(self.workspaces, "gone")

		self.list_projects(gone)

		result = self.clean("</dev/null", running="return 0")

		self.assertEqual(1, result.returncode)
		self.assertIn("IntelliJ is running; close it first", result.stderr)
		self.assertIn(gone, self.recent())

	def test_stops_when_intellij_starts_during_the_clean(self):
		first = os.path.join(self.workspaces, "gone-1")
		second = os.path.join(self.workspaces, "gone-2")

		self.list_projects(first, second)

		# Closed for the check at the start and for the first project, then running.
		result = self.clean(running='calls=$((${calls:-0} + 1)); [ "${calls}" -gt 2 ]')

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("IntelliJ started", result.stderr)
		self.assertNotIn(first, self.recent())
		self.assertIn(second, self.recent())

	def test_install_writes_the_timer_and_uninstall_removes_it(self):
		unit_dir = os.path.join(self.root, "xdg-config", "systemd", "user")

		result = self.clean("--install")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn(
			"source \"%s/lfrTools.sh\" && lfrWorktreeIdeaClean --timer" % self.root,
			read(os.path.join(unit_dir, "lfr-idea-clean.service")))
		self.assertIn(
			"ExecCondition=/usr/bin/test -f \"%s/lfrTools.sh\"" % self.root,
			read(os.path.join(unit_dir, "lfr-idea-clean.service")))
		self.assertIn(
			"OnUnitActiveSec=10min", read(os.path.join(unit_dir, "lfr-idea-clean.timer")))
		self.assertIn("systemctl --user enable --now lfr-idea-clean.timer", self.log())

		result = self.clean("--uninstall")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual([], os.listdir(unit_dir))
		self.assertIn("systemctl --user disable --now lfr-idea-clean.timer", self.log())

	def test_the_service_notifies_only_about_a_failure(self):
		self.clean("--install")

		unit = read(os.path.join(
			self.root, "xdg-config", "systemd", "user", "lfr-idea-clean.service"))
		command = re.search(r"^ExecStopPost=/bin/sh -c '(.+)'$", unit, re.M).group(1)

		for result, count in (("success", 0), ("exec-condition", 0), ("exit-code", 1)):
			with self.subTest(result=result):
				write(self.fake_log)

				# systemd reads $$ as one $.
				subprocess.run(
					["/bin/sh", "-c", 'notify_send() { echo "$*" >>"$FAKE_LOG"; }\n' + command.replace("$$", "$").replace("notify-send", "notify_send")],
					check=True, env={**self.env(), "SERVICE_RESULT": result})

				self.assertEqual(count, len(self.log()))

		self.assertIn("journalctl --user -u lfr-idea-clean.service", self.log()[0])

	def test_install_refuses_without_lfrtools_loaded(self):
		result = self.bash(
			'systemctl() { echo "systemctl $*" >>"${FAKE_LOG}"; }\n'
			"unset _lfrToolsEntry\nlfrWorktreeIdeaClean --install")

		self.assertEqual(1, result.returncode)
		self.assertIn("load lfrTools.sh first", result.stderr)
		self.assertFalse(any(line.startswith("systemctl") for line in self.log()))

	def test_refuses_an_unknown_argument(self):
		result = self.clean("--now")

		self.assertEqual(1, result.returncode)
		self.assertIn("unknown argument --now", result.stderr)


class DatabasePointersTest(LfrWorktreeTestCase):

	def test_finds_each_config_that_names_the_database(self):
		expected = [
			os.path.join(self.bundles, "a", "portal-ext.properties"),
			os.path.join(self.bundles, "b", "portal-setup-wizard.properties"),
			os.path.join(self.bundles, "c", "liferay-dxp", "portal-ext.properties"),
			os.path.join(self.worktrees, "liferay-portal-x", "bundles", "portal-ext.properties"),
		]

		for path in expected:
			write(path, portal_ext("portal-shared"))

		write(os.path.join(self.bundles, "d", "portal-ext.properties"), portal_ext("portal-shared2"))
		write(os.path.join(self.bundles, "e", "portal-ext.properties"), portal_ext("portal-share"))
		write(os.path.join(self.bundles, "f", "deep", "x", "portal-ext.properties"), portal_ext("portal-shared"))

		result = self.bash("_lfrWorktreeDatabasePointers portal-shared")

		self.assertEqual(sorted(expected), sorted(result.stdout.split()))

	def test_skips_a_missing_root(self):
		result = self.bash(
			'LFR_BUNDLES_DIRS=("${T}/missing"); _lfrWorktreeDatabasePointers portal-x; echo "rc=$?"')

		self.assertEqual("rc=0", result.stdout.strip())


class DropDatabaseTest(LfrWorktreeTestCase):

	def drop(self, database):
		return self.bash(
			'_lfrWorktreeDropDatabase localhost 5432 liferay secret "%s"' % database)

	def test_drops_only_the_named_database(self):
		write(os.path.join(self.state, "dbs"), "portal-lpd-1\nportal-lpd-10\nlportal\n")

		result = self.drop("portal-lpd-1")

		self.assertIn("dropped the portal-lpd-1 database (8 MB)", result.stderr)
		self.assertEqual(["portal-lpd-10", "lportal"], self.dbs())
		self.assertEqual(
			["psql -h localhost -p 5432 -U liferay -q -c drop database \"portal-lpd-1\""],
			self.psql_calls("drop database"))

	def test_leaves_a_master_like_database(self):
		write(os.path.join(self.state, "dbs"), "portal-master\nportal-master-ee\nlportal\n")

		for database in ("portal-master", "portal-master-ee", "lportal"):
			result = self.drop(database)

			self.assertIn("master-like %s" % database, result.stderr)

		self.assertEqual(3, len(self.dbs()))
		self.assertEqual([], self.psql_calls(""))

	def test_leaves_a_database_that_a_bundle_names(self):
		write(os.path.join(self.state, "dbs"), "portal-lpd-1\n")
		write(os.path.join(self.bundles, "other", "portal-ext.properties"), portal_ext("portal-lpd-1"))

		result = self.drop("portal-lpd-1")

		self.assertIn("other bundles still point at it", result.stderr)
		self.assertEqual(["portal-lpd-1"], self.dbs())

	def test_leaves_a_database_with_connections(self):
		write(os.path.join(self.state, "dbs"), "portal-lpd-1\n")
		write(os.path.join(self.state, "connections"), "2\n")

		result = self.drop("portal-lpd-1")

		self.assertIn("2 connections are open", result.stderr)
		self.assertEqual(["portal-lpd-1"], self.dbs())

	def test_missing_database_is_not_dropped(self):
		result = self.drop("portal-lpd-1")

		self.assertIn("there is no portal-lpd-1 database", result.stderr)
		self.assertEqual([], self.psql_calls("drop database"))

	def test_no_psql(self):
		result = self.bash(
			'PATH="${PATH#*:}"; _lfrWorktreeDropDatabase h 1 u p portal-lpd-1')

		self.assertIn("psql not found", result.stderr)
		self.assertEqual([], self.psql_calls(""))

	def test_failed_drop_says_so(self):
		write(os.path.join(self.state, "dbs"), "portal-lpd-1\n")
		write(os.path.join(self.state, "psql_fail"))

		result = self.drop("portal-lpd-1")

		self.assertIn("could not drop portal-lpd-1", result.stderr)


class RemoveHomeTest(LfrWorktreeTestCase):

	def test_removes_a_home_with_only_the_marker_and_links(self):
		home = os.path.join(self.worktrees, "liferay-portal-x")
		cache = os.path.join(self.root, "repos", "liferay-binaries-cache-2020")

		write(os.path.join(cache, "data.jar"), "data")
		write(os.path.join(home, ".lfr-worktree"), "branch=x\n")
		os.symlink(cache, os.path.join(home, "liferay-binaries-cache-2020"))

		result = self.bash('_lfrWorktreeRemoveHome "%s"' % home)

		self.assertFalse(os.path.exists(home), result.stderr)
		self.assertEqual("data", read(os.path.join(cache, "data.jar")))

	def test_keeps_a_home_that_holds_more(self):
		home = os.path.join(self.worktrees, "liferay-portal-x")

		write(os.path.join(home, ".lfr-worktree"), "branch=x\n")
		write(os.path.join(home, "bundles", "portal-ext.properties"), "x")

		result = self.bash('_lfrWorktreeRemoveHome "%s"' % home)

		self.assertIn("still holds: bundles", result.stderr)
		self.assertTrue(os.path.isfile(os.path.join(home, ".lfr-worktree")))

	def test_keeps_a_home_with_a_real_cache_folder(self):
		home = os.path.join(self.worktrees, "liferay-portal-x")

		write(os.path.join(home, ".lfr-worktree"), "branch=x\n")
		write(os.path.join(home, "liferay-binaries-cache-2020", "data.jar"), "data")

		self.bash('_lfrWorktreeRemoveHome "%s"' % home)

		self.assertEqual("data", read(os.path.join(home, "liferay-binaries-cache-2020", "data.jar")))

	def test_empty_argument_is_a_no_op(self):
		result = self.bash('_lfrWorktreeRemoveHome ""; echo "rc=$?"')

		self.assertEqual("rc=0", result.stdout.strip())


class RemoveTest(LfrWorktreeTestCase):

	def remove(self, *args):
		return self.bash("lfrWorktreeRemove " + " ".join(args))

	def test_removes_only_its_own_worktree_branch_bundle_and_database(self):
		home_a = self.make_worktree("LPD-1")
		home_b = self.make_worktree("LPD-2")

		result = self.remove("LPD-1")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertFalse(os.path.exists(home_a))
		self.assertNotIn("LPD-1", self.branches())
		self.assertEqual(["portal-lpd-2"], self.dbs())
		self.assertEqual(1, len(self.psql_calls("drop database")))

		# The other worktree, its branch, its bundle, and its database stay.
		self.assertIn("LPD-2", self.branches())
		self.assertTrue(os.path.isfile(os.path.join(home_b, ".lfr-worktree")))
		self.assertTrue(os.path.isfile(os.path.join(home_b, "portal", "app.server.properties")))
		self.assertTrue(os.path.isfile(os.path.join(home_b, "bundles", "portal-ext.properties")))
		self.assertTrue(os.path.isfile(os.path.join(self.source_bundle, "portal-ext.properties")))
		self.assertTrue(os.path.isdir(os.path.join(self.root, "repos", "liferay-binaries-cache-2020")))
		self.assertIn(
			os.path.join(home_b, "portal"), self.git(self.clone, "worktree", "list"))

	def test_a_branch_with_a_longer_name_is_not_taken(self):
		# git lists the main worktree first, and the order of the others comes
		# from readdir. Thus the clone has LPD-10, so that LPD-10 is first.
		self.git(self.clone, "checkout", "-q", "-b", "LPD-10")

		home = self.make_worktree("LPD-1")

		result = self.remove("LPD-1")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertFalse(os.path.exists(home))
		self.assertEqual("LPD-10", self.git(self.clone, "branch", "--show-current"))
		self.assertTrue(os.path.isfile(os.path.join(self.clone, "app.server.properties")))
		self.assertNotIn("LPD-1", self.branches())

	def test_clears_only_the_intellij_state_of_its_own_project(self):
		home_a = self.make_worktree("LPD-1")
		home_b = self.make_worktree("LPD-2")
		dir_a = os.path.join(home_a, "portal")
		dir_b = os.path.join(home_b, "portal")
		caches = os.path.join(self.root, "xdg-cache", "JetBrains", "IntelliJIdea2025.1", "index")
		recent = os.path.join(
			self.root, "xdg-config", "JetBrains", "IntelliJIdea2025.1", "options",
			"recentProjects.xml")

		os.makedirs(os.path.join(caches, "portal." + idea_hash(dir_a)))
		os.makedirs(os.path.join(caches, "portal." + idea_hash(dir_b)))
		write(
			recent,
			"<application>\n  <map>\n"
			"    <entry key=\"%s\">\n      <value />\n    </entry>\n"
			"    <entry key=\"%s\">\n      <value />\n    </entry>\n"
			"  </map>\n</application>" % (dir_a, dir_b))

		self.remove("LPD-1")

		self.assertEqual(["portal." + idea_hash(dir_b)], os.listdir(caches))
		self.assertNotIn(dir_a, read(recent))
		self.assertIn(dir_b, read(recent))

	def test_keeps_a_database_that_another_bundle_uses(self):
		home = self.make_worktree("LPD-1")

		write(os.path.join(self.bundles, "other", "portal-ext.properties"), portal_ext("portal-lpd-1"))

		result = self.remove("LPD-1")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertFalse(os.path.exists(home))
		self.assertEqual(["portal-lpd-1"], self.dbs())
		self.assertEqual([], self.psql_calls("drop database"))
		self.assertIn("other bundles still point at it", result.stderr)

	def test_keep_bundle_keeps_the_bundle_and_the_database(self):
		home = self.make_worktree("LPD-1")

		result = self.remove("LPD-1", "--keep-bundle")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertTrue(os.path.isfile(os.path.join(home, "bundles", "portal-ext.properties")))
		self.assertTrue(os.path.isfile(os.path.join(home, ".lfr-worktree")))
		self.assertFalse(os.path.exists(os.path.join(home, "portal")))
		self.assertNotIn("LPD-1", self.branches())
		self.assertEqual(["portal-lpd-1"], self.dbs())

	def test_keep_database_deletes_the_bundle_only(self):
		home = self.make_worktree("LPD-1")

		result = self.remove("LPD-1", "--keep-database")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertFalse(os.path.exists(home))
		self.assertEqual(["portal-lpd-1"], self.dbs())
		self.assertEqual([], self.psql_calls("drop database"))

	def test_refuses_while_its_tomcat_runs(self):
		home = self.make_worktree("LPD-1")

		write(
			os.path.join(self.state, "ps"),
			"java -Dcatalina.base=%s/bundles/tomcat-10.1 -Dx=y\n" % home)

		result = self.remove("LPD-1")

		self.assertEqual(1, result.returncode)
		self.assertIn("a Tomcat is running", result.stderr)
		self.assertTrue(os.path.isdir(os.path.join(home, "portal")))
		self.assertIn("LPD-1", self.branches())
		self.assertEqual(["portal-lpd-1"], self.dbs())

	def test_a_tomcat_of_another_bundle_does_not_block(self):
		self.make_worktree("LPD-1")

		write(
			os.path.join(self.state, "ps"),
			"java -Dcatalina.base=%s/tomcat-10.1\n" % self.source_bundle)

		result = self.remove("LPD-1")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertNotIn("LPD-1", self.branches())

	def test_refuses_a_master_like_branch(self):
		for branch in ("master", "master-ee", "origin/master"):
			result = self.remove(branch)

			self.assertEqual(1, result.returncode)
			self.assertIn("master-like", result.stderr)

		self.assertIn("master", self.branches())

	def test_refuses_the_branch_of_the_current_checkout(self):
		home = self.make_worktree("LPD-1")

		result = self.bash("lfrWorktreeRemove LPD-1", cwd=os.path.join(home, "portal"))

		self.assertEqual(1, result.returncode)
		self.assertIn("is checked out here", result.stderr)
		self.assertTrue(os.path.isdir(os.path.join(home, "portal")))

	def test_branch_with_no_worktree(self):
		self.git(self.clone, "branch", "LPD-3")

		result = self.remove("LPD-3")

		self.assertEqual(1, result.returncode)
		self.assertIn("no worktree has LPD-3", result.stderr)
		self.assertIn("LPD-3", self.branches())

	def test_unmerged_branch_needs_force(self):
		home = self.make_worktree("LPD-1")
		checkout = os.path.join(home, "portal")

		self.git(checkout, "commit", "-q", "--allow-empty", "-m", "Work")

		result = self.remove("LPD-1")

		self.assertEqual(1, result.returncode)
		self.assertIn("is unmerged", result.stderr)
		self.assertIn("LPD-1", self.branches())
		self.assertEqual(["portal-lpd-1"], self.dbs())

	def test_force_deletes_an_unmerged_branch(self):
		home = self.make_worktree("LPD-1")

		self.git(os.path.join(home, "portal"), "commit", "-q", "--allow-empty", "-m", "Work")

		result = self.remove("LPD-1", "--force")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertNotIn("LPD-1", self.branches())
		self.assertFalse(os.path.exists(home))
		self.assertEqual([], self.dbs())

	def test_dirty_worktree_needs_force(self):
		home = self.make_worktree("LPD-1")

		write(os.path.join(home, "portal", "new.txt"), "work")

		result = self.remove("LPD-1")

		self.assertEqual(1, result.returncode)
		self.assertIn("worktree has changes", result.stderr)
		self.assertEqual("work", read(os.path.join(home, "portal", "new.txt")))
		self.assertIn("LPD-1", self.branches())

	def test_unknown_option(self):
		result = self.remove("LPD-1", "--keep-all")

		self.assertEqual(1, result.returncode)
		self.assertIn("unknown option --keep-all", result.stderr)


class RenameDatabaseTest(LfrWorktreeTestCase):

	def rename(self, properties):
		path = os.path.join(self.root, "p", "portal-ext.properties")

		write(path, properties)

		return self.bash(
			'_lfrWorktreeRenameDatabase "%s" portal-a portal-b; echo "rc=$?"' % path)

	def test_renames_the_database(self):
		write(os.path.join(self.state, "dbs"), "portal-a\nportal-ab\n")

		result = self.rename(portal_ext("portal-a"))

		self.assertEqual("rc=0", result.stdout.strip())
		self.assertEqual(["portal-b", "portal-ab"], self.dbs())

	def test_missing_database_returns_2(self):
		result = self.rename(portal_ext("portal-a"))

		self.assertEqual("rc=2", result.stdout.strip())
		self.assertEqual([], self.psql_calls("alter database"))

	def test_failed_rename_returns_1(self):
		write(os.path.join(self.state, "dbs"), "portal-a\n")
		write(os.path.join(self.state, "psql_fail"))

		result = self.rename(portal_ext("portal-a"))

		self.assertEqual("rc=1", result.stdout.strip())
		self.assertEqual(["portal-a"], self.dbs())

	def test_not_postgresql_returns_1(self):
		result = self.rename("jdbc.default.url=jdbc:mysql://localhost/portal-a\n")

		self.assertEqual("rc=1", result.stdout.strip())
		self.assertEqual([], self.psql_calls(""))

	def test_connection_without_a_port_uses_5432(self):
		write(os.path.join(self.state, "dbs"), "portal-a\n")

		self.rename(
			"jdbc.default.url=jdbc:postgresql://dbhost/portal-a\n"
			"jdbc.default.username=u\n")

		self.assertTrue(self.psql_calls("-h dbhost -p 5432 -U u"))


class RenameTest(LfrWorktreeTestCase):

	def test_moves_the_home_branch_bundle_and_database(self):
		old_home = self.make_worktree("LPD-1")
		other_home = self.make_worktree("LPD-2")
		old_dir = os.path.join(old_home, "portal")

		state = os.path.join(old_home, "bundles", "osgi", "state")
		setenv = os.path.join(old_home, "bundles", "tomcat-10.1", "bin", "setenv.sh")
		gradle = os.path.join(old_dir, ".gradle", "gradle.properties")

		write(os.path.join(state, "cache"), "x")
		write(setenv, "AGENT=%s/bundles/jacoco.jar DEST=%s/build\n" % (old_home, old_dir))
		write(gradle, "liferay.home=%s/bundles\nother=/keep/me\n" % old_home)

		result = self.bash("lfrWorktreeRename LPD-1 LPD-5")

		self.assertEqual(0, result.returncode, result.stderr)

		new_home = self.home_of("LPD-5")

		self.assertFalse(os.path.exists(old_home))
		self.assertTrue(os.path.isdir(os.path.join(new_home, "portal")))
		self.assertEqual(
			"LPD-5", self.git(os.path.join(new_home, "portal"), "branch", "--show-current"))
		self.assertNotIn("LPD-1", self.branches())
		self.assertEqual(["portal-lpd-5", "portal-lpd-2"], self.dbs())
		self.assertIn(
			"/portal-lpd-5?",
			read(os.path.join(new_home, "bundles", "portal-ext.properties")))
		self.assertFalse(os.path.exists(os.path.join(new_home, "bundles", "osgi", "state")))
		self.assertEqual(
			"AGENT=%s/bundles/jacoco.jar DEST=%s/portal/build\n" % (new_home, new_home),
			read(os.path.join(new_home, "bundles", "tomcat-10.1", "bin", "setenv.sh")))
		self.assertEqual(
			"liferay.home=%s/bundles\nother=/keep/me\n" % new_home,
			read(os.path.join(new_home, "portal", ".gradle", "gradle.properties")))

		marker = read(os.path.join(new_home, ".lfr-worktree"))

		self.assertIn("branch=LPD-5\n", marker)
		self.assertIn("database=portal-lpd-5\n", marker)

		# The other worktree stays as it is.
		self.assertIn("LPD-2", self.branches())
		self.assertIn(
			"/portal-lpd-2?",
			read(os.path.join(other_home, "bundles", "portal-ext.properties")))

	def test_keep_database_keeps_the_database_name(self):
		self.make_worktree("LPD-1")

		result = self.bash("lfrWorktreeRename LPD-1 LPD-5 --keep-database")

		self.assertEqual(0, result.returncode, result.stderr)

		new_home = self.home_of("LPD-5")

		self.assertIn("LPD-5", self.branches())
		self.assertEqual(["portal-lpd-1"], self.dbs())
		self.assertEqual([], self.psql_calls("alter database"))
		self.assertIn(
			"/portal-lpd-1?",
			read(os.path.join(new_home, "bundles", "portal-ext.properties")))
		self.assertIn("database=portal-lpd-1\n", read(os.path.join(new_home, ".lfr-worktree")))

	def test_failed_database_rename_keeps_the_old_url(self):
		self.make_worktree("LPD-1")

		write(os.path.join(self.state, "psql_fail"))

		result = self.bash("lfrWorktreeRename LPD-1 LPD-5")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn(
			"/portal-lpd-1?",
			read(os.path.join(self.home_of("LPD-5"), "bundles", "portal-ext.properties")))

	def test_missing_database_is_created_under_the_new_name(self):
		self.make_worktree("LPD-1")

		write(os.path.join(self.state, "dbs"))

		result = self.bash("lfrWorktreeRename LPD-1 LPD-5")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(["portal-lpd-5"], self.dbs())
		self.assertIn(
			"/portal-lpd-5?",
			read(os.path.join(self.home_of("LPD-5"), "bundles", "portal-ext.properties")))

	def test_refuses_a_branch_that_exists(self):
		home = self.make_worktree("LPD-1")

		self.git(self.clone, "branch", "LPD-5")

		result = self.bash("lfrWorktreeRename LPD-1 LPD-5")

		self.assertEqual(1, result.returncode)
		self.assertIn("branch LPD-5 already exists", result.stderr)
		self.assertTrue(os.path.isdir(home))
		self.assertEqual(["portal-lpd-1"], self.dbs())

	def test_refuses_a_home_that_exists(self):
		home = self.make_worktree("LPD-1")

		write(os.path.join(self.home_of("LPD-5"), "keep.txt"), "mine")

		result = self.bash("lfrWorktreeRename LPD-1 LPD-5")

		self.assertEqual(1, result.returncode)
		self.assertIn("already exists", result.stderr)
		self.assertTrue(os.path.isdir(home))
		self.assertIn("LPD-1", self.branches())

	def test_refuses_while_its_tomcat_runs(self):
		home = self.make_worktree("LPD-1")

		write(
			os.path.join(self.state, "ps"),
			"java -Dcatalina.base=%s/bundles/tomcat-10.1\n" % home)

		result = self.bash("lfrWorktreeRename LPD-1 LPD-5")

		self.assertEqual(1, result.returncode)
		self.assertIn("a Tomcat is running", result.stderr)
		self.assertTrue(os.path.isdir(home))
		self.assertEqual(["portal-lpd-1"], self.dbs())

	def test_refuses_a_master_like_branch(self):
		result = self.bash("lfrWorktreeRename master LPD-5")

		self.assertEqual(1, result.returncode)
		self.assertIn("master-like", result.stderr)

	def test_refuses_the_clone_itself(self):
		self.git(self.clone, "checkout", "-q", "-b", "LPD-7")

		result = self.bash("lfrWorktreeRename LPD-7 LPD-8")

		self.assertEqual(1, result.returncode)
		self.assertIn("is the clone itself", result.stderr)
		self.assertIn("LPD-7", self.branches())

	def test_nothing_to_do(self):
		self.make_worktree("LPD-1")

		result = self.bash("lfrWorktreeRename LPD-1 LPD-1")

		self.assertEqual(1, result.returncode)
		self.assertIn("is already its name", result.stderr)

	def test_brings_the_rest_onto_a_branch_renamed_by_hand(self):
		self.make_worktree("LPD-1")

		self.git(self.clone, "branch", "-m", "LPD-1", "LPD-5")

		result = self.bash("lfrWorktreeRename LPD-5 LPD-5")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertTrue(os.path.isdir(os.path.join(self.home_of("LPD-5"), "portal")))
		self.assertEqual(["portal-lpd-5"], self.dbs())


class StackSourceTest(LfrWorktreeTestCase):
	"""_lfrWorktreeStackSource and lfrWorktreeCopyBundle on a branch of a stack.

	The clone has the branch "below" with a change of the module foo-service, and the
	branch "top" on it, with git config branch.top.lfrStack = "below top". The worktree
	of "below" has a bundle with the master build B (the stamp) and a jar of foo-service
	deployed after the change. Set on 2026-12-11, on LPD-109973: the branch copied the
	bundle of the branch below by hand, and a rebase gave each file of the branch below
	a new time.
	"""

	MODULE = "modules/apps/foo/foo-service"

	def setUp(self):
		super().setUp()

		module = os.path.join(self.clone, self.MODULE)

		write(os.path.join(module, "bnd.bnd"), "Bundle-SymbolicName: com.liferay.foo.service\n")
		write(os.path.join(module, "build.gradle"), "")
		write(os.path.join(module, ".lfrbuild-portal"), "")
		write(os.path.join(module, "src/main/java/Foo.java"), "class Foo {}\n")
		write(os.path.join(module, "src/test/java/FooTest.java"), "class FooTest {}\n")
		self.git(self.clone, "add", "-A")
		self.git(self.clone, "commit", "-q", "-m", "Build")

		self.build = self.git(self.clone, "rev-parse", "HEAD")

		self.git(self.clone, "checkout", "-q", "-b", "below")
		self.commit(self.clone, "src/main/java/Foo.java", "class Foo { int a; }\n")
		self.git(self.clone, "checkout", "-q", "-b", "top")
		write(os.path.join(self.clone, "top.txt"), "top\n")
		self.git(self.clone, "add", "-A")
		self.git(self.clone, "commit", "-q", "-m", "Top")
		self.git(self.clone, "config", "branch.top.lfrStack", "below top")

		self.below = os.path.join(self.root, "worktrees", "wt-below", "portal")

		self.git(self.clone, "worktree", "add", "-q", self.below, "below")

		self.bundle = os.path.join(self.root, "worktrees", "wt-below", "bundles")
		self.stamp = os.path.join(self.bundle, ".lfr-build-head")
		self.jar = os.path.join(self.bundle, "osgi", "modules", "com.liferay.foo.service.jar")

		write(self.stamp, "commit=%s\nclean=1\ncopied_from=/master/bundle\n" % self.build)
		write(self.jar, "jar")

		# The times of the deploy are in the future, so that each git operation of a test
		# comes after them (git_at), as in a real worktree.
		self.t0 = int(time.time()) + 1000

		self.age(self.stamp, self.t0)
		self.age(self.foo(), self.t0 + 100)
		self.age(self.jar, self.t0 + 200)

	def age(self, path, when):
		os.utime(path, (when, when))

	def foo(self):
		return os.path.join(self.below, self.MODULE, "src/main/java/Foo.java")

	def git_at(self, when, repo, *args):
		"""Run git with the reflog and commit time when."""

		subprocess.run(
			["git", "-C", repo, *args], capture_output=True, check=True,
			env={
				**self.env(), "GIT_COMMITTER_DATE": "%d +0000" % when,
				"PATH": "/usr/bin:/bin"},
			text=True)

	def commit(self, repo, path, text, when=None):
		write(os.path.join(repo, self.MODULE, path), text)
		self.git(repo, "add", "-A")
		self.git_at(when or int(time.time()), repo, "commit", "-q", "-m", "Change " + path)

	def check(self):
		return self.bash('_lfrWorktreeStackSource "%s"' % self.clone)

	def head_below(self):
		return self.git(self.clone, "rev-parse", "below")

	def test_accepts_the_bundle_that_holds_the_branch_below(self):
		result = self.check()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual("%s\t%s\n" % (self.below, self.head_below()), result.stdout)

	def test_a_branch_with_no_stack_returns_2(self):
		self.git(self.clone, "config", "--unset", "branch.top.lfrStack")

		result = self.check()

		self.assertEqual(2, result.returncode)
		self.assertEqual("", result.stderr)

	def test_the_lowest_branch_of_a_stack_returns_2(self):
		self.git(self.clone, "config", "branch.top.lfrStack", "top below")

		self.assertEqual(2, self.check().returncode)

	def test_refuses_a_module_that_is_not_deployed_after_its_change(self):
		self.age(self.jar, time.time() - 250)

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("%s is not deployed after the change of Foo.java" % self.MODULE, result.stderr)

	def test_refuses_a_module_with_no_jar(self):
		os.remove(self.jar)

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("%s is not deployed in its bundle" % self.MODULE, result.stderr)

	def test_accepts_a_file_that_git_wrote_again_with_the_same_content(self):
		self.git_at(self.t0 + 300, self.below, "checkout", "-q", "--detach")
		self.git_at(self.t0 + 300, self.below, "checkout", "-q", "below")
		self.age(self.foo(), self.t0 + 301)

		result = self.check()

		self.assertEqual(0, result.returncode, result.stderr)

	def test_refuses_a_change_committed_after_the_deploy(self):
		self.commit(self.below, "src/main/java/Foo.java", "class Foo { int b; }\n", self.t0 + 300)
		self.age(self.foo(), self.t0 + 300)
		self.git(self.clone, "rebase", "-q", "below", "top")

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("not deployed after the change of Foo.java", result.stderr)

	def test_a_test_file_needs_no_deploy(self):
		self.commit(self.below, "src/test/java/FooTest.java", "class FooTest { int b; }\n")
		self.git(self.clone, "rebase", "-q", "below", "top")

		result = self.check()

		self.assertEqual(0, result.returncode, result.stderr)

	def deploy_log(self, commit, state, when):
		stamp = datetime.datetime.fromtimestamp(when).strftime("%Y-%m-%dT%H:%M:%S")

		write(
			os.path.join(self.bundle, ".lfr-deploy-head"),
			"%s %s %s %s osgi/modules/com.liferay.foo.service.jar\n" % (
				commit, state, stamp, self.MODULE))

	def test_accepts_a_clean_deploy_of_the_same_content_from_the_deploy_log(self):
		self.deploy_log(self.head_below(), "clean", self.t0 + 200)

		# A new commit with the same content, and a file time after the jar time: the
		# time check alone refuses it, because no rebase is in the reflog.
		self.git_at(self.t0 + 300, self.below, "commit", "-q", "--amend", "-m", "Same content")
		self.git(self.clone, "rebase", "-q", "below", "top")
		self.age(self.foo(), self.t0 + 400)

		result = self.check()

		self.assertEqual(0, result.returncode, result.stderr)

	def test_uses_the_time_check_after_a_dirty_deploy(self):
		self.deploy_log(self.head_below(), "dirty", self.t0 + 200)
		self.age(self.foo(), self.t0 + 400)

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("not deployed after the change of Foo.java", result.stderr)

	def test_refuses_a_jar_of_another_module(self):
		other = os.path.join(self.bundle, "osgi", "modules", "com.liferay.other.jar")

		write(other, "jar")
		self.age(other, self.t0 + 200)

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("but no module of the branch: %s/osgi/modules/com.liferay.other.jar" % self.bundle, result.stderr)

	def test_ignores_the_test_jars_of_a_start_with_t(self):
		for folder in ("test", "modules"):
			path = os.path.join(self.bundle, "osgi", folder, "com.liferay.x.test.util.jar")

			write(path, "test jar")
			self.age(path, self.t0 + 200)

		result = self.check()

		self.assertEqual(0, result.returncode, result.stderr)

	def local_change(self, path, when):
		write(os.path.join(self.below, self.MODULE, path), "class Local {}\n")
		self.age(os.path.join(self.below, self.MODULE, path), when)

	def test_a_local_change_that_the_bundle_holds_returns_3(self):
		self.local_change("src/main/java/Foo.java", self.t0 + 150)

		result = self.check()

		self.assertEqual(3, result.returncode, result.stderr)
		self.assertEqual("%s\t%s\n" % (self.below, self.head_below()), result.stdout)
		self.assertIn(
			"its bundle holds these local changes, which no commit has: %s/src/main/java/Foo.java" % self.MODULE,
			result.stderr)

	def test_a_local_change_after_the_deploy_is_only_a_warning(self):
		self.local_change("src/main/java/Bar.java", self.t0 + 300)

		result = self.check()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn(
			"warning: its bundle does not hold these local changes, unless an earlier version of them was deployed: %s/src/main/java/Bar.java" % self.MODULE,
			result.stderr)

	def test_a_local_test_file_does_not_count(self):
		self.local_change("src/test/java/FooTest.java", self.t0 + 150)

		result = self.check()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual("", result.stderr)

	def test_a_local_change_with_another_failed_check_returns_1(self):
		self.local_change("src/main/java/Foo.java", self.t0 + 150)
		write(self.stamp, "commit=%s\nclean=0\n" % self.build)
		self.age(self.stamp, self.t0)

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertEqual("", result.stdout)
		self.assertIn("ran on a tree with local changes", result.stderr)
		self.assertIn("its bundle holds these local changes", result.stderr)

	def test_refuses_a_branch_that_does_not_contain_the_head_below(self):
		self.commit(self.below, "src/test/java/FooTest.java", "class FooTest { int b; }\n")

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("does not contain its head %s; run lfrGitRebaseStack first" % self.head_below()[:13], result.stderr)

	def test_refuses_a_base_newer_than_the_build(self):
		write(self.stamp, "commit=%s\nclean=1\n" % self.git(self.clone, "rev-parse", "master~1"))

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("its base %s is newer than the build" % self.build[:13], result.stderr)

	def test_refuses_a_build_with_local_changes(self):
		write(self.stamp, "commit=%s\nclean=0\n" % self.build)
		self.age(self.stamp, self.t0)

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("ran on a tree with local changes", result.stderr)

	def test_refuses_a_branch_below_that_master_has(self):
		self.git(self.clone, "branch", "-f", "master", "below")

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("master has each commit of the branch; copy the master build", result.stderr)

	def test_refuses_a_git_operation_under_way(self):
		os.makedirs(self.git(self.below, "rev-parse", "--git-path", "rebase-merge"))

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("a git operation is under way", result.stderr)

	def test_refuses_a_branch_below_with_no_worktree(self):
		self.git(self.clone, "worktree", "remove", "--force", self.below)

		result = self.check()

		self.assertEqual(1, result.returncode)
		self.assertIn("the branch below, below, has no worktree", result.stderr)

	def copy_bundle(self, *args):
		write(
			os.path.join(self.below, ".gradle", "gradle.properties"),
			"liferay.home=%s\nsystemProp.maven.repo.local=%s/.m2\n" % (self.bundle, self.below))

		return self.bash("lfrWorktreeCopyBundle -y %s" % " ".join(args))

	def test_copy_bundle_takes_the_bundle_of_the_branch_below(self):
		result = self.copy_bundle()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("Source : %s (the bundle of the branch below, at %s)" % (
			self.below, self.head_below()[:13]), result.stdout)
		self.assertTrue(any(
			line.startswith("rsync ") and (self.bundle + "/ ") in line for line in self.log()))
		self.assertIn(
			"stack_head=%s\n" % self.head_below(),
			read(os.path.join(self.source_bundle, ".lfr-build-head")))
		self.assertIn("the branch changes no deployed module", result.stderr)

	def test_copy_bundle_says_why_it_does_not_take_the_bundle_below(self):
		os.remove(self.jar)

		result = self.copy_bundle()

		self.assertEqual(1, result.returncode)
		self.assertIn("is not deployed in its bundle", result.stderr)
		self.assertIn("the bundle of the branch below does not fit; copy the master build", result.stderr)

	def test_copy_bundle_with_yes_does_not_take_a_bundle_with_local_changes(self):
		self.local_change("src/main/java/Foo.java", self.t0 + 150)

		result = self.copy_bundle()

		self.assertIn("its bundle holds these local changes", result.stderr)
		self.assertIn("run again with --accept-local", result.stderr)
		self.assertIn("the bundle of the branch below does not fit; copy the master build", result.stderr)
		self.assertNotIn("the bundle of the branch below, at", result.stdout)

	def test_copy_bundle_accept_local_takes_a_bundle_with_local_changes(self):
		self.local_change("src/main/java/Foo.java", self.t0 + 150)

		result = self.copy_bundle("--accept-local")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("its bundle holds these local changes", result.stderr)
		self.assertIn("Source : %s (the bundle of the branch below, at %s)" % (
			self.below, self.head_below()[:13]), result.stdout)

	def copy_bundle_on_a_terminal(self, answers):
		"""Run lfrWorktreeCopyBundle with no -y, with a terminal on stdin that gives answers."""

		write(
			os.path.join(self.below, ".gradle", "gradle.properties"),
			"liferay.home=%s\nsystemProp.maven.repo.local=%s/.m2\n" % (self.bundle, self.below))

		primary, secondary = pty.openpty()
		os.write(primary, answers.encode())

		try:
			return subprocess.run(
				["/bin/bash", "-c", PRELUDE + "lfrWorktreeCopyBundle"], capture_output=True,
				cwd=self.clone, env=self.env(), start_new_session=True, stdin=secondary,
				text=True, timeout=60)
		finally:
			os.close(primary)
			os.close(secondary)

	def test_copy_bundle_asks_and_takes_a_bundle_with_local_changes(self):
		self.local_change("src/main/java/Foo.java", self.t0 + 150)

		result = self.copy_bundle_on_a_terminal("y\ny\n")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("copy the bundle below with these local changes? [y/n]", result.stderr)
		self.assertIn("Source : %s (the bundle of the branch below, at %s)" % (
			self.below, self.head_below()[:13]), result.stdout)

	def test_copy_bundle_asks_and_does_not_take_a_bundle_with_local_changes(self):
		self.local_change("src/main/java/Foo.java", self.t0 + 150)

		result = self.copy_bundle_on_a_terminal("n\nn\n")

		self.assertIn("copy the bundle below with these local changes? [y/n]", result.stderr)
		self.assertIn("the bundle of the branch below does not fit; copy the master build", result.stderr)
		self.assertNotIn("the bundle of the branch below, at", result.stdout)

	def test_copy_bundle_from_the_worktree_below_refuses_a_bundle_that_does_not_fit(self):
		os.remove(self.jar)

		result = self.copy_bundle("--from=%s" % self.below)

		self.assertEqual(1, result.returncode)
		self.assertIn("is not a source clone, and not a worktree of the branch below whose bundle fits", result.stderr)
		self.assertFalse(any(line.startswith("rsync ") for line in self.log()))


class IdeaGradleStopTest(LfrWorktreeTestCase):
	"""lfrWorktreeIdeaGradleStop stops only the Gradle daemons on the Java of IntelliJ."""

	IDEA_DAEMON = (
		"101 /opt/idea-2026.1/jbr/bin/java -Xmx512m -cp gradle-launcher-7.3.3.jar "
		"org.gradle.launcher.daemon.bootstrap.GradleDaemon 7.3.3\n")
	BUILD_DAEMON = (
		"202 /jvm/msopenjdk-21/bin/java -Xmx6g -cp gradle-launcher-8.5.jar "
		"org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.5\n")
	STUDIO_DAEMON = (
		"303 /opt/android-studio/jbr/bin/java -cp gradle-launcher-8.5.jar "
		"org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.5\n")
	IDEA = "404 /opt/idea-2026.1/jbr/bin/java com.intellij.idea.Main\n"

	def stop(self, *args):
		return self.bash(
			'kill() { echo "kill $*" >>"${FAKE_LOG}"; }\n'
			'systemctl() { echo "systemctl $*" >>"${FAKE_LOG}"; }\n'
			"lfrWorktreeIdeaGradleStop %s" % " ".join(args))

	def kills(self):
		return [line for line in self.log() if line.startswith("kill ")]

	def test_stops_only_the_daemon_of_a_closed_intellij(self):
		write(
			os.path.join(self.state, "ps"),
			self.IDEA_DAEMON + self.BUILD_DAEMON + self.STUDIO_DAEMON)

		result = self.stop()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(["kill -TERM 101"], self.kills())
		self.assertIn("stopped the Gradle daemon 101 of a closed IntelliJ", result.stderr)

	def test_keeps_the_daemon_while_intellij_runs(self):
		write(os.path.join(self.state, "ps"), self.IDEA_DAEMON + self.IDEA)

		result = self.stop()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual([], self.kills())
		self.assertIn("IntelliJ is running, so its 1 Gradle daemon(s) stay", result.stderr)

	def test_dry_lists_and_stops_nothing(self):
		write(os.path.join(self.state, "ps"), self.IDEA_DAEMON + self.BUILD_DAEMON)

		result = self.stop("--dry")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			"101 /opt/idea-2026.1/jbr/bin/java Gradle 7.3.3\n", result.stdout)
		self.assertEqual([], self.kills())

	def test_says_so_when_there_is_no_daemon(self):
		write(os.path.join(self.state, "ps"), self.BUILD_DAEMON)

		result = self.stop()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertIn("no Gradle daemon runs on the Java of IntelliJ", result.stderr)
		self.assertEqual([], self.kills())

	def test_refuses_an_unknown_argument(self):
		result = self.stop("--now")

		self.assertEqual(1, result.returncode)
		self.assertIn("unknown argument --now", result.stderr)

	def test_install_writes_the_timer_and_enables_it(self):
		result = self.bash(
			'systemctl() { echo "systemctl $*" >>"${FAKE_LOG}"; }\n'
			'_lfrToolsEntry="${T}/lfrTools.sh"; touch "${_lfrToolsEntry}"\n'
			"lfrWorktreeIdeaGradleStop --install")

		self.assertEqual(0, result.returncode, result.stderr)
		unit_dir = os.path.join(self.root, "xdg-config", "systemd", "user")
		with open(os.path.join(unit_dir, "lfr-idea-gradle-stop.service")) as file:
			self.assertIn(
				"source \"%s/lfrTools.sh\" && lfrWorktreeIdeaGradleStop" % self.root,
				file.read())
		with open(os.path.join(unit_dir, "lfr-idea-gradle-stop.timer")) as file:
			self.assertIn("OnUnitActiveSec=10min", file.read())
		self.assertIn(
			"systemctl --user enable --now lfr-idea-gradle-stop.timer", self.log())

	def test_install_refuses_without_lfrtools_loaded(self):
		result = self.bash(
			'systemctl() { echo "systemctl $*" >>"${FAKE_LOG}"; }\n'
			"unset _lfrToolsEntry\n"
			"lfrWorktreeIdeaGradleStop --install")

		self.assertEqual(1, result.returncode)
		self.assertIn("load lfrTools.sh first", result.stderr)
		self.assertFalse(any(line.startswith("systemctl") for line in self.log()))


class CopyBundleTomcatTest(LfrWorktreeTestCase):
	"""_lfrWorktreeCopyBundle copies only the Tomcat of app.server.tomcat.version.

	Set on 2026-12-18: the source bundle kept tomcat-10.1.61 next to tomcat-10.1.63, each
	copy took both, and lfrBundles stopped at its "Multiple tomcat directories" picker.
	"""

	def setUp(self):
		super().setUp()

		self.target = os.path.join(self.root, "target")
		self.target_bundle = os.path.join(self.root, "target-bundle")

		write(
			os.path.join(self.target, "app.server.properties"),
			"app.server.parent.dir=%s\n" % self.target_bundle)

		for version in ("10.1.61", "10.1.63"):
			write(
				os.path.join(self.source_bundle, "tomcat-" + version, "bin", "catalina.sh"),
				version)

	def commit_version(self, version):
		write(
			os.path.join(self.clone, "app.server.properties"),
			"app.server.parent.dir=${project.dir}/../bundles\n"
			"    app.server.tomcat.version=%s\n" % version)
		self.git(self.clone, "commit", "-q", "-am", "Tomcat " + version)

		return self.git(self.clone, "rev-parse", "HEAD")

	def copy(self, commit, mode=""):
		write(
			os.path.join(self.source_bundle, ".lfr-build-head"),
			"commit=%s\nclean=1\n" % commit)

		result = self.bash(
			'rsync() { /usr/bin/rsync "$@"; }\n'
			'_lfrWorktreeGradleProperties() { :; }\n'
			'_lfrWorktreeCopyBundle "%s" "%s" %s' % (self.clone, self.target, mode))

		self.assertEqual(0, result.returncode, result.stderr)

		return sorted(
			name for name in os.listdir(self.target_bundle) if name.startswith("tomcat-"))

	def test_copies_only_the_tomcat_of_the_build(self):
		self.assertEqual(["tomcat-10.1.63"], self.copy(self.commit_version("10.1.63")))

	def test_reads_the_version_at_the_build_commit(self):
		commit = self.commit_version("10.1.61")

		self.commit_version("10.1.63")

		self.assertEqual(["tomcat-10.1.61"], self.copy(commit))

	def copy_sidecar(self, *jars):
		for es, version in (("8", "8.19.23"), ("9", "9.5.7")):
			module = "portal-search-elasticsearch" + es

			write(
				os.path.join(
					self.clone, "modules", "apps", module, module + "-impl", "src", "main",
					"resources", "META-INF", "sidecar", "sidecar.version"),
				version)
			write(
				os.path.join(
					self.source_bundle, "elasticsearch-sidecar", version, "bin", "elasticsearch"))

		for es in jars:
			write(
				os.path.join(
					self.source_bundle, "osgi", "portal",
					"com.liferay.portal.search.elasticsearch%s.impl.jar" % es))

		self.git(self.clone, "add", "-A", "-f", "modules")
		self.copy(self.commit_version("10.1.63"))

		return os.listdir(os.path.join(self.target_bundle, "elasticsearch-sidecar"))

	def test_copies_the_sidecar_of_elasticsearch_9(self):
		self.assertEqual(["9.5.7"], self.copy_sidecar("9"))

	def test_copies_the_sidecar_of_elasticsearch_8(self):
		self.assertEqual(["8.19.23"], self.copy_sidecar("8"))

	def test_replace_removes_the_old_tomcat_and_keeps_the_logs(self):
		for version in ("10.1.61", "10.1.63"):
			write(os.path.join(self.target_bundle, "tomcat-" + version, "logs", "catalina.out"))

		self.assertEqual(
			["tomcat-10.1.63"], self.copy(self.commit_version("10.1.63"), "replace"))
		self.assertTrue(
			os.path.exists(
				os.path.join(self.target_bundle, "tomcat-10.1.63", "logs", "catalina.out")))

	def test_copies_each_tomcat_without_a_version(self):
		self.assertEqual(
			["tomcat-10.1.61", "tomcat-10.1.63"],
			self.copy(self.git(self.clone, "rev-parse", "HEAD")))


class NotTestedTest(unittest.TestCase):

	@unittest.skip(
		"lfrWorktree with LFR_WORKTREE_SOURCES: _lfrWorktreeCopyBundle runs rsync of a "
		"real built bundle and reads a build stamp of lfrAntAll; out of scope.")
	def test_copy_bundle(self):
		pass

	@unittest.skip(
		"lfrWorktreePull: needs gh and a fetch from GitHub. The missing '|| return' "
		"after cd at lfr-worktree.sh:2538 has no effect: the next statement is "
		"'return 1' in both cases.")
	def test_pull(self):
		pass


if __name__ == "__main__":
	unittest.main()
