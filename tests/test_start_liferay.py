#!/usr/bin/env python3
"""Tests of the memory check and the heap dump folder of LfrBundles/start-liferay.sh.

Each test runs the launcher on a fake bundle in a temporary folder, with a fake
/proc/meminfo (_LFR_MEMINFO). The fake bundle has no server.xml, so a launch that
passes the memory check stops at the Tomcat layout check, before it writes a file.
No test starts a JVM. The launcher needs a PTY, so each test runs it in `script`.

The tests prove that:

- the launcher refuses a start when less RAM than MIN_AVAILABLE_MEM_GB is
  available, prints the free RAM and swap, and changes nothing,
- --skip-memory-check skips the refusal,
- a start with enough RAM passes the check, and makes the heap dump folder,
- the check reads a decimal limit correctly in a locale with a decimal comma.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_start_liferay.py
"""

import os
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

	def test_decimal_limit_in_a_decimal_comma_locale(self):
		self.write_meminfo(int(8.4 * 1048576))

		result = self.launch(LC_ALL="es_ES.UTF-8", MIN_AVAILABLE_MEM_GB="8.5")

		self.assertIn(
			"Not started: only 8.4 GB of RAM is available, and a start needs 8.5 GB.",
			result.stdout)


if __name__ == "__main__":
	unittest.main()
