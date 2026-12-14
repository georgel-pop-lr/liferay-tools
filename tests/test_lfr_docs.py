#!/usr/bin/env python3
"""Checks that the docs of lfrTools name each command.

The lfrTools docs are the only description of the commands. Claude reads them
too, so a command that the docs do not name is not known to Claude. Before
2026-12-14, Claude had its own copy of the table, and the top README missed 4
commands (lfrAntAllNeeded, lfrAntAllPrecheck, lfrGitMerged, lfrPullsBump).

- Each command must be in the "lfrTools" help and in the top README.md.
- A command is each "lfrXxx()" function in a */lfr-*.sh file, except an alias:
  a function whose body only calls another lfr function ("lfrRepo() {
  lfrRepos "$@"; }"). An alias does not need its own row.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_docs.py
"""

import glob
import os
import re
import subprocess
import sys
import unittest

sys.dont_write_bytecode = True

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or
	"/media/georgelpop/Data/liferay/repos/lfrTools")

FUNCTION = re.compile(r"^(lfr[A-Z]\w*)\(\)\s*\{(.*)$", re.MULTILINE)

ALIAS_BODY = re.compile(r'^\s*lfr\w+ "\$@";?\s*\}\s*$')


def commands():
	"""Returns the names of the commands, without the aliases."""

	names = set()

	for path in glob.glob(os.path.join(LFRTOOLS, "*", "lfr-*.sh")):
		with open(path, encoding="utf-8") as script:
			for name, rest in FUNCTION.findall(script.read()):
				if not ALIAS_BODY.match(rest):
					names.add(name)

	return sorted(names)


class LfrDocsTest(unittest.TestCase):

	def test_the_commands_are_found(self):
		names = commands()

		self.assertIn("lfrWorktree", names)
		self.assertIn("lfrSummary", names)
		self.assertNotIn("lfrRepo", names)

	def test_the_help_names_each_command(self):
		help_text = subprocess.run(
			[
				"bash", "-c",
				'source "{}/lfrTools.sh" >/dev/null && lfrTools'.format(LFRTOOLS)],
			capture_output=True, text=True).stdout

		missing = [
			name for name in commands()
			if not re.search(r"\b{}\b".format(name), help_text)]

		self.assertEqual([], missing, "Add these commands to the lfrTools help")

	def test_the_readme_names_each_command(self):
		with open(os.path.join(LFRTOOLS, "README.md"), encoding="utf-8") as readme:
			text = readme.read()

		missing = [
			name for name in commands() if "`{}`".format(name) not in text]

		self.assertEqual([], missing, "Add these commands to README.md")


if __name__ == "__main__":
	unittest.main()
