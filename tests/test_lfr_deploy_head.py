#!/usr/bin/env python3
"""Tests of LfrBuild/lfr-deploy-head.sh and its two deploy hooks, on fake data.

Each test makes a fake clone (git init, app.server.properties) and a fake bundle
with a build stamp in a temporary folder, with a fake HOME. The hooks run for
real, because they are the subject of the tests:

- the Gradle hook runs in the Gradle 8.5 of the Liferay wrapper, on a small
  project with a deploy Copy task. The test is skipped if that Gradle is not on
  this machine,
- the Ant hook is built by _lfrDeployHeadInstallAnt into the fake HOME, and runs
  through ~/.antrc in the real ant launcher, on a build.xml with a deploy target.

The tests prove that:

- each hook saves the jar of the build before the first deploy, records an
  absent jar for a new module, and adds one log line with HEAD, the clean or
  dirty state, the module, and the path in the bundle,
- a second deploy keeps the first saved jar,
- a bundle with no build stamp gets nothing,
- lfrUndeploy puts the saved jar back with its old time, deletes a jar that
  the build did not have, uses the source bundle for an old deploy only if it
  holds the same build, refuses otherwise, and removes the lines of the jar,
- lfrUndeploy -n changes nothing,
- _lfrDeployHeadReset and the bundle copy start the log again.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_deploy_head.py
"""

import glob
import os
import pty
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or "/media/georgelpop/Data/liferay/repos/lfrTools")

for _name in list(os.environ):
	if _name.startswith("GIT_"):
		del os.environ[_name]

GRADLE = sorted(glob.glob(
	"/home/georgelpop/liferay/repos/liferay-portal/portal/.gradle/wrapper/dists/"
	"gradle-8.5.LIFERAY-PATCHED-1-bin/*/gradle-8.5/bin/gradle"))

FAKE_USER = "tester"

PRELUDE = r"""
. "${LFRTOOLS}/LfrCommon/lfr-term.sh" || exit 98
. "${LFRTOOLS}/LfrBuild/lfr-ant.sh" || exit 98
. "${LFRTOOLS}/LfrBuild/lfr-deploy-head.sh" || exit 98
case "${HOME}" in
"${LFR_TEST_ROOT}"/*) ;;
*) echo "UNSAFE HOME ${HOME}" >&2; exit 99 ;;
esac
"""

BUILD_STAMP = (
	"commit={commit}\nbranch=master\nrepo=x\nclean=1\nbuilt=2026-12-14 09:00:00\n")


def write(path, text=""):
	os.makedirs(os.path.dirname(path), exist_ok=True)

	with open(path, "w", encoding="utf-8") as file:
		file.write(text)


def read(path):
	with open(path, encoding="utf-8") as file:
		return file.read()


def age(path, seconds):
	moment = time.time() - seconds

	os.utime(path, (moment, moment))


class LfrDeployHeadTestCase(unittest.TestCase):

	def setUp(self):
		self.folder = tempfile.TemporaryDirectory()
		self.root = os.path.realpath(self.folder.name)
		self.home = os.path.join(self.root, "home")
		self.repo = os.path.join(self.root, "repo", "portal")
		self.bundle = os.path.join(self.root, "repo", "bundles")

		os.makedirs(self.home)

		write(
			os.path.join(self.repo, "app.server.properties"),
			"app.server.parent.dir=${project.dir}/../bundles\n")

		self.git("init", "-q", "-b", "master")
		write(os.path.join(self.repo, "modules/apps/foo/foo-impl/src/A.java"), "a\n")
		self.git("add", "-A")
		self.git("commit", "-q", "-m", "init")

		self.head = self.git("rev-parse", "HEAD")

		write(
			os.path.join(self.bundle, ".lfr-build-head"),
			BUILD_STAMP.format(commit=self.head))
		write(self.jar("com.foo.impl.jar"), "build\n")
		age(self.jar("com.foo.impl.jar"), 3600)

	def tearDown(self):
		self.folder.cleanup()

	def env(self):
		env = dict(os.environ)

		env.update({
			"HOME": self.home,
			"LFR_TEST_ROOT": self.root,
			"LFRTOOLS": LFRTOOLS,
			"USER": FAKE_USER,
			"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
			"GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
		})

		return env

	def git(self, *args):
		return subprocess.run(
			["git", "-C", self.repo, *args], capture_output=True, check=True,
			env=self.env(), text=True).stdout.strip()

	def jar(self, name):
		return os.path.join(self.bundle, "osgi", "portal", name)

	def log(self):
		path = os.path.join(self.bundle, ".lfr-deploy-head")

		return read(path) if os.path.exists(path) else ""

	def sh(self, script, cwd=None):
		return subprocess.run(
			["bash", "-c", PRELUDE + script], capture_output=True,
			cwd=cwd or self.repo, env=self.env(), text=True)

	def record(self, path, state="clean", module="modules/apps/foo/foo-impl"):
		write(
			os.path.join(self.bundle, ".lfr-deploy-head"),
			self.log() + f"{self.head} {state} 2026-12-14T10:00:00 {module} {path}\n")


class TestUndeploy(LfrDeployHeadTestCase):

	def test_restores_the_saved_jar_and_removes_its_lines(self):
		orig = os.path.join(
			self.bundle, ".lfr-deploy-orig/osgi/portal/com.foo.impl.jar")

		os.makedirs(os.path.dirname(orig))
		shutil.copy2(self.jar("com.foo.impl.jar"), orig)

		build_time = os.stat(self.jar("com.foo.impl.jar")).st_mtime

		write(self.jar("com.foo.impl.jar"), "deployed\n")
		self.record("osgi/portal/com.foo.impl.jar")
		self.record("osgi/portal/com.bar.jar", module="modules/apps/bar/bar-impl")

		result = self.sh("lfrUndeploy foo-impl")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertEqual(read(self.jar("com.foo.impl.jar")), "build\n")
		self.assertEqual(os.stat(self.jar("com.foo.impl.jar")).st_mtime, build_time)
		self.assertFalse(os.path.exists(orig))
		self.assertFalse(os.path.exists(os.path.join(self.bundle, ".lfr-deploy-orig")))
		self.assertNotIn("com.foo.impl.jar", self.log())
		self.assertIn("com.bar.jar", self.log())

	def test_deletes_a_jar_that_the_build_did_not_have(self):
		absent = os.path.join(
			self.bundle, ".lfr-deploy-orig/osgi/portal/com.new.jar.absent")

		write(absent)
		write(self.jar("com.new.jar"), "deployed\n")
		self.record("osgi/portal/com.new.jar")

		result = self.sh("lfrUndeploy com.new.jar")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertFalse(os.path.exists(self.jar("com.new.jar")))
		self.assertFalse(os.path.exists(absent))
		self.assertFalse(os.path.exists(os.path.join(self.bundle, ".lfr-deploy-head")))

	def test_uses_the_source_bundle_of_the_same_build(self):
		source = os.path.join(self.root, "source-bundles")

		write(
			os.path.join(source, ".lfr-build-head"),
			BUILD_STAMP.format(commit=self.head))
		write(os.path.join(source, "osgi/portal/com.foo.impl.jar"), "source\n")
		age(os.path.join(source, "osgi/portal/com.foo.impl.jar"), 3600)

		with open(os.path.join(self.bundle, ".lfr-build-head"), "a") as file:
			file.write(f"copied_from={source}\n")

		write(self.jar("com.foo.impl.jar"), "deployed\n")
		self.record("osgi/portal/com.foo.impl.jar")

		result = self.sh("lfrUndeploy modules/apps/foo/foo-impl")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertEqual(read(self.jar("com.foo.impl.jar")), "source\n")

	def test_refuses_when_the_source_bundle_has_a_new_build(self):
		source = os.path.join(self.root, "source-bundles")

		write(os.path.join(source, ".lfr-build-head"), BUILD_STAMP.format(commit="f" * 40))
		write(os.path.join(source, "osgi/portal/com.foo.impl.jar"), "newer\n")

		with open(os.path.join(self.bundle, ".lfr-build-head"), "a") as file:
			file.write(f"copied_from={source}\n")

		write(self.jar("com.foo.impl.jar"), "deployed\n")
		self.record("osgi/portal/com.foo.impl.jar")

		result = self.sh("lfrUndeploy foo-impl")

		self.assertEqual(result.returncode, 1)
		self.assertIn("deploy the module from the build commit", result.stderr)
		self.assertEqual(read(self.jar("com.foo.impl.jar")), "deployed\n")
		self.assertIn("com.foo.impl.jar", self.log())

	def test_dry_run_changes_nothing(self):
		write(os.path.join(self.bundle, ".lfr-deploy-orig/osgi/portal/com.foo.impl.jar"), "build\n")
		write(self.jar("com.foo.impl.jar"), "deployed\n")
		self.record("osgi/portal/com.foo.impl.jar")

		result = self.sh("lfrUndeploy -n foo-impl")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertIn("would restore osgi/portal/com.foo.impl.jar", result.stdout)
		self.assertEqual(read(self.jar("com.foo.impl.jar")), "deployed\n")
		self.assertIn("com.foo.impl.jar", self.log())

	def test_refuses_an_unknown_module(self):
		result = self.sh("lfrUndeploy nothing-here")

		self.assertEqual(result.returncode, 1)
		self.assertIn("no deploy recorded", result.stderr)

	def test_says_restart_for_a_core_jar(self):
		path = "tomcat-10.1.61/webapps/ROOT/WEB-INF/shielded-container-lib/portal-kernel.jar"

		write(os.path.join(self.bundle, ".lfr-deploy-orig", path), "build\n")
		write(os.path.join(self.bundle, path), "deployed\n")
		self.record(path)

		result = self.sh("lfrUndeploy portal-kernel.jar")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertIn("restart the bundle", result.stdout)


class TestDeployHeadAndReset(LfrDeployHeadTestCase):

	def test_shows_the_build_and_the_deploys(self):
		self.record("osgi/portal/com.foo.impl.jar", "dirty")

		result = self.sh("lfrDeployHead")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertIn(f"Build  : {self.head}", result.stdout)
		self.assertIn(f"  {self.head[:13]} dirty", result.stdout)

	def test_reset_starts_the_log_again(self):
		self.record("osgi/portal/com.foo.impl.jar")
		write(os.path.join(self.bundle, ".lfr-deploy-orig/osgi/portal/com.foo.impl.jar"))

		result = self.sh(f'_lfrDeployHeadReset "{self.bundle}"')

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertFalse(os.path.exists(os.path.join(self.bundle, ".lfr-deploy-head")))
		self.assertFalse(os.path.exists(os.path.join(self.bundle, ".lfr-deploy-orig")))

	def test_copy_excludes_the_log_and_resets_it(self):
		text = read(os.path.join(LFRTOOLS, "LfrRepos/lfr-worktree.sh"))

		self.assertIn("--exclude=/.lfr-deploy-head --exclude=/.lfr-deploy-orig/", text)
		self.assertIn('_lfrDeployHeadReset "${dst_bundle}"', text)
		self.assertIn(
			'_lfrDeployHeadReset "${bundle}"',
			read(os.path.join(LFRTOOLS, "LfrBuild/lfr-ant.sh")))


class TestCheck(LfrDeployHeadTestCase):
	"""lfrDeployHead check: the state of each module from the deploy log."""

	MODULE = "modules/apps/foo/foo-impl"

	def deploy(self, state="clean", commit=None, when=None):
		stamp = time.strftime(
			"%Y-%m-%dT%H:%M:%S", time.localtime(when or time.time()))

		write(
			os.path.join(self.bundle, ".lfr-deploy-head"),
			f"{commit or self.git('rev-parse', 'HEAD')} {state} {stamp} {self.MODULE} "
			"osgi/portal/com.foo.impl.jar\n")

	def change(self, path, text):
		write(os.path.join(self.repo, self.MODULE, path), text)
		self.git("add", "-A")
		self.git("commit", "-q", "-m", "Change " + path)

	def check(self, *modules):
		return self.sh("lfrDeployHead check " + " ".join(modules or [self.MODULE]))

	def state(self, result):
		return result.stdout.split()[0]

	def test_current_after_a_clean_deploy_of_head(self):
		self.deploy()

		result = self.check()

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertEqual("current", self.state(result))

	def test_current_after_a_new_commit_with_the_same_content(self):
		self.deploy()
		self.git("commit", "-q", "--amend", "-m", "Same content")

		self.assertEqual("current", self.state(self.check()))

	def test_current_after_a_change_of_a_test_file(self):
		self.deploy()
		self.change("src/test/java/ATest.java", "t\n")

		self.assertEqual("current", self.state(self.check()))

	def test_stale_after_a_commit_that_changes_the_module(self):
		self.deploy()
		self.change("src/A.java", "b\n")

		result = self.check()

		self.assertEqual(result.returncode, 1)
		self.assertEqual("stale", self.state(result))
		self.assertIn("changed since: modules/apps/foo/foo-impl/src/A.java", result.stdout)

	def test_local_with_a_local_change(self):
		self.deploy()
		write(os.path.join(self.repo, self.MODULE, "src/A.java"), "local\n")

		self.assertEqual("local", self.state(self.check()))

	def test_dirty_after_a_deploy_with_local_changes(self):
		self.deploy("dirty")

		self.assertEqual("dirty", self.state(self.check()))

	def test_later_when_the_jar_changed_after_the_deploy(self):
		self.deploy(when=time.time() - 600)
		age(self.jar("com.foo.impl.jar"), 0)

		self.assertEqual("later", self.state(self.check()))

	def test_none_with_no_deploy(self):
		result = self.check()

		self.assertEqual(result.returncode, 1)
		self.assertEqual("none", self.state(result))

	def test_lists_the_changed_modules_by_default(self):
		module = os.path.join(self.repo, self.MODULE)

		write(os.path.join(module, "bnd.bnd"), "Bundle-SymbolicName: com.foo.impl\n")
		write(os.path.join(module, "build.gradle"))
		write(os.path.join(module, ".lfrbuild-portal"))
		self.git("add", "-A")
		self.git("commit", "-q", "-m", "Module")
		self.deploy()

		result = self.sh(
			'. "${LFRTOOLS}/LfrRepos/lfr-worktree.sh" || exit 98\nlfrDeployHead check')

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertEqual(f"current  {self.MODULE}  deployed at", result.stdout[:len(self.MODULE) + 22])

	def test_shows_a_spinner_for_each_step_on_a_terminal(self):
		module = os.path.join(self.repo, self.MODULE)

		write(os.path.join(module, "bnd.bnd"), "Bundle-SymbolicName: com.foo.impl\n")
		write(os.path.join(module, "build.gradle"))
		write(os.path.join(module, ".lfrbuild-portal"))
		self.git("add", "-A")
		self.git("commit", "-q", "-m", "Module")
		self.deploy()

		# Each step waits 1 second, so that the spinner shows its label.
		script = PRELUDE + r"""
. "${LFRTOOLS}/LfrRepos/lfr-worktree.sh" || exit 98
eval "$(declare -f _lfrWorktreeFileModule | sed '1s/.*/_lfrTestFileModule ()/')"
eval "$(declare -f _lfrDeployHeadState | sed '1s/.*/_lfrTestState ()/')"
_lfrWorktreeFileModule() { sleep 1; _lfrTestFileModule "$@"; }
_lfrDeployHeadState() { sleep 1; _lfrTestState "$@"; }
lfrDeployHead check
echo "rc=$?"
"""

		pid, fd = pty.fork()

		if pid == 0:
			os.chdir(self.repo)
			os.execve("/bin/bash", ["bash", "-c", script], self.env())

		output = b""

		while True:
			try:
				chunk = os.read(fd, 65536)
			except OSError:
				break

			if not chunk:
				break

			output += chunk

		os.waitpid(pid, 0)
		os.close(fd)

		text = output.decode(errors="replace")

		self.assertIn(
			"Find the modules that the tree changes since the build "
			f"{self.head[:13]}", text)
		self.assertIn("Check the deploy of 1 module(s)", text)
		self.assertIn(f"current  {self.MODULE}  deployed at", text)
		self.assertIn("rc=0", text)

	def test_says_when_no_module_changed(self):
		result = self.sh(
			'. "${LFRTOOLS}/LfrRepos/lfr-worktree.sh" || exit 98\nlfrDeployHead check')

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertIn("No module changed since the build", result.stdout)


class TestAntHook(LfrDeployHeadTestCase):

	BUILD_XML = """<project name="portal-kernel" default="deploy">
	<property name="deploy.dir" value="{deploy_dir}" />
	<property name="jar.file" value="portal-kernel" />
	<target name="deploy">
		<copy file="portal-kernel.jar" overwrite="true" todir="${{deploy.dir}}" />
	</target>
</project>
"""

	def setUp(self):
		super().setUp()

		if not shutil.which("ant") or not shutil.which("javac"):
			self.skipTest("ant or javac is not on the PATH")

		self.lib = os.path.join(
			self.bundle, "tomcat-10.1.61/webapps/ROOT/WEB-INF/shielded-container-lib")
		self.kernel = os.path.join(self.repo, "portal-kernel")

		write(os.path.join(self.lib, "portal-kernel.jar"), "build\n")
		write(
			os.path.join(self.kernel, "build.xml"),
			self.BUILD_XML.format(deploy_dir=self.lib))
		write(os.path.join(self.kernel, "portal-kernel.jar"), "new 1\n")
		self.git("add", "-A")
		self.git("commit", "-q", "-m", "kernel")

		self.head = self.git("rev-parse", "HEAD")

		result = self.sh("_lfrDeployHeadInstallAnt")

		self.assertEqual(result.returncode, 0, result.stderr)

	def ant(self):
		return subprocess.run(
			["ant", "-q", "deploy"], capture_output=True, cwd=self.kernel,
			env=self.env(), text=True)

	def test_install_adds_one_antrc_line(self):
		self.sh("_lfrDeployHeadInstallAnt")

		self.assertEqual(read(os.path.join(self.home, ".antrc")).count("# lfrTools: lfr-deploy-head"), 1)
		self.assertTrue(os.path.exists(os.path.join(self.home, ".ant/lib/lfr-deploy-head.jar")))

	def test_saves_the_build_jar_and_records_the_deploy(self):
		result = self.ant()

		self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

		path = "tomcat-10.1.61/webapps/ROOT/WEB-INF/shielded-container-lib/portal-kernel.jar"

		self.assertEqual(read(os.path.join(self.bundle, path)), "new 1\n")
		self.assertEqual(
			read(os.path.join(self.bundle, ".lfr-deploy-orig", path)), "build\n")

		fields = self.log().split()

		self.assertEqual(fields[0], self.head)
		self.assertEqual(fields[1], "clean")
		self.assertEqual(fields[3], "portal-kernel")
		self.assertEqual(fields[4], path)

		write(os.path.join(self.kernel, "portal-kernel.jar"), "new 2\n")

		self.assertEqual(self.ant().returncode, 0)
		self.assertEqual(
			read(os.path.join(self.bundle, ".lfr-deploy-orig", path)), "build\n")
		self.assertEqual(len(self.log().splitlines()), 2)
		self.assertEqual(self.log().splitlines()[1].split()[1], "dirty")

		result = self.sh("lfrUndeploy portal-kernel")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertEqual(read(os.path.join(self.bundle, path)), "build\n")

	def test_skips_a_bundle_with_no_stamp(self):
		os.remove(os.path.join(self.bundle, ".lfr-build-head"))

		self.assertEqual(self.ant().returncode, 0)
		self.assertEqual(self.log(), "")
		self.assertFalse(os.path.exists(os.path.join(self.bundle, ".lfr-deploy-orig")))


@unittest.skipUnless(GRADLE, "the Gradle of the Liferay wrapper is not on this machine")
class TestGradleHook(LfrDeployHeadTestCase):

	BUILD_GRADLE = """
ext.liferay = [deployedFileNameClosure: {{ jar -> jar.ext.deployName }}]

task jar {{
	ext.deployName = '{name}'
}}

task deploy(type: Copy) {{
	from 'build/libs'
	into '{dest}'
}}
"""

	def setUp(self):
		super().setUp()

		self.module = os.path.join(self.repo, "modules/apps/foo/foo-impl")

		write(os.path.join(self.module, "settings.gradle"), "")
		write(os.path.join(self.module, "build/libs/com.foo.impl.jar"), "new\n")
		write(os.path.join(self.module, "build/libs/com.foo.new.jar"), "new\n")
		write(os.path.join(self.repo, ".gitignore"), "build/\n.gradle/\n")
		self.write_build("com.foo.impl.jar")
		self.git("add", "-A")
		self.git("commit", "-q", "-m", "module")

		self.head = self.git("rev-parse", "HEAD")

		result = self.sh(f'_lfrDeployHeadInstall "{self.repo}"')

		self.assertTrue(
			os.path.exists(os.path.join(self.repo, ".gradle/init.d/lfr-deploy-head.gradle")),
			result.stderr)

	def write_build(self, name):
		write(
			os.path.join(self.module, "build.gradle"),
			self.BUILD_GRADLE.format(
				dest=os.path.join(self.bundle, "osgi", "portal"), name=name))

	def gradle(self):
		env = self.env()

		env["GRADLE_USER_HOME"] = os.path.join(self.root, "gradle-home")

		return subprocess.run(
			[GRADLE[0], "--no-daemon", "--offline", "-q", "--init-script",
			 os.path.join(self.repo, ".gradle/init.d/lfr-deploy-head.gradle"),
			 "deploy"],
			capture_output=True, cwd=self.module, env=env, text=True, timeout=300)

	def test_saves_the_build_jar_and_records_each_changed_jar(self):
		result = self.gradle()

		self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
		self.assertEqual(read(self.jar("com.foo.impl.jar")), "new\n")
		self.assertEqual(
			read(os.path.join(
				self.bundle, ".lfr-deploy-orig/osgi/portal/com.foo.impl.jar")),
			"build\n")

		lines = sorted(self.log().splitlines())

		self.assertEqual(len(lines), 2)
		self.assertEqual(
			lines[0].split()[:2] + lines[0].split()[3:],
			[self.head, "clean", "modules/apps/foo/foo-impl",
			 "osgi/portal/com.foo.impl.jar"])
		self.assertTrue(lines[1].endswith(" osgi/portal/com.foo.new.jar"))

		result = self.sh("lfrUndeploy -n foo-impl")

		self.assertIn("would restore osgi/portal/com.foo.impl.jar", result.stdout)

	def test_records_an_absent_jar_and_undeploy_deletes_it(self):
		os.remove(os.path.join(self.module, "build/libs/com.foo.impl.jar"))
		self.write_build("com.foo.new.jar")
		self.git("commit", "-q", "-am", "name")

		result = self.gradle()

		self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
		self.assertTrue(os.path.exists(os.path.join(
			self.bundle, ".lfr-deploy-orig/osgi/portal/com.foo.new.jar.absent")))

		result = self.sh("lfrUndeploy com.foo.new.jar")

		self.assertEqual(result.returncode, 0, result.stderr)
		self.assertFalse(os.path.exists(self.jar("com.foo.new.jar")))
		self.assertEqual(read(self.jar("com.foo.impl.jar")), "build\n")


if __name__ == "__main__":
	unittest.main(verbosity=2)
