#!/usr/bin/env python3
"""Logic tests of LfrPulls/table.py, on fake data only.

table.py builds each table of lfrPulls and lfrPullsTriage. A logic bug moves a
column, cuts a cell, or puts a line between the rows. The tests prove:

- the box: "| " at the start, " | " between the columns, " |" at the end, and
  one rule of "|---|" under the header. No rule is between the rows, and no
  rule is above the header or under the last row.
- the column widths: the widest cell or the header sets the width. A short row
  gets empty cells. A wide (East Asian) character uses two cells. A combining
  mark uses no cell.
- the alignment: a column with only numbers aligns to the right. One text cell
  or an empty cell makes the column align to the left.
- the main() pipe: tab-separated lines on stdin, the first line is the header,
  blank lines are skipped, and empty input prints nothing.
- --marked: the first field is the row marker. It stays in front of the line,
  the header gets "H", and the rule gets "R".
- the shell pipe of lfr-pulls.sh: _lfrPullsTable marked | _lfrPullsPaint. The
  paint colours the rows "A" and ".", and leaves the header and the rule plain.
  table.py has no truncation and no colour of its own: the colour is in
  _lfrPullsPaint.

The shell test sources lfr-pulls.sh in "bash -c" with a fake HOME and stubs
first on PATH. The source only sets variables. No test calls gh or the network.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_table.py
"""

import contextlib
import importlib.util
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True

for _name in list(os.environ):
	if _name.startswith("GIT_"):
		del os.environ[_name]

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or
	"/media/georgelpop/Data/liferay/repos/lfrTools")
TABLE_PY = os.path.join(LFRTOOLS, "LfrPulls", "table.py")
LFR_PULLS_SH = os.path.join(LFRTOOLS, "LfrPulls", "lfr-pulls.sh")

STUBS = ("curl", "gh", "git", "jira", "notify-send", "xdg-open")


def load():
	spec = importlib.util.spec_from_file_location("lfr_pulls_table", TABLE_PY)
	module = importlib.util.module_from_spec(spec)

	spec.loader.exec_module(module)

	return module


table = load()


def run_main(text, *args):
	"""Run main() with text on stdin and return what it prints."""
	output = io.StringIO()

	with mock.patch.object(sys, "argv", ["table.py", *args]), \
			mock.patch.object(sys, "stdin", io.StringIO(text)), \
			contextlib.redirect_stdout(output):
		table.main()

	return output.getvalue()


class WidthTest(unittest.TestCase):

	def test_ascii(self):
		self.assertEqual(table.width("abc"), 3)
		self.assertEqual(table.width(""), 0)

	def test_wide_character_uses_two_cells(self):
		self.assertEqual(table.width("界"), 2)
		self.assertEqual(table.width("aＡ"), 3)

	def test_combining_mark_uses_no_cell(self):
		self.assertEqual(table.width("é"), 1)


class IsNumberTest(unittest.TestCase):

	def test_numbers(self):
		for value in ("0", "42", "-7", "3.5", "-0.25"):
			with self.subTest(value=value):
				self.assertTrue(table.is_number(value))

	def test_not_numbers(self):
		for value in ("", "-", ".", "1.2.3", "#123", "12a", "1,000", " 1"):
			with self.subTest(value=value):
				self.assertFalse(table.is_number(value))


class RenderTest(unittest.TestCase):

	def test_box_and_one_rule_under_the_header(self):
		lines = table.render(
			["PR", "TITLE"], [["#1", "Fix a bug"], ["#22", "Add"]])

		self.assertEqual(
			lines,
			[
				"| PR  | TITLE     |",
				"|-----|-----------|",
				"| #1  | Fix a bug |",
				"| #22 | Add       |",
			])

	def test_no_rule_between_rows(self):
		rows = [[f"r{index}", "x"] for index in range(5)]

		lines = table.render(["A", "B"], rows)

		self.assertEqual(len(lines), 2 + len(rows))
		self.assertEqual(
			[index for index, text in enumerate(lines) if "-|" in text], [1])

	def test_rule_matches_the_line_length(self):
		lines = table.render(["ID", "NAME"], [["1", "a long name"]])

		self.assertEqual(len({len(text) for text in lines}), 1)
		self.assertTrue(lines[1].startswith("|-"))
		self.assertTrue(lines[1].endswith("-|"))

	def test_header_sets_the_width_if_wider(self):
		lines = table.render(["LONG HEADER"], [["x"]])

		self.assertEqual(lines[0], "| LONG HEADER |")
		self.assertEqual(lines[1], "|-------------|")
		self.assertEqual(lines[2], "| x           |")

	def test_widest_cell_sets_the_width(self):
		lines = table.render(["H"], [["a"], ["abcdef"], ["ab"]])

		self.assertEqual(lines[0], "| H      |")
		self.assertEqual(lines[3], "| abcdef |")
		self.assertEqual(lines[4], "| ab     |")

	def test_short_row_gets_empty_cells(self):
		lines = table.render(["A", "B", "C"], [["x"], ["1", "2", "3"]])

		self.assertEqual(lines[2], "| x |   |   |")
		self.assertEqual(lines[3], "| 1 | 2 | 3 |")

	def test_extra_cells_are_dropped(self):
		lines = table.render(["A"], [["x", "extra"]])

		self.assertEqual(lines[2], "| x |")

	def test_empty_cells(self):
		lines = table.render(["A", "B"], [["", "y"], ["x", ""]])

		self.assertEqual(lines[2], "|   | y |")
		self.assertEqual(lines[3], "| x |   |")

	def test_wide_cell_pads_by_terminal_cells(self):
		lines = table.render(["NAME"], [["界界"], ["abcde"]])

		self.assertEqual(lines[2], "| 界界  |")
		self.assertEqual(lines[3], "| abcde |")
		self.assertEqual(table.width(lines[2]), len(lines[3]))

	def test_numbers_align_right(self):
		lines = table.render(["TEAM", "OPEN"], [["core", "7"], ["frontend", "12"]])

		self.assertEqual(lines[0], "| TEAM     | OPEN |")
		self.assertEqual(lines[2], "| core     |    7 |")
		self.assertEqual(lines[3], "| frontend |   12 |")

	def test_one_text_cell_aligns_the_column_left(self):
		lines = table.render(["N"], [["7"], ["n/a"]])

		self.assertEqual(lines[2], "| 7   |")

	def test_empty_cell_aligns_the_column_left(self):
		lines = table.render(["N", "M"], [["7", "1"], ["12", "22"], ["3"]])

		self.assertEqual(lines[2], "|  7 | 1  |")
		self.assertEqual(lines[4], "|  3 |    |")

	def test_no_rows(self):
		lines = table.render(["PR", "TITLE"], [])

		self.assertEqual(lines, ["| PR | TITLE |", "|----|-------|"])

	def test_values_become_strings(self):
		lines = table.render(["N"], [[5], [10]])

		self.assertEqual(lines[2], "|  5 |")

	def test_markers(self):
		lines = table.render(["PR"], [["#1"], ["#2"]], markers=["A", "."])

		self.assertEqual(
			lines,
			["H | PR |", "R |----|", "A | #1 |", ". | #2 |"])


class MainTest(unittest.TestCase):

	def test_plain(self):
		output = run_main("PR\tSTATUS\n#1\topen\n#20\tclosed\n")

		self.assertEqual(
			output,
			"| PR  | STATUS |\n"
			"|-----|--------|\n"
			"| #1  | open   |\n"
			"| #20 | closed |\n")

	def test_blank_lines_are_skipped(self):
		output = run_main("A\tB\n\n#1\tx\n   \n")

		self.assertEqual(output.splitlines(), ["| A  | B |", "|----|---|", "| #1 | x |"])

	def test_empty_input_prints_nothing(self):
		self.assertEqual(run_main(""), "")
		self.assertEqual(run_main("\n\n"), "")

	def test_header_only(self):
		self.assertEqual(run_main("PR\tTITLE\n"), "| PR | TITLE |\n|----|-------|\n")

	def test_last_line_without_newline(self):
		output = run_main("A\n1\n22")

		self.assertEqual(output.splitlines()[-1], "| 22 |")

	def test_marked(self):
		output = run_main("H\tPR\tTITLE\nA\t#1\tmine\n.\t#22\tother\n", "--marked")

		self.assertEqual(
			output.splitlines(),
			[
				"H | PR  | TITLE |",
				"R |-----|-------|",
				"A | #1  | mine  |",
				". | #22 | other |",
			])

	def test_without_marked_the_marker_is_a_column(self):
		output = run_main("H\tPR\nA\t#1\n")

		self.assertEqual(output.splitlines()[2], "| A | #1 |")


class ShellPipeTest(unittest.TestCase):
	"""_lfrPullsTable and _lfrPullsPaint of lfr-pulls.sh, with table.py."""

	def setUp(self):
		self.tmp = tempfile.mkdtemp(prefix="test_table_")
		self.home = os.path.join(self.tmp, "home")
		self.bin = os.path.join(self.tmp, "bin")
		self.log = os.path.join(self.tmp, "stubs.log")

		os.makedirs(self.home)
		os.makedirs(self.bin)

		for name in STUBS:
			path = os.path.join(self.bin, name)

			with open(path, "w") as stub:
				stub.write(f'#!/bin/sh\necho "{name} $*" >> "{self.log}"\n')

			os.chmod(path, 0o755)

	def tearDown(self):
		shutil.rmtree(self.tmp)

	def run_pipe(self, text, color):
		env = {
			key: value for key, value in os.environ.items()
			if not key.startswith("GIT_")}

		env.update(
			HOME=self.home,
			LFRTOOLS=LFRTOOLS,
			PATH=self.bin + os.pathsep + env.get("PATH", ""),
			PYTHONDONTWRITEBYTECODE="1")

		result = subprocess.run(
			[
				"bash", "-c",
				'source "$LFRTOOLS/LfrPulls/lfr-pulls.sh"; '
				'_lfrPullsTable marked | _lfrPullsPaint "$1"',
				"bash", color],
			capture_output=True, env=env, input=text, start_new_session=True,
			text=True, timeout=30)

		self.assertEqual(result.returncode, 0, result.stderr)

		return result.stdout

	def test_color_on(self):
		output = self.run_pipe("H\tPR\tTITLE\nA\t#1\tmine\n.\t#2\tother\n", "true")

		self.assertEqual(
			output.splitlines(),
			[
				"  | PR | TITLE |",
				"  |----|-------|",
				"  \033[1;38;5;231m| #1 | mine  |\033[0m",
				"  \033[38;5;250m| #2 | other |\033[0m",
			])
		self.assertFalse(os.path.exists(self.log))

	def test_color_off(self):
		output = self.run_pipe("H\tPR\nA\t#1\n.\t#2\n", "false")

		self.assertEqual(
			output.splitlines(),
			["  | PR |", "  |----|", "  | #1 |", "  | #2 |"])
		self.assertNotIn("\033", output)

	def test_only_true_turns_the_color_on(self):
		for color in ("", "on", "yes", "1"):
			with self.subTest(color=color):
				output = self.run_pipe("H\tPR\nA\t#1\n.\t#2\n", color)

				self.assertNotIn("\033", output)


if __name__ == "__main__":
	unittest.main()
