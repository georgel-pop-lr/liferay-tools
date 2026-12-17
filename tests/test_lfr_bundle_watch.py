#!/usr/bin/env python3
"""Tests of the HTTP check of `lfrBundles watch` (LfrBundles/lfr-bundle.sh).

Each test sources the script, replaces the bundle lookup functions with a fake
bundle in a temporary folder, and uses a `sleep` process as the JVM. A fake
`curl` in PATH records each URL and gives the HTTP codes of the test.

The tests prove that:

- the check asks for /robots.txt and never for /, because a home page that
  fails to render logs an ERROR on each check,
- two checks in a row that are not 200 print one WARN line,
- a 200 after the WARN prints one OK line.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_bundle_watch.py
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

FAKE_CURL = r"""#!/bin/bash
echo "$*" >> "${LFR_TEST_ROOT}/curl.log"
n=$(wc -l < "${LFR_TEST_ROOT}/curl.log")
code=$(sed -n "${n}p" "${LFR_TEST_ROOT}/codes")
printf '%s' "${code:-200}"
"""

SCRIPT = r"""
. "${LFRTOOLS}/LfrBundles/lfr-bundle.sh" || exit 98
_lfrBundleResolve() { echo "${LFR_TEST_ROOT}/bundle"; }
_lfrBundleHome() { echo "${1}"; }
_lfrBundlePidForDir() { echo "${LFR_TEST_PID}"; }
_lfrBundleWatch fake --interval 0.2
"""


class LfrBundleWatchTest(unittest.TestCase):

	def setUp(self):
		self.root = tempfile.mkdtemp(prefix="lfr-bundle-watch-")

		bundle = os.path.join(self.root, "bundle")

		os.makedirs(os.path.join(bundle, "logs"))

		with open(os.path.join(bundle, "portal-ext.properties"), "w") as f:
			f.write("portal.instance.inet.socket.address=localhost:8123\n")

		bin_dir = os.path.join(self.root, "bin")

		os.makedirs(bin_dir)

		curl = os.path.join(bin_dir, "curl")

		with open(curl, "w") as f:
			f.write(FAKE_CURL)

		os.chmod(curl, 0o755)

		self.jvm = subprocess.Popen(["sleep", "60"])

		self.env = dict(
			os.environ,
			LFR_TEST_PID=str(self.jvm.pid),
			LFR_TEST_ROOT=self.root,
			LFRTOOLS=LFRTOOLS,
			PATH=bin_dir + os.pathsep + os.environ["PATH"])

	def tearDown(self):
		self.jvm.kill()
		self.jvm.wait()

		shutil.rmtree(self.root)

	def _watch(self, codes):
		with open(os.path.join(self.root, "codes"), "w") as f:
			f.write("\n".join(codes) + "\n")

		try:
			subprocess.run(
				["bash", "-c", SCRIPT], capture_output=True, env=self.env,
				text=True, timeout=0.2 * len(codes) + 0.1)
		except subprocess.TimeoutExpired as e:
			output = e.stdout or ""

			if isinstance(output, bytes):
				output = output.decode()

			return output

		self.fail("the watch stopped by itself")

	def _urls(self):
		with open(os.path.join(self.root, "curl.log")) as f:
			return [line.split()[-1] for line in f.read().splitlines()]

	def test_check_asks_for_robots_txt(self):
		self._watch(["200", "200", "200"])

		urls = self._urls()

		self.assertTrue(urls)
		self.assertEqual(
			{"http://localhost:8123/robots.txt"}, set(urls))

	def test_two_bad_checks_warn_once_and_200_says_ok(self):
		output = self._watch(["503", "503", "503", "200", "200"])

		self.assertEqual(
			1, output.count("lfrBundles watch: WARN, HTTP 503 on port 8123"),
			output)
		self.assertEqual(
			1, output.count("lfrBundles watch: OK, HTTP 200 again"), output)


if __name__ == "__main__":
	unittest.main()
