#!/usr/bin/env python3
"""Tests of the memory check and the heap dump folder of LfrBundles/start-liferay.sh.

Each test runs the launcher on a fake bundle in a temporary folder, with a fake
/proc/meminfo (_LFR_MEMINFO). Most fake bundles have no server.xml, so a launch
that passes the memory check stops at the Tomcat layout check, before it writes a
file. One test adds a server.xml and a catalina.sh stub, so the launch goes to its
end. No test starts a JVM. The launcher needs a PTY, so each test runs it in
`script`.

The tests prove that:

- the launcher refuses a start when less RAM than MIN_AVAILABLE_MEM_GB is
  available, prints the free RAM and swap, and changes nothing,
- --skip-memory-check skips the refusal,
- a start with enough RAM passes the check, and makes the heap dump folder,
- a full start prints the Memory line, and gives catalina.sh the dump folder
  after an old relative HeapDumpPath, so the folder wins,
- a full start raises a smaller -Xmx of setenv.sh to HEAP_MAX_MB, keeps a
  larger one, and gives catalina.sh the heap if setenv.sh has no -Xmx,
- a refusal lists each running bundle with its PID, size, uptime, ticket,
  build or test run, and path,
- a full start writes the Elasticsearch config of the version of the impl jar,
  and removes the configs of the other versions,
- a process that exits between pgrep and the read of its cmdline does not stop
  the launcher without a message, in the check of a running bundle and in the
  list of a refusal,
- the check reads a decimal limit correctly in a locale with a decimal comma.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_start_liferay.py
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or "/media/georgelpop/Data/liferay/repos/lfrTools")
LAUNCHER = os.path.join(LFRTOOLS, "LfrBundles", "start-liferay.sh")


@unittest.skipUnless(shutil.which("script"), "the launcher needs script for a PTY")
class StartLiferayMemoryTest(unittest.TestCase):

	def setUp(self):
		self.root = tempfile.TemporaryDirectory()
		self.bundle = os.path.join(self.root.name, "bundle")
		self.dumps = os.path.join(self.root.name, "dumps")
		self.meminfo = os.path.join(self.root.name, "meminfo")

		os.makedirs(os.path.join(self.bundle, "tomcat-10.1.61", "bin"))

	def tearDown(self):
		self.root.cleanup()

	def write_meminfo(self, available_kb, swap_free_kb=2097152):
		with open(self.meminfo, "w", encoding="utf-8") as file:
			file.write(
				"MemTotal:       79718756 kB\n"
				"MemAvailable:   %d kB\n"
				"SwapTotal:      4194304 kB\n"
				"SwapFree:       %d kB\n" % (available_kb, swap_free_kb))

	def launch(self, *flags, **extra_env):
		env = dict(
			os.environ, _LFR_MEMINFO=self.meminfo, HEAP_DUMP_DIR=self.dumps,
			**extra_env)

		env.pop("MIN_AVAILABLE_MEM_GB", None)
		env.update(extra_env)

		command = " ".join([LAUNCHER, "-nc", *flags, self.bundle])

		return subprocess.run(
			["script", "-qfec", command, "/dev/null"], capture_output=True,
			cwd=self.root.name, env=env, text=True, timeout=60)

	def test_low_memory_refuses_the_start(self):
		self.write_meminfo(4 * 1048576)

		result = self.launch()

		self.assertNotEqual(result.returncode, 0)
		self.assertIn(
			"Not started: only 4.0 GB of RAM is available, and a start needs 8 GB.",
			result.stdout)
		self.assertIn("Swap: 2.0 GB free of 4.0 GB.", result.stdout)
		self.assertIn("Nothing was changed.", result.stdout)
		self.assertFalse(os.path.exists(self.dumps))

	def test_skip_memory_check_passes_the_check(self):
		self.write_meminfo(4 * 1048576)

		result = self.launch("--skip-memory-check")

		self.assertNotIn("Not started", result.stdout)
		self.assertIn("Tomcat layout looks wrong", result.stdout)
		self.assertTrue(os.path.isdir(self.dumps))

	def test_enough_memory_passes_the_check(self):
		self.write_meminfo(40 * 1048576)

		result = self.launch()

		self.assertNotIn("Not started", result.stdout)
		self.assertIn("Tomcat layout looks wrong", result.stdout)
		self.assertTrue(os.path.isdir(self.dumps))

	def launch_with_an_exited_process(self):
		"""Launch with a pgrep stub that prints a PID with no /proc folder, as
		for a process that exits between pgrep and the read of its cmdline."""
		bin_dir = os.path.join(self.root.name, "bin")

		os.makedirs(bin_dir)

		pgrep = os.path.join(bin_dir, "pgrep")

		with open(pgrep, "w", encoding="utf-8") as file:
			file.write("#!/bin/sh\necho 999999999\n")

		os.chmod(pgrep, 0o755)

		return self.launch(PATH=bin_dir + os.pathsep + os.environ["PATH"])

	def test_exited_process_passes_the_check_of_a_running_bundle(self):
		self.write_meminfo(40 * 1048576)

		result = self.launch_with_an_exited_process()

		self.assertNotIn("No such file or directory", result.stdout)
		self.assertIn("Tomcat layout looks wrong", result.stdout)

	def test_exited_process_is_not_in_the_refusal(self):
		self.write_meminfo(4 * 1048576)

		result = self.launch_with_an_exited_process()

		self.assertNotIn("No such file or directory", result.stdout)
		self.assertIn("Not started", result.stdout)
		self.assertIn("none: other processes use the memory", result.stdout)

	def make_tomcat(self):
		"""A server.xml and a catalina.sh stub that prints its CATALINA_OPTS, so
		that a launch goes to its end and starts no JVM."""
		tomcat = os.path.join(self.bundle, "tomcat-10.1.61")

		os.makedirs(os.path.join(tomcat, "conf"))

		with open(os.path.join(tomcat, "conf", "server.xml"), "w", encoding="utf-8") as file:
			file.write(
				'<?xml version="1.0" encoding="UTF-8"?>\n'
				'<Server port="8005" shutdown="SHUTDOWN">\n'
				'\t<Service name="Catalina">\n'
				'\t\t<Connector port="8080" protocol="HTTP/1.1" redirectPort="8443" />\n'
				'\t\t<Engine name="Catalina" defaultHost="localhost" />\n'
				'\t</Service>\n'
				'</Server>\n')

		catalina = os.path.join(tomcat, "bin", "catalina.sh")

		with open(catalina, "w", encoding="utf-8") as file:
			file.write('#!/bin/sh\necho "STUB CATALINA_OPTS=$CATALINA_OPTS"\n')

		os.chmod(catalina, 0o755)

	def test_start_gives_the_dump_folder_and_the_memory_line(self):
		self.make_tomcat()
		self.write_meminfo(40 * 1048576, 3 * 1048576)

		result = self.launch(CATALINA_OPTS="-XX:HeapDumpPath=heapdump.hprof")

		# The status bar of the launcher puts escape codes before the line.
		opts = re.findall(r"STUB CATALINA_OPTS=([^\r\n]*)", result.stdout)

		self.assertEqual(len(opts), 1, result.stdout)

		dump_paths = [
			flag.split("=", 1)[1] for flag in opts[0].split()
			if flag.startswith("-XX:HeapDumpPath=")]

		# The JVM takes the last flag, so the folder must come after the old
		# relative path.
		self.assertEqual(dump_paths, ["heapdump.hprof", self.dumps + "/"])
		self.assertIn("-XX:+HeapDumpOnOutOfMemoryError", opts[0])
		self.assertIn(
			"Memory         : 40.0 GB RAM and 3.0 GB swap free before this start",
			result.stdout)
		self.assertIn("Heap dumps     : " + self.dumps, result.stdout)
		self.assertTrue(os.path.isdir(self.dumps))

	def write_setenv(self, content):
		setenv = os.path.join(self.bundle, "tomcat-10.1.61", "bin", "setenv.sh")

		with open(setenv, "w", encoding="utf-8") as file:
			file.write(content)

		return setenv

	def test_start_raises_a_smaller_heap_of_setenv(self):
		self.make_tomcat()
		self.write_meminfo(40 * 1048576)

		setenv = self.write_setenv(
			'CATALINA_OPTS="$CATALINA_OPTS -Xms2560m -Xmx2560m -XX:NewSize=1536m"\n')

		result = self.launch(HEAP_MAX_MB="6144")

		with open(setenv, encoding="utf-8") as file:
			self.assertEqual(
				'CATALINA_OPTS="$CATALINA_OPTS -Xms2560m -Xmx6144m -XX:NewSize=1536m"\n',
				file.read())

		self.assertIn(
			"Heap           : 6144 MB (raised in setenv.sh from 2560m)",
			result.stdout)

	def test_start_keeps_a_larger_heap_of_setenv(self):
		self.make_tomcat()
		self.write_meminfo(40 * 1048576)

		setenv = self.write_setenv('CATALINA_OPTS="$CATALINA_OPTS -Xmx8g"\n')

		result = self.launch(HEAP_MAX_MB="6144")

		with open(setenv, encoding="utf-8") as file:
			self.assertEqual('CATALINA_OPTS="$CATALINA_OPTS -Xmx8g"\n', file.read())

		self.assertIn("Heap           : 8192 MB (from setenv.sh)", result.stdout)

	def test_start_without_setenv_gives_the_heap(self):
		self.make_tomcat()
		self.write_meminfo(40 * 1048576)

		result = self.launch(HEAP_MAX_MB="6144")

		opts = re.findall(r"STUB CATALINA_OPTS=([^\r\n]*)", result.stdout)

		self.assertEqual(len(opts), 1, result.stdout)
		self.assertTrue(opts[0].endswith(" -Xmx6144m"), opts[0])
		self.assertIn("Heap           : 6144 MB", result.stdout)

	def elastic_configs(self, jar_versions, old_versions=()):
		"""Start a bundle with the impl jars of <jar_versions> and the configs of
		<old_versions>, and give the versions of the configs after the start."""
		self.make_tomcat()
		self.write_meminfo(40 * 1048576)

		configs = os.path.join(self.bundle, "osgi", "configs")
		name = "com.liferay.portal.search.elasticsearch%s.configuration.ElasticsearchConfiguration.config"
		portal = os.path.join(self.bundle, "osgi", "portal")

		os.makedirs(configs)
		os.makedirs(portal)

		for version in jar_versions:
			open(
				os.path.join(
					portal,
					"com.liferay.portal.search.elasticsearch%s.impl.jar" % version),
				"w", encoding="utf-8").close()

		for version in old_versions:
			open(os.path.join(configs, name % version), "w", encoding="utf-8").close()

		result = self.launch()

		self.assertIn("STUB CATALINA_OPTS", result.stdout)

		versions = [
			version for version in ("7", "8", "9")
			if os.path.exists(os.path.join(configs, name % version))]

		for version in versions:
			with open(os.path.join(configs, name % version), encoding="utf-8") as file:
				self.assertIn('sidecarHttpPort="AUTO"', file.read())

		return versions

	def test_start_writes_the_config_of_elasticsearch_9(self):
		self.assertEqual(["9"], self.elastic_configs(["9"], ["7", "8"]))

	def test_start_writes_the_config_of_elasticsearch_8(self):
		self.assertEqual(["8"], self.elastic_configs(["8"], ["7"]))

	def test_start_writes_the_config_of_elasticsearch_7(self):
		self.assertEqual(["7"], self.elastic_configs(["7"]))

	def test_start_without_an_elasticsearch_jar_writes_the_config_of_8(self):
		self.assertEqual(["8"], self.elastic_configs([]))

	def start_fake_bundle(self, worktree):
		"""Start a process with a -Dcatalina.base argument, as a running Tomcat
		has, in the bundles folder of <worktree>."""
		bundles = os.path.join(self.root.name, worktree, "bundles")

		process = subprocess.Popen([
			sys.executable, "-c", "import time; time.sleep(60)",
			"-Dcatalina.base=" + os.path.join(bundles, "tomcat-10.1.61")])

		self.addCleanup(process.wait)
		self.addCleanup(process.kill)

		return process, bundles

	def test_refusal_lists_the_bundles_that_run(self):
		self.write_meminfo(4 * 1048576)

		process, bundles = self.start_fake_bundle("liferay-portal-LPD-123-fix")

		result = self.launch()

		self.assertIn("The bundles that run now:", result.stdout)
		self.assertRegex(
			result.stdout,
			r"  PID %d, [0-9]+\.[0-9] GB, up [0-9:]+, LPD-123, no build or test: "
			r"%s\r?\n" % (process.pid, re.escape(bundles)))

	def test_refusal_names_a_bundle_without_ticket(self):
		self.write_meminfo(4 * 1048576)

		process, bundles = self.start_fake_bundle("other-worktree")

		result = self.launch()

		self.assertIn(
			"PID %d" % process.pid, result.stdout)
		self.assertRegex(
			result.stdout,
			r"PID %d, [^\n]*, no ticket, no build or test: " % process.pid)

	def test_refusal_names_the_test_run_of_a_bundle(self):
		self.write_meminfo(4 * 1048576)

		process, bundles = self.start_fake_bundle("liferay-portal-LPD-123-fix")

		module = os.path.join(os.path.dirname(bundles), "portal", "modules", "a")

		os.makedirs(module)

		# A process in the worktree that looks like a gradlew test run.
		run = subprocess.Popen(
			[sys.executable, "-c", "import time; time.sleep(60)",
			 "org.gradle.wrapper.GradleWrapperMain", "testIntegration"],
			cwd=module)

		self.addCleanup(run.wait)
		self.addCleanup(run.kill)

		result = self.launch()

		self.assertRegex(
			result.stdout, r"PID %d, [^\n]*, LPD-123, busy, gradlew: " % process.pid)

	def test_refusal_without_bundles_names_other_processes(self):
		self.write_meminfo(4 * 1048576)

		result = self.launch()

		if "  PID " not in result.stdout:
			self.assertIn("none: other processes use the memory", result.stdout)

	def test_decimal_limit_in_a_decimal_comma_locale(self):
		self.write_meminfo(int(8.4 * 1048576))

		result = self.launch(LC_ALL="es_ES.UTF-8", MIN_AVAILABLE_MEM_GB="8.5")

		self.assertIn(
			"Not started: only 8.4 GB of RAM is available, and a start needs 8.5 GB.",
			result.stdout)


if __name__ == "__main__":
	unittest.main()
