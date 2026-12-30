#!/usr/bin/env python3
"""Tests of LfrCodeView/lfr-code-view.sh, on a fake git repo only.

Each test makes a small git repo in a temporary folder and runs the shell
functions in a subprocess, with a fake HOME and TMPDIR in that folder. A stub
fzf writes its arguments and its input to a log, so no picker waits for a key.
Two tests start a real less in a pseudo terminal and press v, so they prove the
lesskey bindings inside less.

The tests prove that:

- _lfrCodeViewSpec splits path, path:10, path:10:15, and path:10-15.
- The numbers awk marks the lines of the range, and only them.
- _lfrCodeViewKeys writes the bindings of b, v, and o, and refuses a pager
  that is not less.
- The diff map gives the file and the new line for an added, a context, and a
  removed line, and the first hunk for a header line.
- The diff edit script opens the editor on that file and line, and tells when
  there is no file.
- The search input lists the 5 best files from 3 characters, then a more row
  that shows 5 more, on top of the entries, with the name first, and filters the entries by the query.
- The list shows 50 commits, and a more row loads 50 more until the last commit:
  the history on master, and the commits on top of the base on a branch. The
  base row opens the commits under the branch in a list of their own.
- _lfrCodeViewEntryFiles lists the files of a commit, a range, and the local
  changes that still exist.
- An argument of lfrCodeView is a file, and a path that exists opens at once at
  its lines.
- The diff view returns 0 on b, 3 on o, and 1 on q, and opens the diff as a
  file.
- The keys of a view are on the bottom line, after the percent, and only the
  keys that fit the width of the screen. The file view shows the whole path on
  top, folded to rows of the width (less --header).
- In a real less, v in a diff and v in a file run the editor at the line, also
  with the path on top, and the file view shows the edit after it.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_code_view.py
"""

import fcntl
import os
import re
import pty
import select
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unittest

sys.dont_write_bytecode = True

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or "/media/georgelpop/Data/liferay/repos/lfrTools")

# A git hook gives GIT_DIR and GIT_INDEX_FILE of its own repo.
for _name in list(os.environ):
	if _name.startswith("GIT_"):
		del os.environ[_name]

PRELUDE = r"""
. "${LFRTOOLS}/LfrCommon/lfr-term.sh" || exit 98
. "${LFRTOOLS}/LfrCommon/lfr-repo-list.sh" || exit 98
. "${LFRTOOLS}/LfrCodeView/lfr-code-view.sh" || exit 98
case "${TMPDIR}" in
"${LFR_TEST_ROOT}"/*) ;;
*) echo "UNSAFE TMPDIR ${TMPDIR}" >&2; exit 99 ;;
esac
"""

# The stub fzf logs its arguments, one in each line, and its input, then
# exits as Esc does.
FZF_STUB = """#!/bin/bash
[ -n "${FAKE_EVENTS}" ] && echo fzf >>"${FAKE_EVENTS}"
printf '%s\\n' "$@" >"${FAKE_FZF_ARGS}"
cat >"${FAKE_FZF_INPUT}"
if [ -n "${FAKE_FZF_PICK}" ] && [ ! -e "${FAKE_FZF_INPUT}.picked" ]; then
	touch "${FAKE_FZF_INPUT}.picked"
	printf '%s\n' "${FAKE_FZF_PICK}"
	exit 0
fi
exit 130
"""

# The stub less answers the version check and logs the rest. It exits with
# FAKE_LESS_EXIT, as the quit key of the lesskey file would.
LESS_STUB = """#!/bin/bash
if [ "${1}" = "--version" ]; then
	echo "less 668 (stub)"
	exit 0
fi
[ -n "${FAKE_EVENTS}" ] && echo less >>"${FAKE_EVENTS}"
# The view has a filler code at the end of each line (see unfill in the tests).
unfill() { perl -pe 's/\\e\\[0+m$//'; }
{
	printf 'ARG %s\\n' "$@"
	printf 'LESSKEYIN %s\\n' "${LESSKEYIN}"
	printf 'LESSOPEN %s\\n' "${LESSOPEN}"
	printf 'EDITOR %s\\n' "${LFR_CODE_VIEW_EDITOR}"
	printf 'EDIT %s\\n' "${LFR_CODE_VIEW_EDIT}"
	printf 'MAP %s\\n' "${LFR_CODE_VIEW_MAP}"
	printf 'TOP %s\\n' "${LFR_CODE_VIEW_TOP}"
	printf 'MARK %s\\n' "${LFR_CODE_VIEW_MARK}"
	printf 'DIFF %s\\n' "${LFR_CODE_VIEW_DIFF}"
	for last; do :; done
	[ -f "${last}" ] && printf 'DIFFLINES %s\\n' "$(wc -l <"${last}")"
	[ -f "${last}" ] && unfill <"${last}" >"${FAKE_LESS_LOG}.file"
	if [ -n "${FAKE_LESS_MARK}" ]; then
		sh "${LFR_CODE_VIEW_MARK}" add "${FAKE_LESS_MARK}"
		unfill <"${last}" >"${FAKE_LESS_LOG}.marked"
	fi
	if [ -n "${FAKE_LESS_EDIT}" ]; then
		printf '%s\n' "${FAKE_LESS_EDIT}" >>"${LFR_CODE_VIEW_PATH}"
		sh "${LFR_CODE_VIEW_RENDER}"
		unfill <"${last}" >"${FAKE_LESS_LOG}.edited"
	fi
} >"${FAKE_LESS_LOG}"
exit "${FAKE_LESS_EXIT:-0}"
"""

# The stub tmux logs its arguments in the same log as the stub less and fzf, so
# a test sees the order.
TMUX_STUB = """#!/bin/sh
printf 'tmux %s\\n' "$*" >>"${FAKE_EVENTS}"
[ "$1" = list-buffers ] && printf '%s\n' "${FAKE_BUFFER_ID-buffer1 100}"
[ "$1" = show-buffer ] && printf '%s' "${FAKE_BUFFER-}"
[ "$1" = capture-pane ] && printf '%s\n' "${FAKE_SCREEN-}"
exit 0
"""

EDITOR_STUB = """#!/bin/sh
echo "$@" >"${FAKE_EDITOR_LOG}"
"""

ESC = "\033"

LIST_BUFFERS = "tmux list-buffers -F #{buffer_name} #{buffer_created}"


def unfill(text):
	return re.sub("\033\\[0+m$", "", text, flags=re.M)


def undecorate(text):
	text = re.sub("^\033\\[2;37m[ 0-9]{6}\033\\[0m ", "", text, flags=re.M)

	return re.sub(" \033\\[1m[^\033]*\033\\[22m$", "", text, flags=re.M)


def write(path, text=""):
	os.makedirs(os.path.dirname(path), exist_ok=True)

	with open(path, "w", encoding="utf-8") as file:
		file.write(text)


def read(path):
	with open(path, encoding="utf-8") as file:
		return file.read()


def strip(text):
	return re.sub("\033\\[[0-9;]*m", "", text)


class LfrCodeViewTestCase(unittest.TestCase):
	"""A temporary root with a fake HOME, the stubs, and a small git repo."""

	def setUp(self):
		self.folder = tempfile.TemporaryDirectory()
		self.addCleanup(self.folder.cleanup)

		self.root = os.path.realpath(self.folder.name)
		self.home = os.path.join(self.root, "home")
		self.repo = os.path.join(self.root, "repo")
		self.stubs = os.path.join(self.root, "stubs")
		self.tmp = os.path.join(self.root, "tmp")

		for path in (self.home, self.repo, self.stubs, self.tmp):
			os.makedirs(path)

		for name, text in (
				("fzf", FZF_STUB), ("fakeeditor", EDITOR_STUB), ("less", LESS_STUB),
				("tmux", TMUX_STUB)):
			path = os.path.join(self.stubs, name)

			write(path, text)
			os.chmod(path, 0o755)

		self.gitconfig = os.path.join(self.root, "gitconfig")

		write(
			self.gitconfig,
			"[user]\n\tname = test\n\temail = test@example.com\n"
			"[init]\n\tdefaultBranch = master\n"
			"[commit]\n\tgpgsign = false\n")

		self.git("init", "-q")

	def env(self, stubs=True):
		path = "/usr/bin:/bin"

		if stubs:
			path = self.stubs + ":" + path

		return {
			"EDITOR": os.path.join(self.stubs, "fakeeditor"),
			"FAKE_EDITOR_LOG": os.path.join(self.root, "editor.log"),
			"FAKE_FZF_ARGS": os.path.join(self.root, "fzf.args"),
			"FAKE_FZF_INPUT": os.path.join(self.root, "fzf.input"),
			"FAKE_LESS_LOG": os.path.join(self.root, "less.log"),
			"GIT_CONFIG_GLOBAL": self.gitconfig,
			"GIT_CONFIG_NOSYSTEM": "1",
			"HOME": self.home,
			"LANG": "C.UTF-8",
			"LFR_TEST_ROOT": self.root,
			"LFRTOOLS": LFRTOOLS,
			"PATH": path,
			"TERM": "xterm",
			"TMPDIR": self.tmp,
			"USER": "tester",
		}

	def bash(self, script, extra=None):
		env = self.env()

		env.update(extra or {})

		return subprocess.run(
			["bash", "-c", PRELUDE + script], capture_output=True, cwd=self.repo,
			env=env, text=True, timeout=60)

	def git(self, *args):
		return subprocess.run(
			["git", *args], capture_output=True, check=True, cwd=self.repo,
			env=self.env(stubs=False), text=True).stdout

	def commit(self, files, message):
		for path, text in files.items():
			if text is None:
				self.git("rm", "-q", path)
			else:
				write(os.path.join(self.repo, path), text)
				self.git("add", path)

		self.git("commit", "-q", "-m", message)

		return self.git("rev-parse", "HEAD").strip()

	def lines(self, count, prefix="line"):
		return "".join("%s %d\n" % (prefix, number) for number in range(1, count + 1))


class SpecTest(LfrCodeViewTestCase):

	def spec(self, value):
		result = self.bash('_lfrCodeViewSpec "${SPEC}"', {"SPEC": value})

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.rstrip("\n").split("\t")

	def test_path_only(self):
		self.assertEqual(["Foo.java", "", ""], self.spec("Foo.java"))

	def test_one_line_is_the_start_and_the_end(self):
		self.assertEqual(["a/Foo.java", "10", "10"], self.spec("a/Foo.java:10"))

	def test_range_with_a_colon_or_a_dash(self):
		self.assertEqual(["Foo.java", "10", "15"], self.spec("Foo.java:10:15"))
		self.assertEqual(["Foo.java", "10", "15"], self.spec("Foo.java:10-15"))

	def test_trailing_colon_of_a_compiler_message(self):
		self.assertEqual(["Foo.java", "7", "7"], self.spec("Foo.java:7:"))


class NumbersTest(LfrCodeViewTestCase):

	def test_marks_only_the_range(self):
		write(os.path.join(self.repo, "a.txt"), self.lines(5))

		result = self.bash(
			'awk -v s=2 -v e=3 -f "$(_lfrCodeViewNumbers)" a.txt | sed "s/\\x1b\\[[0-9;]*m//g"')

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			[
				"     1  line 1", "     2> line 2", "     3> line 3", "     4  line 4",
				"     5  line 5"],
			result.stdout.splitlines())


	def marked(self, s=0, e=0):
		self.commit({"a.txt": self.lines(8)}, "Base")
		write(
			os.path.join(self.repo, "a.txt"),
			self.lines(8).replace("line 2\n", "two\n").replace(
				"line 4\n", "line 4\nnew A\nnew B\n").replace("line 7\n", ""))
		write(os.path.join(self.repo, "a.diff"), self.git("diff", "-U0", "HEAD", "--", "a.txt"))

		return self.bash(
			'awk -v g=a.diff -v s=%d -v e=%d -f "$(_lfrCodeViewNumbers)" a.txt' % (s, e))

	def test_marks_the_uncommitted_lines(self):
		result = self.marked()

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			[
				"     1  line 1", "     2 ~two", "     3  line 3", "     4  line 4",
				"     5 +new A", "     6 +new B", "     7  line 5", "     8  line 6",
				"     9 -line 8"],
			[strip(line) for line in result.stdout.splitlines()])

		lines = result.stdout.splitlines()

		self.assertIn(ESC + "[1;33m~" + ESC + "[0mtwo", lines[1])
		self.assertIn(ESC + "[1;32m+" + ESC + "[0mnew A", lines[4])
		self.assertIn(ESC + "[1;31m-" + ESC + "[0mline 8", lines[8])

	def test_marks_an_uncommitted_line_in_the_range(self):
		result = self.marked(1, 2)

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			["     1> line 1", "     2>~two", "     3  line 3"],
			[strip(line) for line in result.stdout.splitlines()][:3])


class KeysTest(LfrCodeViewTestCase):

	def test_diff_keys(self):
		result = self.bash(
			'cat "$(_lfrCodeViewKeys diff.lesskey "v x"$\'\\n\'"o quit o"$\'\\n\')"')

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			["#command", "b quit b", "\\kl quit b", "\\e[D quit b", "\\kr noaction", "\\e[C noaction",
			 "m reverse-search", "v x", "o quit o"],
			result.stdout.splitlines())

	def test_the_file_is_one_for_each_name(self):
		result = self.bash("_lfrCodeViewKeys file.lesskey")

		self.assertEqual(
			os.path.join(self.tmp, "lfr-code-view.tester.file.lesskey"),
			result.stdout.strip())

	def test_refuses_another_pager(self):
		result = self.bash("_lfrCodeViewKeys", {"PAGER": "most"})

		self.assertEqual(1, result.returncode)
		self.assertEqual("", result.stdout)


class DiffMapTest(LfrCodeViewTestCase):
	"""The map from a line of a colored git show to the file and its line."""

	def setUp(self):
		super().setUp()

		self.commit({"a.txt": self.lines(20), "gone.txt": "x\n"}, "Base")
		self.sha = self.commit(
			{
				"a.txt": self.lines(20).replace("line 10\n", "line 10\nnew A\n").replace(
					"line 15\n", ""),
				"b.txt": "b 1\nb 2\n",
				"gone.txt": None,
			},
			"Change")

		result = self.bash(
			'_lfrCodeViewDiff "commit:${SHA}" "" >diff.txt; cp "$(_lfrCodeViewDiffMap)" map.awk',
			{"SHA": self.sha})

		self.assertEqual(0, result.returncode, result.stderr)
		self.diff = read(os.path.join(self.repo, "diff.txt"))
		self.plain = self.bash(
			"sed 's/\\x1b\\[[0-9;]*m//g' diff.txt").stdout.splitlines()

	def at(self, text):
		number = next(
			index for index, line in enumerate(self.plain, 1) if line == text)

		result = subprocess.run(
			["awk", "-v", "t=%d" % number, "-f", "map.awk", "diff.txt"],
			capture_output=True, cwd=self.repo, text=True)

		return result.stdout.strip()

	def test_the_diff_is_colored(self):
		self.assertIn(ESC + "[", self.diff)

	def test_header_line_maps_to_the_first_hunk(self):
		self.assertEqual("a.txt\t8", self.at("    Change"))

	def test_added_line(self):
		self.assertEqual("a.txt\t11", self.at("+new A"))

	def test_context_line(self):
		self.assertEqual("a.txt\t10", self.at(" line 10"))

	def test_removed_line_maps_to_its_place(self):
		self.assertEqual("a.txt\t16", self.at("-line 15"))

	def test_new_file(self):
		self.assertEqual("b.txt\t2", self.at("+b 2"))

	def test_deleted_file_has_no_line(self):
		self.assertEqual("", self.at("-x"))

	def stat(self, path):
		return next(line for line in self.plain if line.startswith(" " + path + " "))

	def test_stat_line_maps_to_its_file(self):
		self.assertEqual("b.txt\t1", self.at(self.stat("b.txt")))
		self.assertEqual("a.txt\t8", self.at(self.stat("a.txt")))

	def test_stat_line_of_a_deleted_file_maps_to_the_first_hunk(self):
		self.assertEqual("a.txt\t8", self.at(self.stat("gone.txt")))

	def test_stat_line_of_a_renamed_file(self):
		os.makedirs(os.path.join(self.repo, "dir", "old"))
		self.commit({"c.txt": self.lines(30), "dir/old/d.txt": self.lines(30)}, "C and D")
		self.git("mv", "c.txt", "e.txt")
		self.git("mv", "dir/old", "dir/new")
		sha = self.commit(
			{
				"e.txt": self.lines(30).replace("line 5\n", "five\n"),
				"dir/new/d.txt": self.lines(30).replace("line 20\n", "twenty\n"),
			},
			"Rename")

		self.bash('_lfrCodeViewDiff "commit:${SHA}" "" >diff.txt', {"SHA": sha})
		self.plain = self.bash("sed 's/\\x1b\\[[0-9;]*m//g' diff.txt").stdout.splitlines()

		self.assertEqual("e.txt\t2", self.at(self.stat("c.txt => e.txt")))
		self.assertEqual("dir/new/d.txt\t17", self.at(self.stat("dir/{old => new}/d.txt")))


class DiffEditTest(LfrCodeViewTestCase):

	def run_edit(self, diff, line):
		write(os.path.join(self.repo, "diff.txt"), diff)

		return self.bash(
			'LFR_CODE_VIEW_DIFF=diff.txt LFR_CODE_VIEW_MAP="$(_lfrCodeViewDiffMap)" '
			'LFR_CODE_VIEW_TOP="${PWD}" LFR_CODE_VIEW_EDITOR="${EDITOR}" '
			'sh "$(_lfrCodeViewDiffEdit)" "${LINE}" </dev/null',
			{"LINE": str(line)})

	def test_opens_the_editor_at_the_line(self):
		write(os.path.join(self.repo, "a.txt"), self.lines(5))

		result = self.run_edit(
			"diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n"
			"@@ -3,2 +3,3 @@\n line 3\n+line 4\n line 5\n", 6)

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			"+4 " + os.path.join(self.repo, "a.txt"),
			read(os.path.join(self.root, "editor.log")).strip())

	def test_a_file_that_is_gone(self):
		result = self.run_edit(
			"diff --git a/x.txt b/x.txt\n--- a/x.txt\n+++ b/x.txt\n@@ -1 +1 @@\n+x\n", 5)

		self.assertIn("lfrCodeView: x.txt is not in the worktree.", result.stdout)
		self.assertFalse(os.path.exists(os.path.join(self.root, "editor.log")))

	def test_no_file_at_the_line(self):
		result = self.run_edit("just text\n", 1)

		self.assertIn("lfrCodeView: no file at this line of the diff.", result.stdout)


class MainPickTest(LfrCodeViewTestCase):
	"""The search input: the stub fzf logs the list that fzf starts on."""

	FILES = [
		"docs/layout.md", "src/LayoutClone.java", "src/model/Layout.java",
		"src/util/AddLayout.java", "src/util/OldLayoutHelper.java",
		"src/zz/layout/Other.java", "src/zz/layout/Other2.java", "README.md"]

	ENTRIES = (
		"local\t" + ESC + "[38;5;117mlocal" + ESC + "[0m uncommitted\n"
		"commit:abc\t" + ESC + "[38;5;229mabc" + ESC + "[0m Fix the Layout cache\n"
		"commit:def\t" + ESC + "[38;5;229mdef" + ESC + "[0m Add a test")

	def setUp(self):
		super().setUp()

		self.commit({path: "x\n" for path in self.FILES}, "Files")

	def pick(self, query, start="", limit=""):
		result = self.bash(
			'_lfrCodeViewMainPick "${ENTRIES}" "${PWD}" true "${START}" "${QUERY}" "${LIMIT}"',
			{"ENTRIES": self.ENTRIES, "LIMIT": limit, "QUERY": query, "START": start})

		self.assertEqual(1, result.returncode, result.stderr)

		listed = read(os.path.join(self.root, "fzf.input")).splitlines()
		args = read(os.path.join(self.root, "fzf.args")).splitlines()

		return [line.split("\t")[0] for line in listed], listed, args

	def test_no_query_lists_only_the_entries(self):
		values, _, _ = self.pick("")

		self.assertEqual(["local", "commit:abc", "commit:def"], values)

	def test_less_than_3_characters_lists_only_the_entries_that_match(self):
		values, _, _ = self.pick("La")

		self.assertEqual(["commit:abc"], values)

	def test_the_files_come_on_top_of_the_entries_the_best_first(self):
		values, _, _ = self.pick("Layout")

		# Name starts with the query, then contains it, then only the folder (not
		# with a capital letter here); in each group the shorter name first.
		self.assertEqual(
			[
				"file:src/model/Layout.java", "file:src/LayoutClone.java",
				"file:src/util/AddLayout.java", "file:src/util/OldLayoutHelper.java",
				"commit:abc"],
			values)

	def test_lower_case_matches_each_case(self):
		values, _, _ = self.pick("layout")

		# 7 files match: the 5 best, then the more row, then the entries.
		self.assertEqual(
			[
				"file:docs/layout.md", "file:src/model/Layout.java",
				"file:src/LayoutClone.java", "file:src/util/AddLayout.java",
				"file:src/util/OldLayoutHelper.java", "more:5", "commit:abc"],
			values)

	def test_the_more_row_tells_how_many_files_are_left(self):
		_, listed, _ = self.pick("layout")

		self.assertEqual(
			"more:5\t" + ESC + "[38;5;117mmore   " + ESC + "[0m 2 more files  " +
			ESC + "[1;30;43m →|enter " + ESC + "[0;97;100m 5 more " + ESC + "[0m",
			listed[5])

	def test_a_bigger_limit_shows_more_files_and_starts_on_the_first_new_one(self):
		values, _, args = self.pick("layout", "more:5", "10")

		self.assertEqual(
			[
				"file:docs/layout.md", "file:src/model/Layout.java",
				"file:src/LayoutClone.java", "file:src/util/AddLayout.java",
				"file:src/util/OldLayoutHelper.java", "file:src/zz/layout/Other.java",
				"file:src/zz/layout/Other2.java", "commit:abc"],
			values)
		self.assertIn("--bind=start:pos(6)", args)

	def test_a_query_with_a_folder(self):
		values, _, _ = self.pick("util/Add")

		self.assertEqual(["file:src/util/AddLayout.java"], values)

	def test_the_more_row_shows_5_more_and_a_new_query_shows_5_again(self):
		write(os.path.join(self.repo, "a.txt"), "changed\n")

		result = self.bash(
			'_lfrCodeViewMainPick() {\n'
			'	echo "PICK $4|$5|$6" >>picks.log\n'
			'	case "$(grep -c . picks.log)" in\n'
			'	1) printf "lay\\nmore:5\\n" ;;\n'
			'	2) printf "lay\\nmore:10\\n" ;;\n'
			'	3) printf "other\\nlocal\\n" ;;\n'
			'	*) return 1 ;;\n'
			'	esac\n'
			'}\n'
			'_lfrCodeViewPage() { return 0; }\n'
			'lfrCodeView')

		self.assertEqual(0, result.returncode, result.stderr)
		self.assertEqual(
			[
				"PICK local||5", "PICK more:5|lay|10", "PICK more:10|lay|15",
				"PICK local|other|5"],
			read(os.path.join(self.repo, "picks.log")).splitlines())

	def test_a_file_shows_the_name_then_the_folder(self):
		_, listed, _ = self.pick("AddLayout")

		self.assertEqual(
			"file:src/util/AddLayout.java\t" + ESC + "[38;5;117mfile   " + ESC +
			"[0m AddLayout.java  " + ESC + "[2msrc/util/" + ESC + "[0m",
			listed[0])

	def test_fzf_filters_nothing_and_reloads_at_each_key(self):
		_, _, args = self.pick("")

		self.assertIn("--cycle", args)
		self.assertIn("--disabled", args)
		self.assertTrue(any(arg.startswith("--bind=click-footer:") for arg in args))
		self.assertIn(
			'--bind=enter:transform:[ "${FZF_MATCH_COUNT}" -gt 0 ] && echo accept', args)
		self.assertIn(
			'--bind=right:transform:[ "${FZF_MATCH_COUNT}" -gt 0 ] && echo accept', args)
		self.assertIn(
			'--bind=q:transform:[ -z "${FZF_QUERY}" ] && echo abort || echo "put(q)"', args)
		self.assertFalse([arg for arg in args if arg.startswith("--bind=esc:")], args)
		self.assertFalse([arg for arg in args if "left:abort" in arg], args)
		self.assertIn("--no-sort", args)
		self.assertTrue(
			any(arg.startswith("--bind=change:first+reload(sh ") for arg in args), args)

	def test_the_cursor_goes_back_to_the_last_row(self):
		_, _, args = self.pick("Layout", "commit:abc")

		self.assertIn("--bind=start:pos(5)", args)
		self.assertIn("--sync", args)


class EntryFilesTest(LfrCodeViewTestCase):

	def setUp(self):
		super().setUp()

		self.commit({"base.txt": "x\n", "gone.txt": "x\n"}, "Base")
		self.git("branch", "base")
		self.sha = self.commit({"a.txt": "a\n", "gone.txt": "y\n"}, "A")
		self.commit({"b.txt": "b\n", "gone.txt": None}, "B")

	def files(self, value):
		result = self.bash(
			'_lfrCodeViewEntryFiles "${VALUE}" base', {"VALUE": value})

		self.assertEqual(0, result.returncode, result.stderr)

		return sorted(result.stdout.split())

	def test_commit_keeps_only_the_files_that_exist(self):
		self.assertEqual(["a.txt"], self.files("commit:" + self.sha))

	def test_range(self):
		self.assertEqual(["a.txt", "b.txt"], self.files("range"))

	def test_local_with_the_untracked_files(self):
		write(os.path.join(self.repo, "a.txt"), "changed\n")
		write(os.path.join(self.repo, "new.txt"), "new\n")

		self.assertEqual(["a.txt", "new.txt"], self.files("local"))


class FirstHunkTest(LfrCodeViewTestCase):

	def setUp(self):
		super().setUp()

		self.commit({"a.txt": self.lines(20)}, "Base")
		self.git("branch", "base")

	def hunk(self, value, path="a.txt"):
		result = self.bash(
			'_lfrCodeViewFirstHunk "${VALUE}" base "${FILE}"', {"VALUE": value, "FILE": path})

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout

	def test_commit(self):
		sha = self.commit(
			{"a.txt": self.lines(20).replace("line 7\n", "seven\nmore\n").replace(
				"line 15\n", "fifteen\n")},
			"A")

		self.assertEqual("7\t8\n", self.hunk("commit:" + sha))

	def test_range(self):
		self.commit({"a.txt": self.lines(20).replace("line 12\n", "twelve\n")}, "A")

		self.assertEqual("12\t12\n", self.hunk("range"))

	def test_local(self):
		write(os.path.join(self.repo, "a.txt"), self.lines(20).replace("line 3\n", "three\n"))

		self.assertEqual("3\t3\n", self.hunk("local"))

	def test_a_removed_part_gives_the_line_before_it(self):
		write(os.path.join(self.repo, "a.txt"), self.lines(20).replace("line 9\n", ""))

		self.assertEqual("8\t8\n", self.hunk("local"))

	def test_a_removed_first_line_gives_line_1(self):
		write(os.path.join(self.repo, "a.txt"), self.lines(20).replace("line 1\n", "", 1))

		self.assertEqual("1\t1\n", self.hunk("local"))

	def test_a_new_file_gives_nothing(self):
		sha = self.commit({"b.txt": self.lines(5)}, "B")

		self.assertEqual("", self.hunk("commit:" + sha, "b.txt"))

		write(os.path.join(self.repo, "c.txt"), "new\n")

		self.assertEqual("", self.hunk("local", "c.txt"))

	def test_lines_added_on_top_of_a_file(self):
		write(os.path.join(self.repo, "a.txt"), "top\n" + self.lines(20))

		self.assertEqual("1\t1\n", self.hunk("local"))

	def test_o_opens_the_picked_file_on_its_first_changed_lines(self):
		os.makedirs(os.path.join(self.repo, "sub"))
		write(os.path.join(self.repo, "a.txt"), self.lines(20).replace("line 10\n", "ten\n"))

		# From a folder under the top: the path of the picker is from the top.
		result = subprocess.run(
			["bash", "-c", PRELUDE + '_lfrCodeViewFiles "" 0 local ""'],
			capture_output=True, cwd=os.path.join(self.repo, "sub"),
			env=dict(self.env(), FAKE_FZF_PICK="a.txt", FAKE_LESS_EXIT="98"), text=True,
			timeout=60)

		self.assertEqual(2, result.returncode, result.stderr)

		log = read(os.path.join(self.root, "less.log"))

		# The path takes 1 row on top, so line 10 is line 11 of less.
		self.assertIn("ARG +11g", log)

		view = [strip(line) for line in read(os.path.join(self.root, "less.log.file")).splitlines()]

		self.assertEqual("    10>~ten", view[10])


class ClearTest(LfrCodeViewTestCase):

	CLEAR = "\x1b[H\x1b[2J\x1b[3J"

	def stdout_in_a_terminal(self, script):
		"""Run the script with stdout in a pseudo terminal, and return what it shows."""
		main, secondary = pty.openpty()

		try:
			subprocess.run(
				["bash", "-c", PRELUDE + script], cwd=self.repo, env=self.env(),
				stdout=secondary, stderr=subprocess.DEVNULL, timeout=60)
		finally:
			os.close(secondary)

		output = b""

		while select.select([main], [], [], 0.5)[0]:
			try:
				chunk = os.read(main, 65536)
			except OSError:
				break

			if not chunk:
				break

			output += chunk

		os.close(main)

		return output.decode()

	def test_the_start_clears_the_screen_and_the_scrollback(self):
		self.commit({"a.txt": "a\n"}, "A")
		self.git("branch", "base")

		shown = self.stdout_in_a_terminal("LFR_CODE_VIEW_BASE=base lfrCodeView")

		self.assertTrue(shown.startswith(self.CLEAR), repr(shown))

	def test_nothing_is_cleared_when_stdout_is_not_a_terminal(self):
		self.commit({"a.txt": "a\n"}, "A")
		self.git("branch", "base")

		result = self.bash("LFR_CODE_VIEW_BASE=base lfrCodeView")

		self.assertEqual(0, result.returncode)
		self.assertEqual("", result.stdout)

	def test_the_help_does_not_clear(self):
		self.assertNotIn("\x1b[3J", self.stdout_in_a_terminal("lfrCodeView -h"))


class StepTest(LfrCodeViewTestCase):

	def stderr_in_a_terminal(self, script):
		"""Run the script with stderr in a pseudo terminal, and return what it shows."""
		main, secondary = pty.openpty()

		try:
			subprocess.run(
				["bash", "-c", PRELUDE + script], cwd=self.repo, env=self.env(),
				stderr=secondary, stdout=subprocess.DEVNULL, timeout=60)
		finally:
			os.close(secondary)

		output = b""

		while select.select([main], [], [], 0.5)[0]:
			try:
				chunk = os.read(main, 65536)
			except OSError:
				break

			if not chunk:
				break

			output += chunk

		os.close(main)

		return output.decode()

	def test_nothing_shows_when_stderr_is_not_a_terminal(self):
		result = self.bash('_lfrCodeViewStep "read"; _lfrCodeViewStep')

		self.assertEqual(0, result.returncode)
		self.assertEqual("", result.stderr)

	def test_the_start_shows_each_step_and_clears_the_line(self):
		self.commit({"a.txt": "a\n"}, "A")
		self.git("branch", "base")
		self.commit({"a.txt": "b\n"}, "B")
		write(os.path.join(self.repo, "a.txt"), "local\n")

		shown = self.stderr_in_a_terminal('LFR_CODE_VIEW_BASE=base lfrCodeView')
		steps = re.findall(r"lfrCodeView: ([^.]*)\.\.\.", strip(shown))

		self.assertEqual(
			[
				"1/3 find the base ref", "2/3 read the commits on top of base",
				"3/3 read the local changes (git status)", "read the files of the worktree"],
			steps)
		# The test has no controlling terminal, so the width check writes an error
		# after the steps: look for the clear right after the last step.
		self.assertIn(
			"read the files of the worktree..." + ESC + "[0m\r" + ESC + "[K", shown)


class OptionsTest(LfrCodeViewTestCase):

	def setUp(self):
		super().setUp()

		os.makedirs(os.path.join(self.repo, "sub"))
		self.commit({"sub/Foo.java": self.lines(30)}, "Files")

	def test_an_argument_is_a_file(self):
		result = self.bash(
			'_lfrCodeViewFiles() { echo "FILES $1 $2"; }; lfrCodeView -u Foo')

		self.assertEqual("FILES Foo 1", result.stdout.strip())

	def test_dash_a_takes_a_ticket(self):
		result = self.bash(
			'_lfrCodeViewFiles() { echo FILES; }; lfrCodeView -a lpd-1 </dev/null')

		self.assertNotIn("FILES", result.stdout)

	def test_a_path_that_exists_opens_at_once_at_its_lines(self):
		result = self.bash(
			'_lfrCodeViewFilePage() { echo "PAGE $1 $2 $3 $4"; return 1; }; '
			'cd sub && lfrCodeView Foo.java:10:15')

		self.assertEqual(
			"PAGE %s sub/Foo.java 10 15" % self.repo, result.stdout.strip())
		self.assertFalse(os.path.exists(os.path.join(self.root, "fzf.args")))

	def test_another_text_is_the_query_of_the_picker(self):
		result = self.bash("lfrCodeView Fo:3")

		self.assertEqual(0, result.returncode, result.stderr)

		args = read(os.path.join(self.root, "fzf.args")).splitlines()

		self.assertIn("--query=Fo", args)
		self.assertIn("--cycle", args)
		self.assertTrue(any(arg.startswith("--bind=click-footer:") for arg in args))
		self.assertIn(
			"--bind=enter:accept-non-empty,right:accept-non-empty,left:abort", args)
		self.assertEqual("sub/Foo.java\n", read(os.path.join(self.root, "fzf.input")))


def buttons(*keys):
	# The keys as _lfrCodeViewPrompt draws them: a yellow button with the keys,
	# then a grey button with the label.
	return "".join(
		" \x1b[1;30;43m %s \x1b[0;97;100m %s \x1b[0m" % tuple(key.split(" ", 1))
		for key in keys)


class EditorTest(LfrCodeViewTestCase):

	def editor(self, **variables):
		env = self.env()
		env.pop("EDITOR", None)
		env.pop("VISUAL", None)
		env.update(variables)

		result = subprocess.run(
			["bash", "-c", PRELUDE + "_lfrCodeViewEditor"],
			capture_output=True, cwd=self.repo, env=env, text=True, timeout=60)

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.rstrip("\n")

	def test_nano_gets_the_mouse(self):
		self.assertEqual("nano -m -L", self.editor())
		self.assertEqual(
			"/usr/bin/nano -m -L", self.editor(EDITOR="/usr/bin/nano"))
		self.assertEqual("nano -l -m -L", self.editor(EDITOR="nano -l"))

	def test_another_editor_stays_as_it_is(self):
		self.assertEqual("vim", self.editor(EDITOR="vim"))
		self.assertEqual("code -w", self.editor(EDITOR="nano", VISUAL="code -w"))


class FooterClickTest(LfrCodeViewTestCase):

	def click(self, word, count="3"):
		# fzf runs the action of the bind after "transform:" in a shell, with the
		# clicked word and the number of rows in the environment.
		bind = subprocess.run(
			["bash", "-c", PRELUDE + "_lfrCodeViewFooterClick"],
			capture_output=True, cwd=self.repo, env=self.env(), text=True,
			timeout=60).stdout.rstrip("\n")

		self.assertTrue(bind.startswith("click-footer:transform:"), bind)

		env = self.env()
		env.update({"FZF_CLICK_FOOTER_WORD": word, "FZF_MATCH_COUNT": count})

		return subprocess.run(
			["bash", "-c", bind[len("click-footer:transform:"):]],
			capture_output=True, env=env, text=True, timeout=60).stdout.strip()

	def test_a_button_does_what_its_key_does(self):
		self.assertEqual("up", self.click("↑"))
		self.assertEqual("up", self.click("up"))
		self.assertEqual("down", self.click("down"))
		self.assertEqual("accept", self.click("→|enter"))
		self.assertEqual("accept", self.click("view"))
		self.assertEqual("abort", self.click("esc|q"))
		self.assertEqual("abort", self.click("←|esc"))
		self.assertEqual("abort", self.click("back"))

	def test_view_does_nothing_with_no_row_and_other_words_do_nothing(self):
		self.assertEqual("", self.click("view", "0"))
		self.assertEqual("", self.click("type"))
		self.assertEqual("", self.click(""))


class PromptTest(LfrCodeViewTestCase):

	def prompt(self, *keys):
		result = subprocess.run(
			["bash", "-c", PRELUDE + '_lfrCodeViewPrompt "$@" </dev/null', "bash", *keys],
			capture_output=True, cwd=self.repo, env=self.env(), text=True, timeout=60)

		self.assertEqual(0, result.returncode, result.stderr)

		return result.stdout.rstrip("\n")

	def test_the_percent_comes_first(self):
		self.assertEqual(
			"?pB%pB\\%:-." + buttons("esc|b back", "q quit"),
			self.prompt("esc|b back", "q quit"))

	def test_a_key_that_does_not_fit_is_left_out(self):
		# Without a terminal the width is 80: the percent and 4 buttons of 16
		# columns with their gaps take 68 columns. A fifth key does not fit, but
		# the short key after it fits.
		keys = ["key%d %s" % (number, "x" * 7) for number in range(1, 6)]

		prompt = self.prompt(*keys + ["q quit"])

		self.assertEqual(
			"?pB%pB\\%:-." + buttons(*keys[:4] + ["q quit"]), prompt)


class ToolbarTest(LfrCodeViewTestCase):

	KEYS = ["esc|b back", "q quit", "x clear", "n next"]

	def setUp(self):
		super().setUp()

		self.file = os.path.join(self.tmp, "view.toolbar")
		self.events_file = os.path.join(self.root, "events")

		result = subprocess.run(
			["bash", "-c", PRELUDE + '_lfrCodeViewToolbarFile "$@" </dev/null', "bash",
			 self.file, *self.KEYS],
			capture_output=True, cwd=self.repo, env=self.env(), text=True, timeout=60)

		self.assertEqual(0, result.returncode, result.stderr)
		self.prompt = result.stdout.rstrip("\n")

	def resize(self, width, screen):
		# tmux runs the script with the width and the pane. The stub of tmux
		# prints the screen for capture-pane: the last row is the prompt of less.
		result = subprocess.run(
			["sh", self.file, str(width), "%9"], capture_output=True,
			env={**self.env(), "FAKE_EVENTS": self.events_file, "FAKE_SCREEN": screen},
			text=True, timeout=60)

		self.assertEqual(0, result.returncode, result.stderr)

		if not os.path.exists(self.events_file):
			return []

		return read(self.events_file).splitlines()

	def test_the_prompt_fits_the_width_of_now(self):
		# Without a terminal the width is 80, and all 4 keys fit.
		self.assertEqual("?pB%pB\\%:-." + buttons(*self.KEYS), self.prompt)
		self.assertEqual("80\n", read(self.file + ".width"))

	def test_a_new_width_gives_less_the_keys_that_fit(self):
		events = self.resize(30, "line 1\n1%  esc|b  back   q  quit   x  clear   n  next  ")

		self.assertEqual("tmux capture-pane -p -t %9", events[0])

		# A width of 30 has room for the percent, esc|b back, and q quit only. Each
		# Escape of the colors goes after Ctrl+V.
		parts = ("?pB%pB\\%:-." + buttons("esc|b back", "q quit")).split(ESC)
		sends = ["send -t %9 -l -- -P"] + ["send -t %9 -l -- " + parts[0]]

		for part in parts[1:]:
			sends += ["send -t %9 C-v Escape", "send -t %9 -l -- " + part]

		self.assertEqual(["tmux " + " ; ".join(sends + ["send -t %9 Enter"])], events[1:])
		self.assertEqual("30\n", read(self.file + ".width"))

	def test_a_cut_prompt_still_ends_with_a_key(self):
		# A narrow pane cuts the start of the prompt, but the end stays.
		events = self.resize(30, "lear   n  next  ")

		self.assertEqual(2, len(events))
		self.assertEqual("30\n", read(self.file + ".width"))

	def test_the_same_width_does_nothing(self):
		self.assertEqual([], self.resize(80, "1%  esc|b  back   n  next"))

	def test_a_prompt_of_less_does_nothing(self):
		# At / search, the bottom line is the search text, not the keys.
		# The script looks 10 times, as less can draw the line later.
		self.assertEqual(
			["tmux capture-pane -p -t %9"] * 10, self.resize(30, "line 1\n/search"))
		self.assertEqual("80\n", read(self.file + ".width"))


class HeaderTest(LfrCodeViewTestCase):

	def test_a_long_path_folds_to_rows_of_the_width(self):
		path = "modules/apps/" + "x" * 150 + "/Foo.java"

		result = self.bash(
			'_lfrCodeViewHeader rows.txt "${P}" </dev/null', {"P": path})

		self.assertEqual("3", result.stdout.strip(), result.stderr)

		rows = self.bash(
			"sed 's/\\x1b\\[[0-9;]*m//g' rows.txt").stdout.splitlines()

		# Without a terminal the width is 80, so each row has 79 characters.
		self.assertEqual([79, 79, len(path) - 158], [len(row) for row in rows])
		self.assertEqual(path, "".join(rows))


class CommitsTest(LfrCodeViewTestCase):

	def test_each_commit_starts_with_its_number_from_1_on_top(self):
		for name in ("a", "b", "c"):
			self.commit({name + ".txt": name}, "Add " + name)

		labels = [
			strip(line.split("\t", 1)[1])
			for line in self.bash("_lfrCodeViewCommits 50 ''").stdout.splitlines()]

		self.assertEqual(
			[" 1  Add c", " 2  Add b", " 3  Add a"],
			[label[:4] + label.rsplit("  ", 1)[1] for label in labels])

	def test_no_commit_writes_nothing(self):
		self.commit({"a.txt": "a"}, "Add a")

		self.assertEqual("", self.bash("_lfrCodeViewCommits 50 '' HEAD..HEAD").stdout)


class MoreCommitsTest(LfrCodeViewTestCase):

	def setUp(self):
		super().setUp()

		self.commit({"base.txt": "x"}, "Base")

	def add_commits(self, count, prefix="Change"):
		for number in range(1, count + 1):
			self.git(
				"commit", "-q", "--allow-empty", "-m", "%s %d" % (prefix, number))

	def run_picks(self, *picks, command="lfrCodeView"):
		"""Run lfrCodeView with a fake picker, and return the start value and the
		entries of each list."""

		cases = "".join(
			"	%d) %s ;;\n" % (
				number,
				"return 1" if pick == "LEAVE" else "printf '%%s\\n' '' '%s'" % pick)
			for number, pick in enumerate(picks, 1))

		result = self.bash(
			'_lfrCodeViewMainPick() {\n'
			'	echo x >>"${LFR_TEST_ROOT}/picks"\n'
			'	local n="$(grep -c . "${LFR_TEST_ROOT}/picks")"\n'
			'	printf "%s\n" "$4" "$1" >"${LFR_TEST_ROOT}/pick.${n}"\n'
			'	echo "${7}" >"${LFR_TEST_ROOT}/back.${n}"\n'
			'	case "${n}" in\n' + cases + '	*) return 1 ;;\n	esac\n}\n' + command)

		self.assertEqual(0, result.returncode, result.stderr)

		lists = []

		for number in range(1, len(picks) + 2):
			start, *entries = read(
				os.path.join(self.root, "pick.%d" % number)).splitlines()

			lists.append((start, [strip(line) for line in entries]))

		return lists

	def commits(self, entries):
		return [line for line in entries if line.startswith("commit:")]

	def test_master_loads_its_history_until_the_end(self):
		self.add_commits(119)

		first, second, third = self.run_picks("more-commits:50", "more-commits:100")

		self.assertEqual(
			[50, 100, 120],
			[len(self.commits(entries)) for _, entries in (first, second, third)])
		self.assertEqual(
			"more-commits:50\tmore    older commits   →|enter  50 more ", first[1][-1])
		self.assertTrue(second[1][-1].startswith("more-commits:100\t"))
		self.assertTrue(third[1][-1].endswith("  Base"), third[1][-1])
		self.assertIn("\t120  ", third[1][-1])
		self.assertIn("\t  1  ", self.commits(third[1])[0])
		self.assertEqual("more-commits:50", second[0])
		self.assertTrue(first[1][0].startswith("files\t"))
		self.assertFalse([line for line in first[1] if line.startswith("range\t")])

	def test_master_with_commits_on_top_of_upstream_keeps_the_branch_row(self):
		self.git("update-ref", "refs/remotes/upstream/master", "HEAD")
		self.add_commits(2)

		(_, entries), = self.run_picks()

		self.assertEqual(3, len(self.commits(entries)))
		self.assertIn("2 commit(s) on top of it", entries[1])

	def test_a_branch_loads_only_the_commits_on_top_of_the_base(self):
		self.git("checkout", "-q", "-b", "LPD-1-fix")
		self.add_commits(60)
		write(os.path.join(self.repo, "base.txt"), "changed")

		first, second = self.run_picks("more-commits:50")

		self.assertEqual(
			["files", "base", "local", "range"],
			[line.split("\t")[0] for line in first[1][:4]])
		self.assertEqual("local", first[0])
		self.assertIn("60 commit(s) on top of it", first[1][3])
		self.assertIn(" 10 more commits ", first[1][-1])
		self.assertEqual(first[1][:4], second[1][:4])
		self.assertEqual(60, len(self.commits(second[1])))
		self.assertTrue(second[1][-1].endswith("  Change 1"))

	def test_exactly_50_commits_have_no_more_row(self):
		self.git("checkout", "-q", "-b", "LPD-1-fix")
		self.add_commits(50)

		(_, entries), = self.run_picks()

		self.assertEqual(50, len(self.commits(entries)))
		self.assertTrue(entries[-1].startswith("commit:"))

	def test_a_branch_with_no_change_starts_on_the_base_row(self):
		self.git("checkout", "-q", "-b", "LPD-1-fix")

		(start, entries), = self.run_picks()

		self.assertEqual("base", start)
		self.assertEqual(["files", "base"], [line.split("\t")[0] for line in entries])

	def test_master_has_no_base_row(self):
		(_, entries), = self.run_picks()

		self.assertEqual(["files", "commit"], [re.split("[\t:]", line)[0] for line in entries])

	def test_a_branch_with_no_common_commit_has_no_base_row(self):
		self.git("checkout", "-q", "--orphan", "LPD-1-fix")
		self.git("commit", "-q", "-m", "Alone")

		(_, entries), = self.run_picks()

		self.assertFalse([line for line in entries if line.startswith("base\t")])

	def test_the_base_row_opens_the_older_commits_and_back_returns(self):
		self.add_commits(69, "Old")
		self.git("checkout", "-q", "-b", "LPD-1-fix")
		self.add_commits(2)

		# A commit that only master has must not show.
		self.git("checkout", "-q", "master")
		self.add_commits(1, "Only master")
		self.git("checkout", "-q", "LPD-1-fix")

		first, older, more, main = self.run_picks("base", "more-commits:50", "LEAVE")

		self.assertEqual(50, len(older[1]) - 1)
		self.assertTrue(older[1][0].endswith("  Old 69"), older[1][0])
		self.assertEqual(older[1][0].split("\t")[0], older[0])
		self.assertTrue(older[1][-1].startswith("more-commits:50\t"))
		self.assertEqual("more-commits:50", more[0])
		self.assertEqual(70, len(more[1]))
		self.assertTrue(more[1][-1].endswith("  Base"))
		self.assertEqual("base", main[0])
		self.assertEqual(first[1], main[1])
		self.assertEqual(
			["0", "1", "1", "0"],
			[
				read(os.path.join(self.root, "back.%d" % number)).strip()
				for number in range(1, 5)])

	def test_a_diff_of_an_older_commit_comes_back_to_the_older_commits(self):
		sha = self.git("rev-parse", "HEAD").strip()

		self.git("checkout", "-q", "-b", "LPD-1-fix")

		_, older, again, main = self.run_picks(
			"base", "commit:" + sha, "LEAVE",
			command="_lfrCodeViewPage() { return 0; }; lfrCodeView")

		self.assertEqual("commit:" + sha, again[0])
		self.assertEqual(older[1], again[1])
		self.assertEqual("base", main[0])

	def test_q_in_a_diff_of_an_older_commit_ends_it(self):
		sha = self.git("rev-parse", "HEAD").strip()

		self.git("checkout", "-q", "-b", "LPD-1-fix")

		with self.assertRaises(FileNotFoundError):
			self.run_picks(
				"base", "commit:" + sha,
				command="_lfrCodeViewPage() { return 1; }; lfrCodeView")

	def test_left_goes_back_only_from_a_list_in_a_list(self):
		script = '_lfrCodeViewMainPick "commit:a\tA" "${PWD}" true "" "" "" '

		for back in ("0", "1"):
			self.bash(script + back)

			args = read(os.path.join(self.root, "fzf.args"))

			self.assertEqual(back == "1", "--bind=left:transform:" in args)
			self.assertEqual(back == "1", " back " in args)
			self.assertEqual(back == "0", " quit " in args)

	def test_dash_a_loads_more(self):
		self.add_commits(55, "LPD-7 Change")

		first, second = self.run_picks("more-commits:50", command="lfrCodeView -a LPD-7")

		self.assertIn("older commits", first[1][-1])
		self.assertEqual(55, len(self.commits(second[1])))

	def pick(self, query, start):
		"""Return the list of fzf with 100 commits loaded, and the row of the cursor."""

		self.bash(
			'_lfrCodeViewMainPick "$(_lfrCodeViewCommits 100 "" HEAD)" "${PWD}" true '
			'"${START}" "${QUERY}"',
			{"QUERY": query, "START": start})

		listed = strip(read(os.path.join(self.root, "fzf.input"))).splitlines()
		args = read(os.path.join(self.root, "fzf.args"))
		row = int(re.search(r"start:pos\((\d+)\)", args).group(1))

		return listed, listed[row - 1]

	def test_the_cursor_starts_on_the_first_new_commit(self):
		self.add_commits(120)

		_, line = self.pick("", "more-commits:50")

		self.assertIn("\t 51  ", line)

	def test_a_search_with_no_new_match_keeps_the_cursor_on_the_more_row(self):
		self.add_commits(120)

		listed, line = self.pick("Change 120", "more-commits:50")

		self.assertEqual(2, len(listed))
		self.assertTrue(line.startswith("more-commits:100\t"))


class WatcherTest(LfrCodeViewTestCase):

	def setUp(self):
		super().setUp()

		self.view = os.path.join(self.root, "diff.view")
		self.events_file = os.path.join(self.root, "events")

		write(self.view, "".join(line + "\n" for line in [
			"commit abc", " a.txt | 2 +-", " b.txt | 1 +",
			ESC + "[1mdiff --git a/a.txt b/a.txt" + ESC + "[m", "--- a/a.txt", "+++ b/a.txt",
			"@@ -1,2 +1,2 @@", "     1 \tone", "     2 +two",
			"diff --git a/b.txt b/b.txt", "--- /dev/null", "+++ b/b.txt", "@@ -0,0 +1 @@",
			"     1 +bee"]))

	def watch(self, screen):
		# The stub of tmux prints the screen for capture-pane. The last row is the
		# prompt of less.
		process = subprocess.Popen(
			["bash", "-c", PRELUDE + 'perl "$(_lfrCodeViewWatcher)" "${VIEW}" %9'], cwd=self.repo,
			env={**self.env(), "FAKE_EVENTS": self.events_file, "FAKE_SCREEN": screen + "\nline 1",
				 "VIEW": self.view})
		self.addCleanup(process.kill)

		for _ in range(50):
			if os.path.exists(self.events_file) and "@lfr_code_view_file" in read(self.events_file):
				break

			time.sleep(0.1)

		os.remove(self.view)
		process.wait(timeout=5)

		return [line for line in read(self.events_file).splitlines() if "capture-pane" not in line]

	def test_the_title_is_the_file_of_the_first_whole_line_of_the_screen(self):
		self.assertEqual(
			["tmux set -p -t %9 @lfr_code_view_file b.txt",
			 "tmux set -p -t %9 -u @lfr_code_view_file"],
			self.watch("+++ b/b.txt\n@@ -0,0 +1 @@"))

	def test_a_tab_counts_as_the_spaces_that_less_shows(self):
		self.assertEqual(
			"tmux set -p -t %9 @lfr_code_view_file a.txt", self.watch("     1  one")[0])

	def test_the_rows_of_the_commit_message_belong_to_the_first_file(self):
		self.assertEqual(
			"tmux set -p -t %9 @lfr_code_view_file a.txt", self.watch("commit abc\n a.txt | 2 +-")[0])

	def test_a_wrapped_row_on_top_belongs_to_the_line_before(self):
		# The first row is the end of the last line of a.txt.
		self.assertEqual(
			"tmux set -p -t %9 @lfr_code_view_file a.txt",
			self.watch("wo end of a long line\ndiff --git a/b.txt b/b.txt")[0])


class MarkerTest(LfrCodeViewTestCase):
	"""The perl script that colors the marked words of a view."""

	def setUp(self):
		super().setUp()

		self.raw = os.path.join(self.root, "raw")
		self.shown = os.path.join(self.root, "shown")
		self.events_file = os.path.join(self.root, "events")

		write(self.raw, "int alpha = beta + alphaBeta;\n" + ESC + "[32m+alpha;" + ESC + "[m\n")

	def run_mark(self, *args, **env):
		result = self.bash(
			'perl "$(_lfrCodeViewMarker)" "${RAW}" "${SHOWN}" "${SHOWN}.marks" ' +
			" ".join(shlex.quote(arg) for arg in args),
			{"FAKE_EVENTS": self.events_file, "RAW": self.raw, "SHOWN": self.shown, **env})

		self.assertEqual(0, result.returncode, result.stderr)

		# With s and x, the script writes the view in the background.
		return self.view() if os.path.exists(self.shown) else None

	def view(self):
		# Each line of the view ends with a filler code (ESC [ 0...0 m), so the
		# marks do not change the length of the line.
		return unfill(read(self.shown))

	def test_render_with_no_marks_copies_the_view(self):
		self.assertEqual(read(self.raw), self.run_mark("render"))

	def test_each_word_gets_its_color_and_only_whole_words_match(self):
		self.run_mark("add", "alpha")

		shown = self.run_mark("add", "beta")

		self.assertEqual(
			"int " + ESC + "[30;107malpha" + ESC + "[0m = " + ESC + "[30;43mbeta" + ESC +
			"[0m + alphaBeta;\n" + ESC + "[32m+" + ESC + "[30;107malpha" + ESC + "[0m" + ESC +
			"[32m;" + ESC + "[m\n",
			shown)
		self.assertEqual("next=2\n0\talpha\n1\tbeta\n", read(self.shown + ".marks"))

	def test_a_second_add_removes_the_mark_and_the_next_word_gets_a_new_color(self):
		self.run_mark("add", "alpha")
		self.run_mark("add", "beta")
		self.run_mark("add", "alpha")

		shown = self.run_mark("add", "alphaBeta")

		self.assertEqual("next=3\n1\tbeta\n2\talphaBeta\n", read(self.shown + ".marks"))
		self.assertIn(ESC + "[30;42malphaBeta" + ESC + "[0m;", shown)
		self.assertIn("int alpha = ", shown)

	def test_no_color_comes_twice_until_the_list_ends_and_then_marked_colors_are_skipped(self):
		write(self.raw, read(self.raw) + " ".join("word%d" % number for number in range(17)) + "\n")

		for number in range(17):
			self.run_mark("add", "word%d" % number)
			self.run_mark("add", "word%d" % number)

		self.assertEqual("next=17\n", read(self.shown + ".marks"))

		# The list starts again, and skips color 0 and 1 of the marked words.
		write(self.shown + ".marks", "next=17\n0\talpha\n1\tbeta\n")

		self.run_mark("add", "alphaBeta")

		self.assertEqual(
			"next=20\n0\talpha\n1\tbeta\n2\talphaBeta\n", read(self.shown + ".marks"))

	def test_clear_removes_all_the_marks(self):
		self.run_mark("add", "alpha")

		self.assertEqual(read(self.raw), self.run_mark("clear"))
		self.assertEqual("next=0\n", read(self.shown + ".marks"))

	def reload(self, *keys):
		# The lines keep their length (the filler), so R alone keeps the place.
		return ["tmux send -t %9 R", *keys]

	def jump(self, *keys):
		# = shows the line of the jump target (less -P=), and Ng goes back to it after R.
		return ["tmux send -t %9 =", "tmux capture-pane -p -t %9", "tmux send -t %9 R",
				"tmux send -t %9 -l 42g", "tmux send -t %9 C-l", *keys]

	def wait_for_events(self, count):
		# less runs the script of s and x, so the script goes on in the background.
		for _ in range(50):
			if os.path.exists(self.events_file) and len(read(self.events_file).splitlines()) >= count:
				break

			time.sleep(0.1)

		return read(self.events_file).splitlines()

	def test_add_makes_tmux_reload_less_at_the_same_line_and_search_the_marks(self):
		screen = {"FAKE_SCREEN": "int alpha\nline 42  (press RETURN)"}

		self.run_mark("add", "alpha", "%9", **screen)
		self.run_mark("add", "beta", "%9", **screen)
		self.run_mark("add", "alpha", "%9", **screen)
		self.run_mark("add", "beta", "%9", **screen)

		self.assertEqual(
			[LIST_BUFFERS] +
			self.reload("tmux send -t %9 / C-k", "tmux send -t %9 -l -- \\balpha\\b",
						"tmux send -t %9 Enter Escape u") +
			[LIST_BUFFERS] +
			self.reload("tmux send -t %9 / C-k", "tmux send -t %9 -l -- \\balpha\\b|\\bbeta\\b",
						"tmux send -t %9 Enter Escape u") +
			[LIST_BUFFERS] +
			self.reload("tmux send -t %9 / C-k", "tmux send -t %9 -l -- \\bbeta\\b",
						"tmux send -t %9 Enter Escape u") +
			[LIST_BUFFERS] +
			self.reload("tmux send -t %9 Escape U"),
			read(self.events_file).splitlines())

	def test_with_no_line_on_the_screen_the_reload_does_not_move(self):
		self.write_full_line()
		self.run_mark("add", "alpha", "%9")

		self.assertNotIn("tmux send -t %9 -l 42g", read(self.events_file).splitlines())
		self.assertEqual("tmux send -t %9 R", read(self.events_file).splitlines()[3])

	def write_full_line(self):
		# Each alpha takes about 20 bytes of the filler of its line.
		write(self.raw, "x\n" + "alpha " * 10 + "\n")

	def test_a_full_line_makes_the_reload_go_back_to_the_line(self):
		self.write_full_line()
		self.run_mark("add", "alpha", "%9", FAKE_SCREEN="line 42  (press RETURN)")

		self.assertEqual([LIST_BUFFERS] + self.jump(
			"tmux send -t %9 / C-k", "tmux send -t %9 -l -- \\balpha\\b",
			"tmux send -t %9 Enter Escape u"), read(self.events_file).splitlines())

	def test_each_line_keeps_its_length_with_marks(self):
		self.run_mark("render")
		before = [len(line) for line in read(self.shown).splitlines()]

		self.run_mark("add", "alpha")
		self.run_mark("add", "beta")

		self.assertEqual(before, [len(line) for line in read(self.shown).splitlines()])
		self.assertNotEqual(unfill(read(self.shown)), read(self.raw))

	def test_clear_in_tmux_reloads_less_at_the_same_line(self):
		self.run_mark("add", "alpha")
		self.run_mark("clear", TMUX_PANE="%9", FAKE_SCREEN="line 42  (press RETURN)")

		self.assertEqual(self.reload("tmux send -t %9 Escape U"), self.wait_for_events(2))
		self.assertEqual("next=0\n", read(self.shown + ".marks"))

	def test_buffer_marks_the_selected_text_in_the_pane_of_the_view(self):
		self.run_mark("buffer", FAKE_BUFFER=" alpha\n", TMUX_PANE="%9", FAKE_SCREEN="line 42")

		self.assertEqual(
			[LIST_BUFFERS, "tmux show-buffer -b buffer1"] + self.reload(
				"tmux send -t %9 / C-k", "tmux send -t %9 -l -- \\balpha\\b",
				"tmux send -t %9 Enter Escape u"),
			self.wait_for_events(6))
		self.assertEqual("next=1\nbuffer=buffer1 100\n0\talpha\n", read(self.shown + ".marks"))

	def test_buffer_from_tmux_reloads_the_pane_that_tmux_gives(self):
		self.run_mark("render")
		self.run_mark("buffer", "", "%7", FAKE_BUFFER="alpha", FAKE_SCREEN="line 42")

		self.assertIn("tmux send -t %7 R", self.wait_for_events(6))
		self.assertIn("0\talpha\n", read(self.shown + ".marks"))

	def test_added_in_a_view_with_no_hunk_does_nothing(self):
		self.run_mark("render")
		before = read(self.shown)

		self.run_mark("added", "", "%9")
		time.sleep(0.3)

		self.assertEqual("next=0\n", read(self.shown + ".marks"))
		self.assertEqual(before, read(self.shown))
		self.assertFalse(os.path.exists(self.events_file))

	def test_buffer_of_more_than_one_line_marks_nothing(self):
		self.run_mark("render")
		self.run_mark("buffer", FAKE_BUFFER="alpha\nbeta", TMUX_PANE="%9")

		self.assertEqual(
			[LIST_BUFFERS, "tmux show-buffer -b buffer1"], read(self.events_file).splitlines())
		self.assertEqual("next=0\n", read(self.shown + ".marks"))

	def test_buffer_on_a_marked_word_removes_its_mark(self):
		self.run_mark("render")
		self.run_mark("buffer", FAKE_BUFFER="alpha", TMUX_PANE="%9")
		self.wait_for_events(6)

		self.run_mark("buffer", FAKE_BUFFER="alpha", FAKE_BUFFER_ID="buffer2 101", TMUX_PANE="%9")

		self.assertEqual(
			"next=1\nbuffer=buffer2 101\n", self.wait_for_marks("next=1\nbuffer=buffer2 101\n"))
		self.assertEqual(unfill(read(self.raw)), self.view())

	def test_buffer_that_a_mark_used_marks_nothing(self):
		self.run_mark("render")
		self.run_mark("add", "alpha", "%9")
		marks = read(self.shown + ".marks")
		open(self.events_file, "w").close()

		self.run_mark("buffer", FAKE_BUFFER="alpha", TMUX_PANE="%9")

		used = [LIST_BUFFERS, "tmux show-buffer -b buffer1"]

		self.assertEqual(used, self.wait_for_events(2))
		time.sleep(0.3)
		self.assertEqual(used, read(self.events_file).splitlines())
		self.assertEqual(marks, read(self.shown + ".marks"))

	def wait_for_marks(self, text):
		for _ in range(50):
			if read(self.shown + ".marks") == text:
				break

			time.sleep(0.1)

		time.sleep(0.2)

		return read(self.shown + ".marks")

	def test_a_part_of_a_word_marks_nothing(self):
		self.run_mark("render")
		self.run_mark("add", "alph", "%9")

		self.assertEqual("next=0\n", read(self.shown + ".marks"))
		self.assertEqual([LIST_BUFFERS], read(self.events_file).splitlines())

	def write_diff(self):
		red, green, reset = ESC + "[31m", ESC + "[32m", ESC + "[m"
		lines = [
			"diff --git a/a.txt b/a.txt", ESC + "[1m--- a/a.txt" + reset, "+++ b/a.txt",
			"@@ -1,3 +1,3 @@", " one", red + "-two" + reset, green + "+TWO" + reset, " three",
			"diff --git a/b.txt b/b.txt", "--- a/b.txt", "+++ b/b.txt", "@@ -1,2 +1,1 @@",
			red + "-gone" + reset, " kept"]
		write(self.raw, "".join(line + "\n" for line in lines))

		return lines

	def test_added_hides_the_removed_lines_of_the_hunks_and_a_second_added_shows_them(self):
		lines = self.write_diff()
		self.run_mark("render")

		self.run_mark("added")
		shown = self.wait_for_file(lambda: "added=1" in read(self.shown + ".marks"))

		self.assertEqual(
			"".join(line + "\n" for line in lines[:5] + lines[6:12] + lines[13:]), undecorate(shown))

		self.run_mark("added")
		shown = self.wait_for_file(lambda: "added" not in read(self.shown + ".marks"))

		self.assertEqual(read(self.raw), undecorate(shown))

	def test_a_line_of_a_hunk_starts_with_its_new_line_and_the_hunk_shows_the_path(self):
		self.write_diff()
		self.run_mark("render")

		number = ESC + "[2;37m{:>6}" + ESC + "[0m "

		self.assertEqual(
			["@@ -1,3 +1,3 @@ " + ESC + "[1ma.txt" + ESC + "[22m",
			 number.format(1) + " one", number.format("") + ESC + "[31m-two" + ESC + "[m",
			 number.format(2) + ESC + "[32m+TWO" + ESC + "[m", number.format(3) + " three"],
			self.view().splitlines()[3:8])
		self.assertEqual(
			["@@ -1,2 +1,1 @@ " + ESC + "[1mb.txt" + ESC + "[22m",
			 number.format("") + ESC + "[31m-gone" + ESC + "[m", number.format(1) + " kept"],
			self.view().splitlines()[11:])

	def test_added_keeps_the_marks(self):
		self.write_diff()
		self.run_mark("add", "kept")

		self.run_mark("added")
		self.wait_for_file(lambda: "added=1" in read(self.shown + ".marks"))
		self.run_mark("render")

		self.assertEqual("next=1\nadded=1\n0\tkept\n", read(self.shown + ".marks"))
		self.assertIn(" " + ESC + "[30;107mkept" + ESC + "[0m\n", self.view())
		self.assertNotIn("gone", self.view())

	def test_added_in_tmux_reloads_less_at_the_same_raw_line(self):
		self.write_diff()
		self.run_mark("render")

		# The raw line 8 (" three") is the line 7 when the line 6 ("-two") is hidden.
		self.run_mark("added", TMUX_PANE="%9", FAKE_SCREEN="line 8  (press RETURN)")

		self.assertEqual(
			["tmux send -t %9 =", "tmux capture-pane -p -t %9", "tmux send -t %9 R",
			 "tmux send -t %9 -l 7g", "tmux send -t %9 C-l"],
			self.wait_for_events(5))

		os.remove(self.events_file)

		# In the view with no removed lines, the line 6 is "+TWO": the line 7 of the full view.
		self.run_mark("added", TMUX_PANE="%9", FAKE_SCREEN="line 6  (press RETURN)")

		self.assertEqual("tmux send -t %9 -l 7g", self.wait_for_events(5)[3])

		os.remove(self.events_file)

		# A removed line goes to the first line after it: "-two" (6) goes to "+TWO" (6).
		self.run_mark("added", TMUX_PANE="%9", FAKE_SCREEN="line 6  (press RETURN)")

		self.assertEqual("tmux send -t %9 -l 6g", self.wait_for_events(5)[3])

	def test_the_edit_map_reads_the_view_with_the_removed_lines_hidden(self):
		self.write_diff()
		self.run_mark("added")
		self.wait_for_file(lambda: "added=1" in read(self.shown + ".marks"))

		at = self.bash(
			'awk -v t=7 -f "$(_lfrCodeViewDiffMap)" "${SHOWN}"', {"SHOWN": self.shown}).stdout

		self.assertEqual("a.txt\t3\n", at)

	def test_the_edit_map_reads_the_view_with_the_line_numbers(self):
		self.write_diff()
		self.run_mark("render")

		at = self.bash(
			'awk -v t=8 -f "$(_lfrCodeViewDiffMap)" "${SHOWN}"', {"SHOWN": self.shown}).stdout

		self.assertEqual("a.txt\t3\n", at)

	def wait_for_file(self, ready):
		for _ in range(50):
			if os.path.exists(self.shown + ".marks") and ready():
				break

			time.sleep(0.1)

		time.sleep(0.2)

		return self.view()

	def test_render_and_clear_do_not_call_tmux(self):
		self.run_mark("add", "alpha")
		self.run_mark("render")
		self.run_mark("clear")

		self.assertFalse(os.path.exists(self.events_file))


class PageTest(LfrCodeViewTestCase):
	"""The diff view and the file view, with the stub less."""

	def setUp(self):
		super().setUp()

		self.sha = self.commit({"a.txt": self.lines(3)}, "A")

	def page(self, code):
		return self.bash(
			'_lfrCodeViewPage "commit:${SHA}" ""', {"FAKE_LESS_EXIT": str(code), "SHA": self.sha})

	def test_return_codes(self):
		self.assertEqual(0, self.page(98).returncode)
		self.assertEqual(3, self.page(111).returncode)
		self.assertEqual(1, self.page(0).returncode)

	def test_less_opens_the_diff_as_a_file_and_deletes_it_after(self):
		self.page(98)

		log = read(os.path.join(self.root, "less.log"))

		self.assertIn("DIFFLINES ", log)
		self.assertIn("TOP " + self.repo, log)
		self.assertIn("EDITOR " + os.path.join(self.stubs, "fakeeditor"), log)
		self.assertEqual(
			[], [name for name in os.listdir(self.tmp) if ".diff." in name and not name.endswith("lesskey")])

		keys = read(os.path.join(self.tmp, "lfr-code-view.tester.diff.lesskey"))

		# The path of the script comes in the environment: in a # command less reads
		# "." as a prompt character.
		self.assertIn("v set-mark z\\#^Psh \"${LFR_CODE_VIEW_EDIT}\" %lt\\r'z\n", keys)
		self.assertIn("o quit o\n", keys)

	def test_the_keys_are_on_the_bottom_line(self):
		self.page(98)

		log = read(os.path.join(self.root, "less.log"))
		diff = read(os.path.join(self.root, "less.log.file")).splitlines()

		# Without a terminal the width is 80: x and the keys of less after it do
		# not fit, but n does.
		self.assertIn(
			"ARG -P?pB%pB\\%:-." + buttons(
				"esc|b back", "v edit", "q quit", "o open", "a added", "s mark",
				"n next") + "\n",
			log)
		self.assertIn("commit " + self.sha, diff[0])

	def test_a_pane_of_105_columns_shows_s_and_x(self):
		self.bash(
			'_lfrCodeViewWidth() { echo 105; }; _lfrCodeViewPage "commit:${SHA}" ""',
			{"FAKE_LESS_EXIT": "98", "SHA": self.sha})

		self.assertIn(
			"ARG -P?pB%pB\\%:-." + buttons(
				"esc|b back", "v edit", "q quit", "o open", "a added", "s mark",
				"x clear", "/ search", "n next") + "\n",
			read(os.path.join(self.root, "less.log")))

	def events(self, script, tmux_pane="%9"):
		# The pane option of tmux is set while less or fzf runs, and only in tmux.
		events = os.path.join(self.root, "events")
		extra = {"FAKE_EVENTS": events, "FAKE_LESS_EXIT": "98", "SHA": self.sha}

		if tmux_pane:
			extra["TMUX_PANE"] = tmux_pane

		self.assertEqual(0, self.bash(script, extra).returncode)

		return read(events).splitlines()

	def view_events(self, script):
		events = self.events(script)
		mark = events[1].rsplit(" ", 1)[-1]

		self.assertTrue(mark.startswith(os.path.join(self.tmp, "lfr-code-view.tester.")), mark)
		self.assertTrue(mark.endswith(".mark"), mark)
		self.assertEqual(
			["tmux set -p -t %9 @lfr_code_view_view 1",
			 "tmux set -p -t %9 @lfr_code_view_mark " + mark,
			 "tmux set -p -t %9 @lfr_code_view_toolbar " + mark[:-len(".mark")] + ".toolbar",
			 "less",
			 "tmux set -p -u -t %9 @lfr_code_view_view",
			 "tmux set -p -u -t %9 @lfr_code_view_mark",
			 "tmux set -p -u -t %9 @lfr_code_view_toolbar"],
			events)

	def test_the_view_options_are_set_while_less_shows_a_diff(self):
		self.view_events('_lfrCodeViewPage "commit:${SHA}" ""')

	def test_the_view_options_are_set_while_less_shows_a_file(self):
		self.view_events('_lfrCodeViewFilePage "${PWD}" a.txt 2 3')

	def test_diff_page_shows_the_marks_and_the_edit_reads_the_diff(self):
		write(os.path.join(self.repo, "a.txt"), "line 1\nline 2\nline 3\nline 33\n")
		self.git("commit", "-q", "-am", "B")

		result = self.bash(
			'_lfrCodeViewPage "commit:$(git rev-parse HEAD)" ""',
			{"FAKE_LESS_EXIT": "98", "FAKE_LESS_MARK": "33"})

		self.assertEqual(0, result.returncode, result.stderr)

		log = read(os.path.join(self.root, "less.log"))
		diff = [line for line in log.splitlines() if line.startswith("ARG ")][-1][4:]
		marked = read(os.path.join(self.root, "less.log.marked"))

		self.assertTrue(diff.endswith(".view"), diff)
		self.assertIn("MARK " + diff + ".mark\n", log)
		# The edit script reads the view: with a, the view has no removed lines.
		self.assertIn("DIFF " + diff + "\n", log)
		self.assertNotIn(".view", [line for line in log.splitlines() if line.startswith("EDIT")][0])

		# The added line is green: the color of the line comes back after the
		# word.
		self.assertIn(
			ESC + "[32mline " + ESC + "[30;107m33" + ESC + "[0m" + ESC + "[32m" + ESC + "[m\n", marked)

		keys = read(os.path.join(self.tmp, "lfr-code-view.tester.diff.lesskey"))

		self.assertIn('s noaction \\#^Psh "${LFR_CODE_VIEW_MARK}" buffer\\r\n', keys)
		self.assertIn('x noaction \\#^Psh "${LFR_CODE_VIEW_MARK}" clear\\r\n', keys)
		self.assertIn('a noaction \\#^Psh "${LFR_CODE_VIEW_MARK}" added\\r\n', keys)

	def test_file_page_keeps_the_marks_after_an_edit(self):
		result = self.bash(
			'_lfrCodeViewFilePage "${PWD}" a.txt',
			{"FAKE_LESS_EDIT": "line 2 again", "FAKE_LESS_EXIT": "98", "FAKE_LESS_MARK": "2"})

		self.assertEqual(0, result.returncode, result.stderr)

		edited = read(os.path.join(self.root, "less.log.edited")).splitlines()

		self.assertEqual(
			"\033[2m     4\033[0m \033[1;32m+\033[0mline \033[30;107m2\033[0m again", edited[4])
		self.assertIn(
			'x noaction \\#^Psh "${LFR_CODE_VIEW_MARK}" clear\\r\n',
			read(os.path.join(self.tmp, "lfr-code-view.tester.file.lesskey")))

	def test_the_list_option_is_set_while_fzf_runs(self):
		self.assertEqual(
			["tmux set -p -t %9 @lfr_code_view_list 1", "fzf",
			 "tmux set -p -u -t %9 @lfr_code_view_list"],
			self.events('_lfrCodeViewFzf </dev/null; true'))

	def test_outside_tmux_no_option_is_set(self):
		self.assertEqual(["less"], self.events('_lfrCodeViewPage "commit:${SHA}" ""', None))

	def test_v_opens_the_first_line_when_less_does_not_know_the_line(self):
		# In a file shorter than the jump line (-j.25), %lj is "?". The view has
		# 1 row of path on top, so line 6 of less is line 5 of the file.
		self.bash('_lfrCodeViewFilePage "${PWD}" a.txt 2 3', {"FAKE_LESS_EXIT": "98"})

		keys = read(os.path.join(self.tmp, "lfr-code-view.tester.file.lesskey"))
		command = keys.split("\\#^P", 1)[1].split("\\r", 1)[0]

		for jump, line in (("?", "+1"), ("6", "+5"), ("1", "+1")):
			env = self.env()
			env.update({
				"LFR_CODE_VIEW_EDITOR": os.path.join(self.stubs, "fakeeditor"),
				"LFR_CODE_VIEW_PATH": "a.txt", "LFR_CODE_VIEW_RENDER": os.devnull})

			subprocess.run(
				["sh", "-c", command.replace("%lj", jump)], check=True, cwd=self.repo,
				env=env, timeout=60)

			self.assertEqual(line + " a.txt\n", read(os.path.join(self.root, "editor.log")), jump)

	def test_file_page(self):
		result = self.bash(
			'_lfrCodeViewFilePage "${PWD}" a.txt 2 3', {"FAKE_LESS_EXIT": "98"})

		self.assertEqual(0, result.returncode, result.stderr)

		log = read(os.path.join(self.root, "less.log"))

		# The path takes 1 row on top, so line 2 is line 3 of less. less opens a
		# numbered copy, so it knows the size and shows the percent.
		self.assertIn("ARG --header=1", log)
		self.assertIn("ARG +3g", log)
		self.assertIn(
			"ARG -P?pB%pB\\%:-." + buttons(
				"esc|b back", "v edit", "q quit", "s mark", "x clear", "/ search") +
			"\n",
			log)

		view = read(os.path.join(self.root, "less.log.file")).splitlines()

		self.assertEqual(ESC + "[7ma.txt" + ESC + "[0m", view[0])
		self.assertIn("line 2", view[2])
		self.assertEqual(
			[], [name for name in os.listdir(self.tmp) if ".view." in name])

		keys = read(os.path.join(self.tmp, "lfr-code-view.tester.file.lesskey"))

		self.assertIn(
			"v set-mark z\\#^Pl=\"%lj\"; [ \"$l\" -gt 1 ] 2>/dev/null || l=2; "
			"${LFR_CODE_VIEW_EDITOR} +$((l - 1)) "
			"\"${LFR_CODE_VIEW_PATH}\"; sh \"${LFR_CODE_VIEW_RENDER}\"\\rR'z\n",
			keys)


	def test_file_page_marks_the_uncommitted_lines_again_after_an_edit(self):
		write(os.path.join(self.repo, "a.txt"), "line 1\nchanged\nline 3\n")

		result = self.bash(
			'_lfrCodeViewFilePage "${PWD}" a.txt', {"FAKE_LESS_EDIT": "added", "FAKE_LESS_EXIT": "98"})

		self.assertEqual(0, result.returncode, result.stderr)

		# The stub less is in the top of the worktree, as the real less is: the
		# editor of v gets the path from there.
		view = [strip(line) for line in read(os.path.join(self.root, "less.log.file")).splitlines()]
		edited = [
			strip(line) for line in read(os.path.join(self.root, "less.log.edited")).splitlines()]

		self.assertEqual(["     1  line 1", "     2 ~changed", "     3  line 3"], view[1:])
		self.assertEqual(
			["     1  line 1", "     2 ~changed", "     3  line 3", "     4 +added"], edited[1:])
		self.assertEqual(
			[], [name for name in os.listdir(self.tmp) if ".view." in name])


@unittest.skipUnless(shutil.which("less"), "less is not installed")
class RealLessTest(LfrCodeViewTestCase):
	"""Press v in a real less, in a pseudo terminal of 100 x 30."""

	def run_in_pty(self, script, keys):
		env = self.env(stubs=False)

		env["PATH"] = self.stubs + "-none:" + env["PATH"]
		env.pop("PAGER", None)

		pid, fd = pty.fork()

		if pid == 0:
			os.chdir(self.repo)
			os.execve("/bin/bash", ["bash", "-c", PRELUDE + script], env)

		fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))

		output = b""

		for key in keys:
			output += self.drain(fd, 1.0)
			os.write(fd, key)

		output += self.drain(fd, 2.0)
		os.waitpid(pid, 0)
		os.close(fd)

		return output.decode(errors="replace")

	def drain(self, fd, seconds):
		output = b""
		end = time.time() + seconds

		while time.time() < end:
			ready, _, _ = select.select([fd], [], [], 0.1)

			if ready:
				try:
					output += os.read(fd, 65536)
				except OSError:
					break

		return output

	def editor_log(self):
		path = os.path.join(self.root, "editor.log")

		return read(path).strip() if os.path.exists(path) else ""

	def test_v_in_a_diff_edits_the_file_at_the_first_change(self):
		self.commit({"a.txt": self.lines(20)}, "Base")
		sha = self.commit(
			{"a.txt": self.lines(20).replace("line 12\n", "line 12\nnew\n")}, "Change")

		self.run_in_pty('_lfrCodeViewPage "commit:%s" ""' % sha, [b"v", b"q"])

		self.assertEqual(
			"+10 " + os.path.join(self.repo, "a.txt"), self.editor_log())

	def test_v_in_a_file_edits_at_the_line(self):
		self.commit({"a.txt": self.lines(200)}, "Base")

		self.run_in_pty('_lfrCodeViewFilePage "${PWD}" a.txt 100 100', [b"v", b"q"])

		# -j.25 puts the line 100 at a quarter of the screen, and %lj is that line.
		self.assertEqual("+100 a.txt", self.editor_log())


if __name__ == "__main__":
	unittest.main()
