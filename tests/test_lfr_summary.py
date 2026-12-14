#!/usr/bin/env python3
"""Tests of LfrSummary/lfr-summary.sh, on fake data only.

lfrSummary calls the hook script ~/.claude/hooks/auto-summary.py. Each test
copies the real hook script into a fake HOME, writes fake summaries and
transcripts, and puts a fake claude first on PATH. The fake claude writes its
arguments and its folder to a log, so no real session starts.

The tests of the hook script itself are in
~/.claude/hooks/tests/test_auto_summary.py.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_summary.py
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or
	"/media/georgelpop/Data/liferay/repos/lfrTools")

HOOK = os.path.expanduser("~/.claude/hooks/auto-summary.py")

FAKE_CLAUDE = """#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_LOG"], "w") as log:
	json.dump({"argv": sys.argv[1:], "cwd": os.getcwd()}, log)
"""


def write(path, text):
	os.makedirs(os.path.dirname(path), exist_ok=True)

	with open(path, "w", encoding="utf-8") as file:
		file.write(text)


@unittest.skipUnless(os.path.isfile(HOOK), "the hook script is not there")
class LfrSummaryTest(unittest.TestCase):

	def setUp(self):
		self.home = tempfile.TemporaryDirectory()
		self.log = os.path.join(self.home.name, "claude.json")
		self.work = os.path.join(self.home.name, "work")

		os.makedirs(self.work)

		hooks = os.path.join(self.home.name, ".claude", "hooks")

		os.makedirs(hooks)
		shutil.copy(HOOK, hooks)

		claude = os.path.join(self.home.name, "bin", "claude")

		write(claude, FAKE_CLAUDE)
		os.chmod(claude, 0o755)

		self.summary(
			"2026-12-13-0900-aaaaaaaa.md", "**Goal:** Old work\n", "aaaaaaaa-1",
			"/nowhere")
		self.summary(
			"2026-12-14-1039-bbbbbbbb.md", "**Goal:** New work\n", "bbbbbbbb-2",
			self.work)

		write(
			os.path.join(
				self.home.name, ".claude", "state", "session-title-bbbbbbbb-2"),
			"LPD-2 new: check\n")

	def tearDown(self):
		self.home.cleanup()

	def summary(self, name, text, session_id, cwd):
		write(
			os.path.join(self.home.name, ".cache", "claude-auto-summary", name),
			text)
		write(
			os.path.join(
				self.home.name, ".claude", "projects", "p",
				session_id + ".jsonl"),
			json.dumps({"cwd": cwd}) + "\n")

	def run_command(self, args, stdin=""):
		env = dict(
			os.environ,
			FAKE_LOG=self.log,
			HOME=self.home.name,
			PATH=os.path.join(self.home.name, "bin") + os.pathsep +
			os.environ["PATH"])

		return subprocess.run(
			[
				"bash", "-c",
				'source "{}/LfrSummary/lfr-summary.sh" && cd / && lfrSummary "$@"'
				' && pwd'.format(LFRTOOLS),
				"lfrSummary"] + args,
			capture_output=True, env=env, input=stdin, text=True)

	def claude_call(self):
		with open(self.log) as log:
			return json.load(log)

	def test_the_list_shows_the_newest_first(self):
		lines = self.run_command(["-l"]).stdout.splitlines()

		self.assertEqual("  1  2026-12-14 10:39  LPD-2 new: check", lines[0])
		self.assertEqual("     New work", lines[1])
		self.assertEqual("  2  2026-12-13 09:00  nowhere", lines[2])

	def test_the_list_takes_a_count(self):
		# The last line is the pwd of the test wrapper.
		self.assertEqual(3, len(self.run_command(["-l", "1"]).stdout.splitlines()))

	def test_a_pick_starts_claude_with_the_summary_in_the_session_folder(self):
		result = self.run_command([], stdin="1\n")

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(["**Goal:** New work\n"], self.claude_call()["argv"])
		self.assertEqual(
			os.path.realpath(self.work),
			os.path.realpath(self.claude_call()["cwd"]))

		# The shell stays in its own folder.
		self.assertEqual("/", result.stdout.splitlines()[-1])

	def test_a_number_skips_the_list(self):
		result = self.run_command(["2"])

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertNotIn("New work", result.stdout)
		self.assertEqual(["**Goal:** Old work\n"], self.claude_call()["argv"])

	def test_an_empty_pick_cancels(self):
		result = self.run_command([], stdin="\n")

		self.assertEqual(0, result.returncode)
		self.assertFalse(os.path.exists(self.log))

	def test_an_unknown_number_fails(self):
		result = self.run_command(["9"])

		self.assertNotEqual(0, result.returncode)
		self.assertIn("No summary 9", result.stderr)
		self.assertFalse(os.path.exists(self.log))


if __name__ == "__main__":
	unittest.main()
