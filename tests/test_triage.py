#!/usr/bin/env python3
"""Logic tests of LfrPulls/triage/triage.py, on fake data only.

triage.py selects a reviewer for each open pull of the team repository, and the
apply mode writes the assignment, the label, the comment, and the Jira assignee.
A logic bug gives the review to the wrong person or posts a wrong comment. No
test calls GitHub, Jira, or git. Each test replaces gh_get, gh_write, jira,
subprocess.run, and urlopen with fakes. The cache and the configuration go to a
temporary folder.

- compute_loads and total_load: LGTM, feedback, and ci:forward comments count
  as reviews. The other ci: commands, "Superseded by", and the assignment
  message do not count. A superseded pull counts as a review. The weight cap
  works. A reviewed pull that is still assigned counts only as completed.
- normalize, classify, score_pool, find_supersede, and build_comment.
- plan: the order (oldest first), the balance in one plan, the exclusions, and
  the plan.json. A rotation pick gets no comment.
- apply: no comment for a self assignment or a rotation assignment, and the
  writes with --print-only.
- fit: best, good, ok, no-role, ?, and the cache.
- parse_time, load_config, cache_read, and cache_write.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_triage.py
"""

import argparse
import contextlib
import datetime
import importlib.util
import io
import json
import math
import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True

for _name in list(os.environ):
	if _name.startswith("GIT_"):
		del os.environ[_name]

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or
	"/media/georgelpop/Data/liferay/repos/lfrTools")
TRIAGE = os.path.join(LFRTOOLS, "LfrPulls", "triage", "triage.py")

REPO = "team/liferay-portal"
UPSTREAM = "liferay/liferay-portal"
UPSTREAM_SHA = "u" * 40
MERGE_BASE = "b" * 40

ROLES = {"back": ["alice", "bob"], "front": ["carol"]}

CONFIG_YAML = """\
repos:
  team/liferay-portal:
    upstream: liferay/liferay-portal
    master_clone: ~/no-clone
    backend: [alice, bob]
    frontend: [carol]
    jira:
      alice: acc-a
      bob: acc-b
"""


def load():
	spec = importlib.util.spec_from_file_location("lfr_triage", TRIAGE)
	module = importlib.util.module_from_spec(spec)

	spec.loader.exec_module(module)

	return module


triage = load()


def ago(days):
	moment = triage.NOW - datetime.timedelta(days=days)

	return moment.isoformat().replace("+00:00", "Z")


def rest_pull(number, author, created=1.0, updated=0.5, title="", body=""):
	return {
		"body": body,
		"created_at": ago(created),
		"head": {
			"ref": f"branch-{number}",
			"repo": {"owner": {"login": author}},
			"sha": f"sha-{number}",
		},
		"number": number,
		"title": title,
		"updated_at": ago(updated),
		"user": {"login": author},
	}


def open_pull(
		number, author, created=1.0, assignees=(), labels=(), title=None,
		draft=False, body="", sha=None):
	return {
		"assignees": [{"login": login} for login in assignees],
		"author": {"login": author},
		"body": body,
		"createdAt": ago(created),
		"headRefName": f"branch-{number}",
		"headRefOid": sha or f"sha-{number}",
		"headRepositoryOwner": {"login": author},
		"isDraft": draft,
		"labels": [{"name": name} for name in labels],
		"number": number,
		"title": title if title is not None else f"Pull {number}",
		"url": f"https://github.com/{REPO}/pull/{number}",
	}


def comment(login, body, days=0.5):
	return {"body": body, "created_at": ago(days), "user": {"login": login}}


def review(login, days=0.5):
	return {
		"submitted_at": ago(days) if days is not None else None,
		"user": {"login": login},
	}


def compare_page(files, ahead_by=1):
	return [{
		"ahead_by": ahead_by,
		"behind_by": 0,
		"files": [
			{
				"additions": lines, "deletions": 0, "filename": path,
				"patch": "@@ -1,1 +1,2 @@\n+x",
			}
			for path, lines in files
		],
		"merge_base_commit": {"sha": MERGE_BASE},
		"status": "ahead",
	}]


def compare_path(pull):
	return (
		f"repos/{UPSTREAM}/compare/{UPSTREAM_SHA}..."
		f"{pull['author']['login']}:{pull['headRefOid']}?per_page=100")


def namespace(**values):
	arguments = {
		"apply": None, "expertise_weight": 0.3, "explain": None, "fit": None,
		"label_confidence": "high", "load_model": "completed-and-decayed-open",
		"max_prs": 30, "out": None, "print_only": False, "pulls": [],
		"repo": REPO, "reviewer": [], "skip": [], "story_weight": 0.5,
		"weight_cap": 1000, "window": 7,
	}
	arguments.update(values)

	return argparse.Namespace(**arguments)


class FakeWeigher:
	"""Give a fixed weight to each pull number. The default weight is 10."""

	def __init__(self, weights):
		self.weights = weights
		self.calls = []

	def weigh(self, repo, number, owner, head_sha):
		self.calls.append(number)

		return {"weight": self.weights.get(number, 10)}


class TriageTestCase(unittest.TestCase):
	"""Replace each outside call with a fake. Nothing reaches GitHub or Jira."""

	def setUp(self):
		self.folder = tempfile.TemporaryDirectory()
		self.addCleanup(self.folder.cleanup)

		self.tool_dir = os.path.join(self.folder.name, "tool")
		self.cache_dir = os.path.join(self.folder.name, "cache")

		os.makedirs(self.tool_dir)

		with open(os.path.join(self.tool_dir, "config.local.yaml"), "w") as file:
			file.write(CONFIG_YAML)

		self.routes = {}
		self.prefix_routes = {}
		self.gh_paths = []
		self.writes = []
		self.jira_routes = {}
		self.jira_calls = []
		self.commands = []
		self.open_pulls = []

		for patcher in (
				mock.patch.dict(os.environ, {"HOME": self.folder.name}),
				mock.patch.object(triage, "CACHE_DIR", self.cache_dir),
				mock.patch.object(triage, "TOOL_DIR", self.tool_dir),
				mock.patch.object(triage, "gh_get", self.fake_gh_get),
				mock.patch.object(triage, "gh_write", self.fake_gh_write),
				mock.patch.object(triage, "jira", self.fake_jira),
				mock.patch.object(triage, "notes", []),
				mock.patch.object(
					triage.subprocess, "run", self.fake_subprocess_run),
				mock.patch(
					"urllib.request.urlopen",
					side_effect=AssertionError("urlopen must not run"))):
			patcher.start()
			self.addCleanup(patcher.stop)

	def fake_gh_get(self, path, paginate=False):
		self.gh_paths.append(path)

		if path in self.routes:
			return json.loads(json.dumps(self.routes[path]))

		for prefix, value in self.prefix_routes.items():
			if path.startswith(prefix):
				return json.loads(json.dumps(value))

		raise AssertionError("no fake route for gh api " + path)

	def fake_gh_write(self, arguments, stdin=None):
		self.writes.append((arguments, stdin))

		return ""

	def fake_jira(self, path, method="GET", body=None):
		self.jira_calls.append((path, method, body))

		if method != "GET":
			return None

		for prefix, value in self.jira_routes.items():
			if path.startswith(prefix):
				return value

		raise AssertionError("no fake route for Jira " + path)

	def fake_subprocess_run(self, command, **options):
		self.commands.append(command)
		empty = "" if options.get("text") else b""

		if command[:3] == ["gh", "pr", "list"]:
			return subprocess.CompletedProcess(
				command, 0, json.dumps(self.open_pulls), "")

		if command[0] == "git":
			return subprocess.CompletedProcess(command, 1, empty, empty)

		raise AssertionError("no fake for the command " + " ".join(command))

	def real_writes(self):
		return [
			arguments for arguments, _ in self.writes
			if "-X" in arguments]


# Small helpers


class ParseTimeTest(unittest.TestCase):
	def test_z_suffix(self):
		value = triage.parse_time("2026-11-30T10:00:00Z")

		self.assertEqual(value.tzinfo, datetime.timezone.utc)
		self.assertEqual(value.hour, 10)

	def test_offset(self):
		value = triage.parse_time("2026-11-30T10:00:00+02:00")

		self.assertEqual(value.utcoffset(), datetime.timedelta(hours=2))


class NormalizeTest(unittest.TestCase):
	def test_empty(self):
		self.assertEqual(triage.normalize({}), {})

	def test_divides_by_the_median(self):
		self.assertEqual(
			triage.normalize({"a": 10, "b": 20, "c": 1000}),
			{"a": 0.5, "b": 1.0, "c": 50.0})

	def test_zero_median_uses_the_mean_of_positive_values(self):
		self.assertEqual(
			triage.normalize({"a": 0, "b": 0, "c": 30, "d": 0, "e": 10}),
			{"a": 0, "b": 0, "c": 1.5, "d": 0, "e": 0.5})

	def test_all_zero(self):
		self.assertEqual(triage.normalize({"a": 0, "b": 0}), {"a": 0, "b": 0})


class ClassifyTest(unittest.TestCase):
	def classify(self, back, front, neutral=0):
		return triage.classify(
			{"weights": {"back": back, "front": front, "neutral": neutral}})

	def test_no_source(self):
		self.assertEqual(self.classify(0, 0, 50), (None, "low", 0.0))

	def test_thresholds(self):
		self.assertEqual(self.classify(80, 20)[:2], ("back", "high"))
		self.assertEqual(self.classify(79, 21)[:2], ("back", "medium"))
		self.assertEqual(self.classify(70, 30)[:2], ("back", "medium"))
		self.assertEqual(self.classify(69, 31)[:2], ("mixed", "low"))
		self.assertEqual(self.classify(50, 50)[:2], ("mixed", "low"))
		self.assertEqual(self.classify(31, 69)[:2], ("mixed", "low"))
		self.assertEqual(self.classify(30, 70)[:2], ("front", "medium"))
		self.assertEqual(self.classify(21, 79)[:2], ("front", "medium"))
		self.assertEqual(self.classify(20, 80)[:2], ("front", "high"))
		self.assertEqual(self.classify(0, 5)[:2], ("front", "high"))

	def test_share(self):
		self.assertAlmostEqual(self.classify(3, 1)[2], 0.75)


class CappedWeightTest(unittest.TestCase):

	def test_weight_up_to_the_cap_counts_in_full(self):
		self.assertEqual(triage.capped_weight(600, 1000), 600)
		self.assertEqual(triage.capped_weight(1000, 1000), 1000)

	def test_weight_above_the_cap_counts_as_its_square_root(self):
		self.assertAlmostEqual(
			triage.capped_weight(1900, 1000), 1000 + math.sqrt(900))
		self.assertAlmostEqual(
			triage.capped_weight(4255, 1000), 1000 + math.sqrt(3255))

	def test_bigger_pull_counts_more(self):
		self.assertGreater(
			triage.capped_weight(2672, 1000), triage.capped_weight(1900, 1000))


class IsNoiseTest(unittest.TestCase):

	def setUp(self):
		self.weigher = triage.Weigher(
			{"master_clone": "/nowhere", "upstream": "liferay/liferay-portal"},
			MERGE_BASE)

		patcher = mock.patch.object(
			self.weigher, "_is_generated_at_upstream", return_value=False)

		patcher.start()
		self.addCleanup(patcher.stop)

	def file(self, lines):
		return {
			"filename": "a/BaseContentSetResourceImpl.java",
			"patch": "\n".join(["@@ -0,0 +1,100 @@"] + lines),
		}

	def test_generated_after_line_40(self):

		# Rest Builder writes "@generated" after the imports.

		lines = ["+import a.B%d;" % index for index in range(63)]

		self.assertTrue(
			self.weigher._is_noise(self.file(lines + ["+ * @generated"])))

	def test_generated_in_a_context_line_is_not_noise(self):
		self.assertFalse(
			self.weigher._is_noise(self.file([" * @generated", "+int a;"])))

	def test_code_without_marker_is_not_noise(self):
		self.assertFalse(self.weigher._is_noise(self.file(["+int a;"])))


class WeighTest(TriageTestCase):

	def test_compare_uses_the_head_of_the_pull(self):

		# After the pull closes, the author can push other commits to the
		# branch. The weight must come from the head of the pull.

		self.routes[
			f"repos/{UPSTREAM}/compare/{UPSTREAM_SHA}...dave:sha-old"
			"?per_page=100"] = compare_page([("a/B.java", 1900)])
		self.routes[
			f"repos/{UPSTREAM}/compare/{UPSTREAM_SHA}...dave:branch-1"
			"?per_page=100"] = compare_page([("a/B.java", 100)])

		weigher = triage.Weigher(
			{"master_clone": "/nowhere", "upstream": UPSTREAM}, UPSTREAM_SHA)

		self.assertEqual(
			weigher.weigh(REPO, 1, "dave", "sha-old")["weight"], 1900)


class TotalLoadTest(unittest.TestCase):
	LOAD = {"completed": 100, "open_decayed": 5.5, "open_flat": 40}

	def test_models(self):
		self.assertEqual(
			triage.total_load(self.LOAD, "completed-and-decayed-open"), 105.5)
		self.assertEqual(triage.total_load(self.LOAD, "open-flat"), 140)
		self.assertEqual(triage.total_load(self.LOAD, "completed-only"), 100)


class LoadConfigTest(TriageTestCase):
	def test_defaults(self):
		with open(os.path.join(self.tool_dir, "config.local.yaml"), "w") as file:
			file.write("repos:\n  team/liferay-portal:\n    backend: [alice]\n")

		config = triage.load_config(REPO)

		self.assertEqual(config["upstream"], "liferay/liferay-portal")
		self.assertEqual(config["upstream_branch"], "master")
		self.assertEqual(config["backend"], ["alice"])
		self.assertEqual(config["frontend"], [])
		self.assertEqual(config["jira"], {})
		self.assertEqual(
			config["master_clone"],
			os.path.join(self.folder.name, "liferay/repos/liferay-portal"))

	def test_values_and_home(self):
		config = triage.load_config(REPO)

		self.assertEqual(config["frontend"], ["carol"])
		self.assertEqual(config["jira"]["bob"], "acc-b")
		self.assertEqual(
			config["master_clone"], os.path.join(self.folder.name, "no-clone"))

	def test_missing_repo_exits(self):
		with self.assertRaises(SystemExit) as context:
			triage.load_config("other/repo")

		self.assertIn("other/repo", str(context.exception))


class CacheTest(TriageTestCase):
	def test_write_then_read(self):
		triage.cache_write("emails.json", {"alice": ["a@example.com"]})

		self.assertTrue(
			os.path.exists(os.path.join(self.cache_dir, "emails.json")))
		self.assertEqual(
			triage.cache_read("emails.json", 30), {"alice": ["a@example.com"]})

	def test_missing(self):
		self.assertIsNone(triage.cache_read("none.json", 30))

	def test_old_file(self):
		triage.cache_write("emails.json", {"x": 1})
		path = os.path.join(self.cache_dir, "emails.json")
		old = triage.NOW.timestamp() - 31 * 86400

		os.utime(path, (old, old))

		self.assertIsNone(triage.cache_read("emails.json", 30))

		recent = triage.NOW.timestamp() - 29 * 86400

		os.utime(path, (recent, recent))

		self.assertEqual(triage.cache_read("emails.json", 30), {"x": 1})

	def test_bad_json(self):
		os.makedirs(self.cache_dir)

		with open(os.path.join(self.cache_dir, "emails.json"), "w") as file:
			file.write("{not json")

		self.assertIsNone(triage.cache_read("emails.json", 30))


# Load


class ComputeLoadsTest(TriageTestCase):
	def loads(
			self, updated, reviews=None, comments=None, open_pulls=(),
			timeline=None, weights=None, cap=1000, extra=None):
		self.routes[
			f"repos/{REPO}/pulls?state=all&sort=updated&direction=desc"
			"&per_page=100&page=1"] = updated

		for pull in updated:
			number = pull["number"]
			self.routes[f"repos/{REPO}/pulls/{number}/reviews?per_page=100"] = (
				(reviews or {}).get(number, []))
			self.routes[f"repos/{REPO}/issues/{number}/comments?per_page=100"] = (
				(comments or {}).get(number, []))

		for pull in open_pulls:
			number = pull["number"]
			self.routes[f"repos/{REPO}/issues/{number}/timeline?per_page=100"] = (
				(timeline or {}).get(number, []))

		for number, pull in (extra or {}).items():
			self.routes[f"repos/{REPO}/pulls/{number}"] = pull

		self.weigher = FakeWeigher(weights or {})

		return triage.compute_loads(
			REPO, {}, 7, list(open_pulls), self.weigher, ROLES, cap)

	def test_lgtm_feedback_and_ci_forward_count_as_reviews(self):
		loads = self.loads(
			[rest_pull(1, "dave"), rest_pull(2, "dave"), rest_pull(3, "dave")],
			comments={
				1: [comment("alice", "LGTM")],
				2: [comment("bob", "ci:forward")],
				3: [comment("carol", "Please rename this variable.")],
			},
			weights={1: 11, 2: 22, 3: 33})

		self.assertEqual(loads["alice"]["completed"], 11)
		self.assertEqual(loads["bob"]["completed"], 22)
		self.assertEqual(loads["carol"]["completed"], 33)

		for login in ("alice", "bob", "carol"):
			self.assertEqual(loads[login]["completed_count"], 1, login)

	def test_other_comments_are_not_reviews(self):
		loads = self.loads(
			[rest_pull(4, "dave")],
			comments={4: [
				comment("alice", "ci:retest"),
				comment("alice", "  CI:test:sf"),
				comment("bob", "Superseded by #9"),
				comment(
					"carol",
					"@carol, I assigned this review to you because you "
					"changed the same lines before. Thanks!"),
			]})

		for login in ("alice", "bob", "carol"):
			self.assertEqual(loads[login]["completed_count"], 0, login)

	def test_ci_forward_is_a_whole_word(self):
		loads = self.loads(
			[rest_pull(4, "dave")],
			comments={4: [comment("alice", "ci:forwardx")]})

		self.assertEqual(loads["alice"]["completed_count"], 0)

	def test_reviews_and_comments_out_of_the_window_do_not_count(self):
		loads = self.loads(
			[rest_pull(5, "dave")],
			comments={5: [comment("alice", "LGTM", days=8)]},
			reviews={5: [review("bob", days=8), review("carol", days=None)]})

		for login in ("alice", "bob", "carol"):
			self.assertEqual(loads[login]["completed_count"], 0, login)

	def test_github_review_in_the_window_counts(self):
		loads = self.loads(
			[rest_pull(5, "dave")], reviews={5: [review("bob", days=6)]})

		self.assertEqual(loads["bob"]["completed_count"], 1)

	def test_pull_updated_before_the_window_is_not_read(self):
		loads = self.loads(
			[rest_pull(5, "dave", created=20, updated=8)],
			comments={5: [comment("alice", "LGTM")]})

		self.assertEqual(loads["alice"]["completed_count"], 0)

	def test_author_and_outside_logins_do_not_count(self):
		loads = self.loads(
			[rest_pull(6, "alice")],
			comments={6: [comment("alice", "LGTM"), comment("zed", "LGTM")]},
			reviews={6: [review("alice")]})

		self.assertEqual(loads["alice"]["completed_count"], 0)
		self.assertNotIn("zed", loads)

	def test_superseded_pull_counts_as_review(self):
		loads = self.loads(
			[
				rest_pull(7, "alice", body="Supersedes #8"),
				rest_pull(8, "dave"),
				rest_pull(
					10, "bob",
					title="LPD-1 Fix",
					body=f"Replaces https://github.com/{REPO}/pull/30"),
			],
			extra={30: rest_pull(30, "erin", created=30, updated=30)},
			weights={8: 80, 30: 300})

		self.assertEqual(loads["alice"]["completed"], 80)
		self.assertEqual(loads["alice"]["completed_count"], 1)
		self.assertEqual(loads["bob"]["completed"], 300)
		self.assertEqual(loads["bob"]["completed_count"], 1)

	def test_supersede_is_not_counted_two_times(self):
		loads = self.loads(
			[rest_pull(7, "alice", body="Supersedes #8"), rest_pull(8, "dave")],
			comments={8: [comment("alice", "Please fix the test.")]})

		self.assertEqual(loads["alice"]["completed_count"], 1)

	def test_supersede_of_own_pull_or_old_pull_does_not_count(self):
		loads = self.loads(
			[
				rest_pull(7, "alice", body="Supersedes #9"),
				rest_pull(9, "alice"),
				rest_pull(11, "bob", created=8, body="Supersedes #12"),
				rest_pull(12, "dave"),
				rest_pull(13, "dave", body="Supersedes #12"),
			])

		self.assertEqual(loads["alice"]["completed_count"], 0)
		self.assertEqual(loads["bob"]["completed_count"], 0)

	def test_weight_cap(self):
		updated = [rest_pull(1, "dave")]
		comments = {1: [comment("alice", "LGTM")]}
		open_pulls = [open_pull(40, "dave", assignees=["bob"])]

		loads = self.loads(
			updated, comments=comments, open_pulls=open_pulls,
			weights={1: 4255, 40: 5000})

		# The lines above the cap count as their square root.

		self.assertAlmostEqual(
			loads["alice"]["completed"], 1000 + math.sqrt(3255))
		self.assertAlmostEqual(
			loads["bob"]["open_flat"], 1000 + math.sqrt(4000))

		loads = self.loads(
			updated, comments=comments, open_pulls=open_pulls,
			weights={1: 4255, 40: 5000}, cap=10000)

		self.assertEqual(loads["alice"]["completed"], 4255)
		self.assertEqual(loads["bob"]["open_flat"], 5000)

	def test_reviewed_pull_counts_only_as_completed(self):
		loads = self.loads(
			[rest_pull(1, "dave")],
			comments={1: [comment("alice", "LGTM")]},
			open_pulls=[open_pull(1, "dave", assignees=["alice"])],
			timeline={1: [{
				"assignee": {"login": "alice"}, "created_at": ago(2),
				"event": "assigned"}]},
			weights={1: 100})

		self.assertEqual(loads["alice"]["completed"], 100)
		self.assertEqual(loads["alice"]["completed_count"], 1)
		self.assertEqual(loads["alice"]["open_count"], 0)
		self.assertEqual(loads["alice"]["open_flat"], 0)
		self.assertEqual(loads["alice"]["open_decayed"], 0)

	def test_open_pull_decays(self):
		loads = self.loads(
			[],
			open_pulls=[
				open_pull(40, "dave", assignees=["bob"]),
				open_pull(41, "dave", assignees=["carol"]),
				open_pull(42, "alice", assignees=["alice"]),
			],
			timeline={40: [
				{
					"assignee": {"login": "bob"}, "created_at": ago(9),
					"event": "assigned"},
				{
					"assignee": {"login": "bob"}, "created_at": ago(3.2),
					"event": "assigned"},
				{
					"assignee": {"login": "carol"}, "created_at": ago(1),
					"event": "assigned"},
			]},
			weights={40: 300, 41: 60})

		self.assertEqual(loads["bob"]["open_count"], 1)
		self.assertEqual(loads["bob"]["open_flat"], 300)
		self.assertAlmostEqual(
			loads["bob"]["open_decayed"], 300 * math.exp(-1))

		# No "assigned" event: the days are 1.

		self.assertAlmostEqual(
			loads["carol"]["open_decayed"], 60 * math.exp(-1 / 3))

		# The author is not a reviewer of the own pull.

		self.assertEqual(loads["alice"]["open_count"], 0)

	def test_pages(self):
		page_one = [
			rest_pull(100 + index, "dave", updated=0.1) for index in range(100)]

		self.routes[
			f"repos/{REPO}/pulls?state=all&sort=updated&direction=desc"
			"&per_page=100&page=2"] = [rest_pull(500, "dave")]
		self.routes[f"repos/{REPO}/pulls/500/reviews?per_page=100"] = []
		self.routes[f"repos/{REPO}/issues/500/comments?per_page=100"] = [
			comment("alice", "LGTM")]

		loads = self.loads(page_one)

		self.assertEqual(loads["alice"]["completed_count"], 1)


# Score


class ScorePoolTest(unittest.TestCase):
	def score(self, totals, hits=None, story_hits=None, pool=None, **values):
		args = namespace(**values)
		available = list(totals)

		return triage.score_pool(
			args, available, pool or available, totals, hits or {},
			story_hits or {})

	def test_lowest_load_wins(self):
		table, winner = self.score({"alice": 100, "bob": 10})

		self.assertEqual(winner["login"], "bob")
		self.assertEqual([row["login"] for row in table], ["bob", "alice"])

	def test_expertise_lowers_the_score(self):
		table, winner = self.score(
			{"alice": 100, "bob": 100}, hits={"alice": {"lines": 4}},
			story_hits={"alice": {7: "LPD-1"}})

		self.assertEqual(winner["login"], "alice")

		row = table[0]

		self.assertEqual(row["blame"], 4)
		self.assertEqual(row["story"], 1)
		self.assertAlmostEqual(row["expertise"], 1.0)
		self.assertAlmostEqual(row["score"], 1.0 - 0.3)

	def test_story_weight_splits_the_expertise(self):
		table, _ = self.score(
			{"alice": 100, "bob": 100},
			hits={"alice": {"lines": 4}, "bob": {"lines": 2}},
			story_hits={"bob": {7: "LPD-1"}}, story_weight=0.25)
		rows = {row["login"]: row for row in table}

		self.assertAlmostEqual(rows["alice"]["expertise"], 0.75)
		self.assertAlmostEqual(rows["bob"]["expertise"], 0.75 * 0.5 + 0.25)

	def test_close_scores_go_to_the_lower_load(self):
		_, winner = self.score(
			{"alice": 102, "bob": 98}, hits={"alice": {"lines": 3}},
			expertise_weight=0.1)

		self.assertEqual(winner["login"], "bob")

	def test_clear_expertise_wins_over_load(self):
		_, winner = self.score(
			{"alice": 102, "bob": 98}, hits={"alice": {"lines": 3}},
			expertise_weight=0.3)

		self.assertEqual(winner["login"], "alice")

	def test_equal_scores_go_by_login(self):
		_, winner = self.score({"bob": 0, "alice": 0})

		self.assertEqual(winner["login"], "alice")

	def test_pool_without_the_author(self):
		args = namespace()
		totals = {"alice": 0, "bob": 50, "carol": 100}

		table, winner = triage.score_pool(
			args, ["alice", "bob", "carol"], ["bob", "carol"], totals, {}, {})

		self.assertEqual(winner["login"], "bob")
		self.assertEqual(len(table), 2)

		# The norm uses the median of all the available reviewers.

		self.assertAlmostEqual(winner["load_norm"], 1.0)


# Supersede


class FindSupersedeTest(TriageTestCase):
	REVIEWERS = {"alice", "bob", "carol"}

	def target(self, number, author="dave", reviews=(), comments=(),
			assignees=()):
		self.routes[f"repos/{REPO}/pulls/{number}"] = {
			"assignees": [{"login": login} for login in assignees],
			"number": number,
			"title": f"LPD-1 Pull {number}",
			"user": {"login": author},
		}
		self.routes[f"repos/{REPO}/pulls/{number}/reviews?per_page=100"] = [
			{"submitted_at": ago(days), "user": {"login": login}}
			for login, days in reviews]
		self.routes[f"repos/{REPO}/pulls/{number}/comments?per_page=100"] = [
			{"created_at": ago(days), "user": {"login": login}}
			for login, days in comments]

	def find(self, pull):
		return triage.find_supersede(REPO, pull, self.REVIEWERS)

	def test_no_signal(self):
		self.assertIsNone(self.find(open_pull(50, "dave", body="Fixes #12")))
		self.assertEqual(self.gh_paths, [])

	def test_body_number_picks_the_reviewer_with_most_engagement(self):
		self.target(
			12, reviews=[("alice", 3), ("bob", 2), ("zed", 1)],
			comments=[("bob", 2), ("dave", 1), ("zed", 1), ("zed", 1)])

		result = self.find(open_pull(50, "dave", body="Supersedes #12"))

		self.assertEqual(
			result, {"number": 12, "reviewer": "bob", "source": "body"})

	def test_equal_engagement_goes_to_the_latest(self):
		self.target(12, reviews=[("alice", 3), ("bob", 1)])

		result = self.find(open_pull(50, "dave", body="Previous pull: #12"))

		self.assertEqual(result["reviewer"], "bob")

	def test_url_and_verbs(self):
		self.target(12, reviews=[("carol", 1)])

		for text in (
				f"Follow-up to https://github.com/{REPO}/pull/12",
				"This is a continuation of #12", "replaces #12",
				"Supersede of #12"):
			result = self.find(open_pull(50, "dave", body=text))

			self.assertEqual(result["number"], 12, text)

	def test_url_of_another_repo_does_not_match(self):
		self.assertIsNone(self.find(open_pull(
			50, "dave",
			body="Supersedes https://github.com/other/repo/pull/12")))

	def test_assignee_when_nobody_reviewed(self):
		self.target(12, assignees=["dave", "carol", "zed"])

		result = self.find(open_pull(50, "dave", body="Supersedes #12"))

		self.assertEqual(result["reviewer"], "carol")

	def test_nobody(self):
		self.target(12)

		result = self.find(open_pull(50, "dave", body="Supersedes #12"))

		self.assertIsNone(result["reviewer"])

	def test_own_number_is_ignored(self):
		self.assertIsNone(self.find(open_pull(50, "dave", body="Supersedes #50")))

	def test_branch_v3_finds_the_closed_pull_with_the_same_key(self):
		pull = open_pull(50, "dave", title="LPD-7 Fix again")
		pull["headRefName"] = "LPD-7-fix-v3"

		self.routes[
			f"repos/{REPO}/pulls?state=closed&head=dave:LPD-7-fix"] = [
				{"number": 20, "title": "LPD-8 Other"}]
		self.routes[
			f"repos/{REPO}/pulls?state=closed&head=dave:LPD-7-fix-v2"] = [
				{"number": 21, "title": "LPD-7 Fix"}]
		self.target(21, reviews=[("alice", 1)])

		result = self.find(pull)

		self.assertEqual(
			result, {"number": 21, "reviewer": "alice", "source": "branch"})

	def test_branch_redate(self):
		pull = open_pull(50, "dave", title="LPD-7 Fix")
		pull["headRefName"] = "LPD-7-fix-redate"

		self.routes[f"repos/{REPO}/pulls?state=closed&head=dave:LPD-7-fix"] = [
			{"number": 21, "title": "LPD-7 Fix"}]
		self.target(21, reviews=[("bob", 1)])

		self.assertEqual(self.find(pull)["reviewer"], "bob")

	def test_branch_v2_only_checks_the_base_branch(self):
		pull = open_pull(50, "dave", title="LPD-7 Fix")
		pull["headRefName"] = "LPD-7-fix-v2"

		self.routes[f"repos/{REPO}/pulls?state=closed&head=dave:LPD-7-fix"] = []

		self.assertIsNone(self.find(pull))
		self.assertNotIn(
			f"repos/{REPO}/pulls?state=closed&head=dave:LPD-7-fix-v1",
			self.gh_paths)


# Comment


class BuildCommentTest(unittest.TestCase):
	BLAME = {"commit": "c" * 40, "line": 12, "path": "a/B.java"}

	def test_rotation_and_unknown_reasons_get_no_comment(self):
		self.assertIsNone(
			triage.build_comment({"reason": "load", "reviewer": "bob"}, UPSTREAM))
		self.assertIsNone(
			triage.build_comment({"reviewer": "bob"} | {"reason": "x"}, UPSTREAM))

	def test_each_reason_mentions_the_reviewer(self):
		picks = [
			{"reason": "supersede", "supersede": 12},
			{"reason": "trivial"},
			{"blame": self.BLAME, "reason": "blame"},
			{
				"blame": self.BLAME, "reason": "blame+story",
				"story": {"key": "LPD-1", "number": 7}},
			{"reason": "story", "story": {"key": "LPD-1", "number": 7}},
			{"reason": "manual"},
		]

		for pick in picks:
			text = triage.build_comment(pick | {"reviewer": "bob"}, UPSTREAM)

			self.assertTrue(text.startswith("@bob, "), text)
			self.assertTrue(text.endswith(" Thanks!"), text)

	def test_blame_links(self):
		text = triage.build_comment(
			{"blame": self.BLAME, "reason": "blame", "reviewer": "bob"},
			UPSTREAM)

		self.assertIn(
			f"[a/B.java:12](https://github.com/{UPSTREAM}/blob/{'c' * 40}/"
			"a/B.java#L12)", text)
		self.assertIn(
			f"[{'c' * 10}](https://github.com/{UPSTREAM}/commit/{'c' * 40})",
			text)
		self.assertNotIn("same story", text)

	def test_story_and_supersede(self):
		story = triage.build_comment(
			{
				"blame": self.BLAME, "reason": "blame+story", "reviewer": "bob",
				"story": {"key": "LPD-1", "number": 7}},
			UPSTREAM)

		self.assertIn("you reviewed #7 (LPD-1) of the same story", story)
		self.assertIn("a/B.java:12", story)

		supersede = triage.build_comment(
			{"reason": "supersede", "reviewer": "bob", "supersede": 12},
			UPSTREAM)

		self.assertIn("this pull replaces #12, and you reviewed #12", supersede)


# Plan


class PlanTest(TriageTestCase):
	def setUp(self):
		super().setUp()

		self.routes[f"repos/{UPSTREAM}/branches/master"] = {
			"commit": {"sha": UPSTREAM_SHA}}
		self.routes[f"repos/{REPO}/labels?per_page=100"] = [
			{"name": "Backend review needed"},
			{"name": "\U0001f50d Frontend review needed"},
			{"name": "⛔ On hold"}]
		self.routes[
			f"repos/{REPO}/pulls?state=all&sort=updated&direction=desc"
			"&per_page=100&page=1"] = []
		self.prefix_routes[f"repos/{UPSTREAM}/commits?author="] = [
			{"commit": {"author": {"email": "Someone@Example.com"}}}]
		self.prefix_routes["search/issues"] = {"items": []}
		self.jira_routes = {
			"issue/": {"fields": {}}, "search/jql": {"issues": []}}

	def add(self, pull, files=(("a/B.java", 10),), ahead_by=1):
		self.open_pulls.append(pull)
		self.routes[compare_path(pull)] = compare_page(files, ahead_by)

	def run_plan(self, **values):
		out = os.path.join(self.folder.name, "out", "plan.json")
		output = io.StringIO()

		with contextlib.redirect_stdout(output):
			triage.plan(namespace(out=out, **values))

		with open(out) as file:
			return json.load(file), output.getvalue()

	def test_order_balance_and_exclusions(self):
		self.add(
			open_pull(103, "dave", created=1, labels=["Backend review needed"]),
			files=[("a/C.java", 100)])
		self.add(
			open_pull(101, "dave", created=3, title="LPD-3 Pull 101"),
			files=[("a/B.java", 50), ("a/b.png", 900)])
		self.add(
			open_pull(102, "alice", created=2),
			files=[("a/b.tsx", 80), ("a/package.json", 400)])
		self.add(
			open_pull(
				109, "alice", created=0.5, assignees=["alice"],
				labels=["backend review needed"]),
			files=[("a/D.java", 30)])
		self.open_pulls += [
			open_pull(104, "dave", created=4, draft=True),
			open_pull(
				105, "dave", created=4, assignees=["bob"],
				labels=["Backend review needed"]),
			open_pull(106, "dave", created=4, labels=["⛔ On hold"]),
		]
		self.add(
			open_pull(107, "dave", created=4),
			files=[("a/E.java", 50), ("a/e.ts", 50)])
		self.add(
			open_pull(108, "dave", created=4, labels=["Backend review needed"]),
			ahead_by=0)
		self.routes[compare_path(self.open_pulls[5])] = compare_page(
			[("a/F.java", 20)])
		self.routes[f"repos/{REPO}/issues/105/timeline?per_page=100"] = [{
			"assignee": {"login": "bob"}, "created_at": ago(10),
			"event": "assigned"}]

		plan_data, output = self.run_plan()

		self.assertEqual(
			[(item["number"], item["reviewer"]) for item in plan_data["assigned"]],
			[(101, "alice"), (102, "carol"), (103, "bob"), (109, "bob")])

		by_number = {item["number"]: item for item in plan_data["assigned"]}

		self.assertEqual(by_number[101]["weight"], 50)
		self.assertEqual(by_number[101]["add_labels"], ["Backend review needed"])
		self.assertEqual(by_number[101]["keys"], ["LPD-3"])
		self.assertEqual(by_number[101]["jira_account"], "acc-a")
		self.assertEqual(
			by_number[102]["add_labels"], ["\U0001f50d Frontend review needed"])
		self.assertEqual(by_number[103]["add_labels"], [])

		for item in plan_data["assigned"]:
			self.assertEqual(item["reason"], "load")
			self.assertIsNone(item["comment"])

		self.assertEqual(plan_data["repo"], REPO)
		self.assertIn("PLAN ONLY", output)
		self.assertIn("#101: (no comment)", output)

		manual = output.split("## Needs Manual Triage")[1].split("##")[0]
		no_new = output.split("## No New Work vs Upstream")[1].split("##")[0]
		excluded = output.split("## Excluded by label")[1].split("##")[0]

		self.assertIn("/pull/107", manual)
		self.assertIn("/pull/108", no_new)
		self.assertIn("/pull/106", excluded)
		self.assertIn("On hold", excluded)

		for number in (104, 105):
			self.assertNotIn(f"/pull/{number} ", output)

		self.assertEqual(self.writes, [])
		self.assertEqual(
			[call for call in self.jira_calls if call[1] != "GET"], [])

	def test_balance_with_equal_pulls(self):
		for number, created in ((1, 4), (2, 3), (3, 2), (4, 1)):
			self.add(
				open_pull(
					number, "dave", created=created,
					labels=["Backend review needed"]))

		plan_data, _ = self.run_plan()

		self.assertEqual(
			[item["reviewer"] for item in plan_data["assigned"]],
			["alice", "bob", "alice", "bob"])

	def test_weight_cap_in_one_plan(self):
		self.add(
			open_pull(1, "dave", created=3, labels=["Backend review needed"]),
			files=[("a/B.java", 4255)])
		self.add(
			open_pull(2, "dave", created=2, labels=["Backend review needed"]),
			files=[("a/B.java", 600)])
		self.add(
			open_pull(3, "dave", created=1, labels=["Backend review needed"]),
			files=[("a/B.java", 300)])

		plan_data, _ = self.run_plan(weight_cap=1000)

		# alice: 1057 after #1, bob: 600 after #2, so #3 goes to bob.

		self.assertEqual(
			[item["reviewer"] for item in plan_data["assigned"]],
			["alice", "bob", "bob"])

		plan_data, _ = self.run_plan(weight_cap=500)

		# alice: 561 after #1, bob: 510 after #2, so #3 goes to bob. With a
		# hard cap, both had 500 and #3 went to alice.

		self.assertEqual(
			[item["reviewer"] for item in plan_data["assigned"]],
			["alice", "bob", "bob"])

	def test_max_prs(self):
		for number, created in ((1, 3), (2, 2), (3, 1)):
			self.add(
				open_pull(
					number, "dave", created=created,
					labels=["Backend review needed"]))

		plan_data, output = self.run_plan(max_prs=2)

		self.assertEqual(
			[item["number"] for item in plan_data["assigned"]], [1, 2])
		self.assertIn("1 more pulls need a reviewer", output)

	def add_trivial_and_supersede(self):
		self.add(
			open_pull(1, "dave", created=3, labels=["Backend review needed"]),
			files=[("a/b.png", 50)])
		self.add(
			open_pull(
				2, "dave", created=2, labels=["Backend review needed"],
				body="Supersedes #12"),
			files=[("a/B.java", 5)])
		self.routes[f"repos/{REPO}/pulls/12"] = {
			"assignees": [], "number": 12, "title": "x",
			"user": {"login": "dave"}}
		self.routes[f"repos/{REPO}/pulls/12/reviews?per_page=100"] = [
			{"submitted_at": ago(3), "user": {"login": "alice"}}]
		self.routes[f"repos/{REPO}/pulls/12/comments?per_page=100"] = []

	def test_trivial_and_supersede_reasons(self):
		self.add_trivial_and_supersede()

		plan_data, output = self.run_plan()
		first, second = plan_data["assigned"]

		self.assertEqual(first["reason"], "trivial")
		self.assertTrue(first["trivial"])
		self.assertEqual(first["weight"], 1)
		self.assertTrue(first["comment"].startswith("@alice, this is a light"))

		# alice has load 1 and bob 0, but alice reviewed #12.

		self.assertEqual(second["reviewer"], "alice")
		self.assertEqual(second["reason"], "supersede")
		self.assertEqual(second["supersede"], 12)
		self.assertIn("Reviewer of #12: alice.", output)

	# The report shows that the supersede reviewer is not the reviewer that
	# the score picks.
	def test_report_says_that_the_supersede_changed_the_pick(self):
		self.add_trivial_and_supersede()

		_, output = self.run_plan()

		self.assertIn("Changed the pick: yes", output)

	def test_unavailable_reviewer_is_not_in_the_pool(self):
		day = triage.NOW.date().isoformat()

		with open(
				os.path.join(self.tool_dir, "availability.local.yaml"),
				"w") as file:
			file.write(f"- user: alice\n  out: {day}..{day}\n  reason: holiday\n")

		self.add(open_pull(
			1, "dave", created=3, labels=["Backend review needed"]))
		self.add(open_pull(
			2, "bob", created=2, labels=["Backend review needed"]))

		plan_data, output = self.run_plan()

		self.assertEqual(
			[(item["number"], item["reviewer"]) for item in plan_data["assigned"]],
			[(1, "bob")])
		self.assertIn("no available backend reviewer", output)


# Apply


class ApplyTest(TriageTestCase):
	def setUp(self):
		super().setUp()

		self.routes["user"] = {"login": "me"}
		self.jira_routes = {
			"issue/LPD-5": {"fields": {
				"assignee": {"accountId": "acc-old"},
				"status": {"name": "In Review"}}},
			"issue/LPD-6": {"fields": {
				"assignee": None, "status": {"name": "In Progress"}}},
			"issue/LPD-7": {"fields": {
				"assignee": None, "status": {"name": "Done"}}},
		}

	def github_pull(self, number, sha=None, assignees=(), state="open"):
		self.routes[f"repos/{REPO}/pulls/{number}"] = {
			"assignees": [{"login": login} for login in assignees],
			"head": {"sha": sha or f"sha-{number}"},
			"labels": [{"name": "Backend review needed"}],
			"state": state,
			"user": {"login": "dave"},
		}

	def item(self, number, reviewer, reason, comment=None, **values):
		item = {
			"add_labels": [], "comment": comment, "head_sha": f"sha-{number}",
			"jira_account": None, "keys": [], "number": number,
			"reason": reason, "reviewer": reviewer,
		}
		item.update(values)

		return item

	def run_apply(self, items, created=None, **values):
		path = os.path.join(self.folder.name, "plan.json")

		with open(path, "w") as file:
			json.dump({
				"assigned": items,
				"created": created or triage.NOW.isoformat(),
				"repo": REPO,
			}, file)

		output = io.StringIO()

		with contextlib.redirect_stdout(output):
			triage.apply(namespace(apply=path, **values))

		return output.getvalue()

	def comment_writes(self, number=None):
		return [
			(arguments, stdin) for arguments, stdin in self.writes
			if any(part.endswith("/comments") and (
				number is None or f"/{number}/" in part)
				for part in arguments)]

	def test_no_comment_for_self_or_rotation(self):
		self.github_pull(301)
		self.github_pull(302)

		self.run_apply([
			self.item(
				301, "me", "blame", comment="@me, I assigned this. Thanks!",
				add_labels=["Backend review needed", "\U0001f50d Frontend review needed"]),
			self.item(302, "alice", "load"),
		])

		self.assertEqual(self.comment_writes(), [])
		self.assertEqual(self.writes, [
			(
				["-X", "POST", f"repos/{REPO}/issues/301/assignees", "-f",
					"assignees[]=me"], None),
			(
				["-X", "POST", f"repos/{REPO}/issues/301/labels", "-f",
					"labels[]=\U0001f50d Frontend review needed"], None),
			(
				["-X", "POST", f"repos/{REPO}/issues/302/assignees", "-f",
					"assignees[]=alice"], None),
		])

	def test_comment_and_jira_for_another_reviewer(self):
		self.github_pull(303)

		text = "@bob, I assigned this review to you because x. Thanks!"
		output = self.run_apply([
			self.item(
				303, "bob", "blame", comment=text, jira_account="acc-b",
				keys=["LPD-5", "LPD-6", "LPD-7"]),
		])

		self.assertEqual(self.comment_writes(303), [(
			["-X", "POST", f"repos/{REPO}/issues/303/comments", "-F",
				"body=@-"], text)])
		self.assertIn(
			("issue/LPD-5/assignee", "PUT", {"accountId": "acc-b"}),
			self.jira_calls)
		self.assertNotIn(
			"issue/LPD-6/assignee", [call[0] for call in self.jira_calls])
		self.assertIn("Jira LPD-6: not changed, the status is In Progress", output)
		self.assertIn("Jira LPD-7: not changed, the status is Done", output)
		self.assertEqual(
			[call for call in self.jira_calls if call[1] != "GET"],
			[("issue/LPD-5/assignee", "PUT", {"accountId": "acc-b"})])

	def test_jira_already_assigned_or_no_account(self):
		self.github_pull(303)
		self.github_pull(304)

		output = self.run_apply([
			self.item(303, "bob", "load", jira_account="acc-old", keys=["LPD-5"]),
			self.item(304, "alice", "load", keys=["LPD-5"]),
		])

		self.assertEqual(
			[call for call in self.jira_calls if call[1] != "GET"], [])
		self.assertIn("already assigned to bob", output)
		self.assertIn("no Jira account for alice", output)

	def test_print_only_writes_nothing(self):
		self.github_pull(303)

		output = self.run_apply(
			[self.item(
				303, "bob", "story", comment="@bob, x Thanks!",
				jira_account="acc-b", keys=["LPD-5"])],
			print_only=True)

		self.assertEqual(self.writes, [])
		self.assertEqual(
			[call for call in self.jira_calls if call[1] != "GET"], [])
		self.assertIn("would run: gh api -X POST", output)
		self.assertIn("<<< @bob, x Thanks!", output)
		self.assertIn("Jira LPD-5: would assign to bob", output)

	def test_skips_a_changed_pull(self):
		self.github_pull(304, sha="new-sha")
		self.github_pull(305, state="closed")
		self.github_pull(306, assignees=["erin"])
		self.github_pull(307, assignees=["bob"])

		output = self.run_apply([
			self.item(304, "bob", "load"),
			self.item(305, "bob", "load"),
			self.item(306, "bob", "load"),
			self.item(307, "bob", "load"),
		])

		self.assertEqual(self.writes, [])
		self.assertEqual(output.count("SKIPPED"), 4)

	def test_mixed_pull_with_two_planned_reviewers(self):
		self.github_pull(308, assignees=["carol"])

		self.run_apply([
			self.item(308, "carol", "load"),
			self.item(308, "bob", "load"),
		])

		self.assertEqual(self.real_writes(), [
			["-X", "POST", f"repos/{REPO}/issues/308/assignees", "-f",
				"assignees[]=bob"]])

	def test_override_and_skip(self):
		self.github_pull(302)

		self.run_apply(
			[
				self.item(302, "alice", "load"),
				self.item(309, "carol", "load"),
			],
			reviewer=["302=bob"], skip=[309])

		self.assertEqual(self.comment_writes(302), [(
			["-X", "POST", f"repos/{REPO}/issues/302/comments", "-F",
				"body=@-"], "@bob, I assigned this review to you. Thanks!")])
		self.assertNotIn(f"repos/{REPO}/pulls/309", self.gh_paths)

	def test_override_to_self_posts_no_comment(self):
		with open(os.path.join(self.tool_dir, "config.local.yaml"), "a") as file:
			file.write("    frontend: [carol, me]\n")

		self.github_pull(302)

		self.run_apply([self.item(302, "alice", "load")], reviewer=["302=me"])

		self.assertEqual(self.comment_writes(), [])
		self.assertEqual(len(self.real_writes()), 1)

	def test_old_plan_exits(self):
		with self.assertRaises(SystemExit):
			self.run_apply([], created=ago(0.6))

		self.assertEqual(self.writes, [])


# Fit


class FitTest(TriageTestCase):
	"""compute_loads is a fake here. ComputeLoadsTest tests the real one."""

	def setUp(self):
		super().setUp()

		self.routes[f"repos/{UPSTREAM}/branches/master"] = {
			"commit": {"sha": UPSTREAM_SHA}}
		self.prefix_routes[f"repos/{UPSTREAM}/commits?author="] = []
		self.prefix_routes["search/issues"] = {"items": []}
		self.jira_routes = {
			"issue/": {"fields": {}}, "search/jql": {"issues": []}}
		self.loads = {
			login: {
				"completed": 0, "completed_count": 0, "open_count": 0,
				"open_decayed": 0, "open_flat": 0}
			for login in ("alice", "bob", "carol")}
		self.load_calls = 0

		def compute_loads(*arguments):
			self.load_calls += 1

			return json.loads(json.dumps(self.loads))

		patcher = mock.patch.object(triage, "compute_loads", compute_loads)

		patcher.start()
		self.addCleanup(patcher.stop)

		pulls = [
			(open_pull(201, "dave", created=3, labels=["Backend review needed"]),
				[("a/B.java", 10)]),
			(open_pull(
				202, "dave", created=2, labels=["Backend review needed"],
				title="LPD-1 Pull 202"),
				[("a/C.java", 10)]),
			(open_pull(203, "dave", created=1), [("a/b.png", 10)]),
			(open_pull(
				204, "dave", created=4,
				labels=["\U0001f50d Frontend review needed"]),
				[("a/b.ts", 10)]),
		]

		for pull, files in pulls:
			self.open_pulls.append(pull)
			self.routes[compare_path(pull)] = compare_page(files)

	def run_fit(self, login, pulls=(201, 202, 203, 204, 999), **values):
		output = io.StringIO()

		with contextlib.redirect_stdout(output):
			triage.fit(namespace(fit=login, pulls=list(pulls), **values))

		return dict(
			line.split("\t") for line in output.getvalue().splitlines())

	def story_of_bob(self):
		self.prefix_routes["search/issues"] = {"items": [{
			"assignees": [{"login": "bob"}], "number": 99,
			"title": "LPD-1 Earlier", "user": {"login": "dave"}}]}

	def test_best_follows_the_plan_order(self):
		self.assertEqual(self.run_fit("alice"), {
			"201": "best", "202": "ok", "203": "?", "204": "no-role"})

	def test_second_reviewer_gets_the_second_pull(self):
		self.assertEqual(self.run_fit("bob")["202"], "best")
		self.assertEqual(self.run_fit("bob")["201"], "ok")

	def test_front_reviewer(self):
		self.assertEqual(self.run_fit("carol"), {
			"201": "no-role", "202": "no-role", "203": "?", "204": "best"})

	def test_good_with_a_story_hit(self):
		self.loads["bob"]["completed"] = 1000
		self.story_of_bob()

		result = self.run_fit("bob")

		self.assertEqual(result["201"], "ok")
		self.assertEqual(result["202"], "good")

	def test_unavailable_login_stays_in_the_pool(self):
		day = triage.NOW.date().isoformat()

		with open(
				os.path.join(self.tool_dir, "availability.local.yaml"),
				"w") as file:
			file.write(f"- user: alice\n  out: {day}\n")

		self.assertEqual(self.run_fit("alice")["201"], "best")

	def test_cache(self):
		self.run_fit("bob")

		self.assertEqual(self.load_calls, 1)
		self.assertTrue(
			os.path.exists(os.path.join(self.cache_dir, "fit.json")))

		self.assertEqual(self.run_fit("bob")["202"], "best")
		self.assertEqual(self.load_calls, 1)

		self.open_pulls[1]["headRefOid"] = "new-sha"
		self.routes[compare_path(self.open_pulls[1])] = compare_page(
			[("a/C.java", 10)])

		self.run_fit("bob")

		self.assertEqual(self.load_calls, 2)

	def test_old_cache_entry_is_scored_again(self):
		self.run_fit("bob")

		path = os.path.join(self.cache_dir, "fit.json")

		with open(path) as file:
			cache = json.load(file)

		for entry in cache.values():
			entry["time"] = time.time() - triage.FIT_TTL - 1

		with open(path, "w") as file:
			json.dump(cache, file)

		self.run_fit("bob")

		self.assertEqual(self.load_calls, 2)

	def test_writes_nothing(self):
		self.story_of_bob()
		self.run_fit("bob")

		self.assertEqual(self.writes, [])
		self.assertEqual(
			[call for call in self.jira_calls if call[1] != "GET"], [])


if __name__ == "__main__":
	unittest.main()
