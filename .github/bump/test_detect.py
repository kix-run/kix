"""Tests for detect.py and readiness.py. They ask no registry and no upstream.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import datetime
import http.client
import io
import json
import os
import subprocess
import tempfile
import unittest
import urllib.error
from unittest import mock

import detect
import readiness

INDEX = "application/vnd.oci.image.index.v1+json"


def index(*platforms):
    return {
        "mediaType": INDEX,
        "manifests": [
            {"platform": dict(zip(("os", "architecture"), p.split("/")))}
            for p in platforms
        ]
        # An attestation entry, which names no real platform.
        + [{"platform": {"os": "unknown", "architecture": "unknown"}}],
    }


class Registry:
    """Stand in for `crane`, answering from a table of references."""

    def __init__(self, images, broken=()):
        self.images = images
        self.broken = set(broken)
        self.gets = []

    def __call__(self, command, ref):
        if ref in self.broken:
            return subprocess.CompletedProcess(
                [], 1, "", "Error: 429 Too Many Requests"
            )
        if ref not in self.images:
            return subprocess.CompletedProcess(
                [], 1, "", "Error: MANIFEST_UNKNOWN: manifest unknown"
            )
        found = self.images[ref]
        if command == "digest":
            return subprocess.CompletedProcess([], 0, "sha256:0\n", "")
        self.gets.append(ref)
        if command == "manifest":
            body = found if "manifests" in found else {"mediaType": "manifest"}
        else:
            body = found
        return subprocess.CompletedProcess([], 0, json.dumps(body), "")


class ReadinessTest(unittest.TestCase):
    def use(self, images, broken=()):
        registry = Registry(images, broken)
        original = readiness.crane
        readiness.crane = registry
        self.addCleanup(setattr, readiness, "crane", original)
        return registry

    def test_an_image_on_both_platforms_is_ready(self):
        self.use({"r:1": index("linux/amd64", "linux/arm64")})
        self.assertIsNone(readiness.problem("r:1", {"linux/amd64", "linux/arm64"}))

    def test_a_tag_the_registry_lacks_is_not_published(self):
        registry = self.use({})
        self.assertEqual(readiness.problem("r:2", {"linux/amd64"}), "not published")
        self.assertEqual(
            registry.gets, [], "a missing tag is asked about with HEAD only"
        )

    def test_a_missing_platform_is_named(self):
        self.use({"r:1": index("linux/amd64")})
        self.assertEqual(
            readiness.problem("r:1", {"linux/amd64", "linux/arm64"}),
            "no linux/arm64 build",
        )

    def test_a_single_platform_manifest_is_read_from_its_config(self):
        self.use({"r:1": {"os": "linux", "architecture": "amd64"}})
        self.assertIsNone(readiness.problem("r:1", {"linux/amd64"}))
        self.assertEqual(
            readiness.problem("r:1", {"linux/amd64", "linux/arm64"}),
            "no linux/arm64 build",
        )

    def test_a_registry_error_is_not_an_answer(self):
        self.use({}, broken={"r:1"})
        with self.assertRaises(readiness.CouldNotCheck):
            readiness.problem("r:1", {"linux/amd64"})

    def test_an_image_needs_the_platforms_of_the_one_it_replaces(self):
        self.use(
            {
                "both@old": index("linux/amd64", "linux/arm64", "linux/s390x"),
                "amd@old": index("linux/amd64"),
            }
        )
        self.assertEqual(readiness.needed("both@old"), {"linux/amd64", "linux/arm64"})
        self.assertEqual(readiness.needed("amd@old"), {"linux/amd64"})
        self.assertEqual(readiness.needed(None), {"linux/amd64"})
        self.assertEqual(readiness.needed("gone@old"), {"linux/amd64"})


def default_image(path, repository, tag="1.0.0"):
    return {"path": path, "repository": repository, "tag": tag, "digest": None}


class SourceChangesTest(unittest.TestCase):
    def test_a_new_tag_and_digest_from_the_same_repository_is_no_change(self):
        before = [default_image("image", "docker.io/velero/velero", "v1.18.4")]
        after = [default_image("image", "docker.io/velero/velero", "v1.19.0")]
        self.assertEqual(readiness.source_changes("velero", after, before), [])

    def test_another_repository_or_registry_is_a_change(self):
        before = [
            default_image("image", "docker.io/velero/velero"),
            default_image(
                "plugins.aws.image", "docker.io/velero/velero-plugin-for-aws"
            ),
        ]
        after = [
            default_image("image", "ghcr.io/velero/velero"),
            default_image("plugins.aws.image", "docker.io/other/velero-plugin-for-aws"),
        ]
        self.assertEqual(
            [i["line"] for i in readiness.source_changes("velero", after, before)],
            [
                "`velero.image` moved from `docker.io/velero/velero`"
                " to `ghcr.io/velero/velero`",
                "`velero.plugins.aws.image` moved from"
                " `docker.io/velero/velero-plugin-for-aws`"
                " to `docker.io/other/velero-plugin-for-aws`",
            ],
        )

    def test_a_new_image_option_is_a_change(self):
        after = [
            default_image("image", "docker.io/a/b"),
            default_image("helper.image", "quay.io/c/d"),
        ]
        self.assertEqual(
            readiness.source_changes(
                "pkg", after, [default_image("image", "docker.io/a/b")]
            ),
            [
                {
                    "repository": "quay.io/c/d",
                    "line": "`pkg.helper.image` is new and comes from `quay.io/c/d`",
                }
            ],
        )

    def test_an_option_with_no_default_image_is_no_change(self):
        before = [default_image("image", "docker.io/a/b")]
        after = [
            default_image("image", "docker.io/a/b"),
            default_image("extra.image", None, None),
        ]
        self.assertEqual(readiness.source_changes("pkg", after, before), [])


class CandidatesTest(unittest.TestCase):
    def test_tags_are_filtered_and_ordered_newest_first(self):
        tags = ["v1.2.0", "v1.10.0", "v1.9.3", "v1.11.0-rc.1", "nightly", "v2.0.0"]
        self.assertEqual(
            detect.matching(tags, {}, "1.9.0"),
            [
                ("2.0.0", "v2.0.0"),
                ("1.10.0", "v1.10.0"),
                ("1.9.3", "v1.9.3"),
                ("1.2.0", "v1.2.0"),
            ],
        )

    def test_track_and_skip_and_a_tag_pattern(self):
        entry = {
            "tags": r"^REL_(\d+_\d+)$",
            "track": "major",
            "skip": {"18.8": "broken"},
        }
        tags = ["REL_18_7", "REL_18_8", "REL_18_9", "REL_19_0", "REL_17_9"]
        self.assertEqual(
            detect.matching(tags, entry, "18.6"),
            [("18.9", "REL_18_9"), ("18.7", "REL_18_7")],
        )

    def test_through_minor_finishes_the_pinned_minor_first(self):
        newer = [("1.11.2", "a"), ("1.10.4", "b"), ("1.10.0", "c"), ("1.9.3", "d")]
        self.assertEqual(detect.in_reach(newer, "1.9.1", "minor"), [("1.9.3", "d")])

    def test_through_minor_then_takes_the_next_minor(self):
        newer = [("2.0.0", "z"), ("1.11.2", "a"), ("1.10.4", "b"), ("1.10.0", "c")]
        self.assertEqual(
            detect.in_reach(newer, "1.9.3", "minor"), [("1.10.4", "b"), ("1.10.0", "c")]
        )

    def test_without_through_every_newer_version_is_in_reach(self):
        newer = [("1.11.2", "a"), ("1.9.3", "d")]
        self.assertEqual(detect.in_reach(newer, "1.9.1", None), newer)

    def test_an_unknown_through_is_refused(self):
        with self.assertRaises(RuntimeError):
            detect.in_reach([("1.1.0", "a")], "1.0.0", "patch")


def image(ref, replaces="pinned"):
    return {"path": "image", "ref": ref, "replaces": replaces}


class PickTest(unittest.TestCase):
    def pick(self, newer, images, published, broken=()):
        def look(ref, need):
            if ref in broken:
                raise readiness.CouldNotCheck("429")
            return None if ref in published else "not published"

        return detect.pick(newer, images, look=look, need=lambda _: {"linux/amd64"})

    # ClickHouse on 23 Nov 2026: 26.8.45.6 was tagged an hour before its
    # image was pushed, and 26.8.44.3 had been published the day before.
    def test_an_older_published_release_is_taken_while_the_newest_waits(self):
        newer = [("26.8.45.6", "v26.8.45.6-lts"), ("26.8.44.3", "v26.8.44.3-lts")]
        images = {v: [image(f"clickhouse:{v}")] for v, _ in newer}
        found, not_ready = self.pick(newer, images, {"clickhouse:26.8.44.3"})
        self.assertEqual(found, ("26.8.44.3", "v26.8.44.3-lts"))
        self.assertEqual(
            not_ready, [("26.8.45.6", "`clickhouse:26.8.45.6`: not published")]
        )

    # echo-server on the same day: neither newer nginx release had an image.
    def test_no_target_when_no_newer_release_is_published(self):
        newer = [("1.30.8", "release-1.30.8"), ("1.30.7", "release-1.30.7")]
        images = {v: [image(f"nginx:{v}-alpine")] for v, _ in newer}
        found, not_ready = self.pick(newer, images, set())
        self.assertIsNone(found)
        self.assertEqual([v for v, _ in not_ready], ["1.30.8", "1.30.7"])

    def test_every_image_of_a_release_must_be_published(self):
        newer = [("2.0.0", "v2.0.0"), ("1.9.0", "v1.9.0")]
        images = {
            v: [image(f"operator:v{v}", "a"), image(f"operand:v{v}", "b")]
            for v, _ in newer
        }
        published = {"operator:v2.0.0", "operator:v1.9.0", "operand:v1.9.0"}
        found, not_ready = self.pick(newer, images, published)
        self.assertEqual(found, ("1.9.0", "v1.9.0"))
        self.assertEqual(not_ready, [("2.0.0", "`operand:v2.0.0`: not published")])

    def test_a_release_with_no_image_to_check_is_taken(self):
        found, not_ready = self.pick([("1.19.0", "v1.19.0")], {"1.19.0": []}, set())
        self.assertEqual(found, ("1.19.0", "v1.19.0"))
        self.assertEqual(not_ready, [])

    def test_an_unanswered_newer_release_stops_the_choice(self):
        newer = [("2.0.0", "v2.0.0"), ("1.9.0", "v1.9.0")]
        images = {v: [image(f"app:v{v}")] for v, _ in newer}
        with self.assertRaises(readiness.CouldNotCheck):
            self.pick(newer, images, {"app:v1.9.0"}, broken={"app:v2.0.0"})

    def test_a_release_that_must_wait_gives_way_to_an_older_one(self):
        newer = [("1.2.5", "v1.2.5"), ("1.2.4", "v1.2.4")]
        images = {v: [image(f"app:{v}")] for v, _ in newer}
        found, not_ready = detect.pick(
            newer,
            images,
            look=lambda ref, _: None,
            need=lambda _: {"linux/amd64"},
            wait=lambda tag: "it is new" if tag == "v1.2.5" else None,
        )
        self.assertEqual(found, ("1.2.4", "v1.2.4"))
        self.assertEqual(not_ready, [("1.2.5", "it is new")])


class TooNewTest(unittest.TestCase):
    def why(self, body, day, today):
        release = {"published_at": f"{day}T23:10:00Z", "body": body}
        today = datetime.date.fromisoformat(today)
        return detect.too_new("v1", release, "repo", today)

    def test_a_release_waits_three_days(self):
        self.assertEqual(
            self.why("Bug fixes", "2026-12-29", "2026-12-31"),
            "it came out on 2026-12-29, so it waits until 2027-01-01",
        )
        self.assertIsNone(self.why("Bug fixes", "2026-12-29", "2027-01-01"))
        self.assertIsNotNone(self.why(None, "2026-12-29", "2026-12-30"))

    def test_a_security_fix_does_not_wait(self):
        for body in (
            "Fixes CVE-2026-1234",
            "See GHSA-aaaa-bbbb-cccc",
            "### Security\n- a fix",
            "Closes a vulnerability",
        ):
            self.assertIsNone(self.why(body, "2026-12-29", "2026-12-29"), body)
        self.assertIsNotNone(
            self.why("Set securityContext", "2026-12-29", "2026-12-29")
        )

    def test_a_tag_without_a_release_uses_the_day_of_the_tag(self):
        with tempfile.TemporaryDirectory() as d:
            env = {
                "GIT_AUTHOR_DATE": "2026-12-01T00:00:00Z",
                "GIT_COMMITTER_DATE": "2026-12-28T23:30:00-05:00",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "PATH": os.environ["PATH"],
            }
            who = ["-c", "user.name=a", "-c", "user.email=a@example.com"]
            for args in (
                ["init", "--quiet"],
                [*who, "commit", "--quiet", "--allow-empty", "-m", "one"],
                [*who, "tag", "-a", "v1", "-m", "v1"],
            ):
                subprocess.run(["git", "-C", d, *args], check=True, env=env)
            url = f"file://{d}"
            self.assertEqual(detect.tag_day(url, "v1"), datetime.date(2026, 12, 29))
            why = detect.too_new("v1", None, url, datetime.date(2026, 12, 30))
            self.assertIn("2027-01-01", why)


class OnePerFolderTest(unittest.TestCase):
    def bump(self, name, *dirs):
        return {"name": name, "dirs": list(dirs)}

    def names(self, bumps):
        return [b["name"] for b in bumps]

    def test_the_first_of_two_bumps_of_one_folder_starts(self):
        bumps = [
            self.bump("ceph-squid", "ceph-cluster"),
            self.bump("ceph-tentacle", "ceph-cluster"),
            self.bump("metabase", "metabase"),
        ]
        free, held = detect.one_per_folder(bumps, {})
        self.assertEqual(self.names(free), ["ceph-squid", "metabase"])
        self.assertEqual(self.names(held), ["ceph-tentacle"])
        self.assertIn("ceph-squid", held[0]["why"])

    def test_one_shared_folder_of_several_is_enough_to_wait(self):
        bumps = [
            self.bump("clickhouse", "clickhouse", "clickhouse-cluster"),
            self.bump(
                "clickhouse-operator", "clickhouse-operator", "clickhouse-cluster"
            ),
        ]
        free, held = detect.one_per_folder(bumps, {})
        self.assertEqual(self.names(free), ["clickhouse"])
        self.assertEqual(self.names(held), ["clickhouse-operator"])

    def test_a_run_that_github_lost_does_not_count_as_running(self):
        now = datetime.datetime(2026, 1, 2, tzinfo=datetime.UTC)
        run = {"status": "queued", "conclusion": None}
        for began, state in (
            ("2026-01-01T20:00:00Z", "queued"),
            ("2026-01-01T11:00:00Z", "lost"),
        ):
            self.assertEqual(detect.state(run | {"created_at": began}, now), state)
        ended = {"status": "completed", "conclusion": "failure"}
        self.assertEqual(detect.state(ended | {"created_at": began}, now), "failure")
        self.assertEqual(detect.next_try([("lost", 1, 1)]), (1, None))

    def test_a_running_bump_holds_every_folder_it_may_change(self):
        sources = {
            "clickhouse": {
                "packages": ["experimental.clickhouse"],
                "also": ["experimental.clickhouse-database"],
            }
        }
        runs = {
            ("clickhouse", "2"): [("in_progress", 7, 1)],
            # A name that is no longer in sources.toml.
            ("gone", "1"): [("queued", 8, 1)],
        }
        busy = detect.running_folders(sources, runs)
        self.assertEqual(
            busy,
            {
                "kix/packages/experimental/clickhouse": "clickhouse",
                "kix/packages/experimental/clickhouse-database": "clickhouse",
            },
        )
        free, held = detect.one_per_folder(
            [self.bump("other", "kix/packages/experimental/clickhouse-database")], busy
        )
        self.assertEqual((free, self.names(held)), ([], ["other"]))

    def test_a_package_with_a_release_every_day_does_not_hold_up_another(self):
        bumps = [
            self.bump("clickhouse", "a", "b") | {"step": "patch"},
            self.bump("clickhouse-operator", "b", "c") | {"step": "minor"},
        ]
        runs = {
            ("clickhouse", "26.8.78.4"): [("success", 90, 1)],
            ("clickhouse", "26.8.77.10"): [("success", 80, 1)],
            ("clickhouse-operator", "0.28.0"): [("success", 70, 1)],
        }
        free, _ = detect.one_per_folder(detect.in_turn(bumps, runs), {})
        self.assertEqual(self.names(free), ["clickhouse-operator"])
        runs["clickhouse-operator", "0.28.1"] = [("failure", 95, 1)]
        free, _ = detect.one_per_folder(detect.in_turn(bumps, runs), {})
        self.assertEqual(self.names(free), ["clickhouse"])

    def test_without_an_earlier_bump_the_smallest_step_goes_first(self):
        steps = {"a": "major", "b": "minor", "c": "patch", "d": "patch"}
        bumps = [self.bump(n, n) | {"step": s} for n, s in steps.items()]
        self.assertEqual(self.names(detect.in_turn(bumps, {})), ["c", "d", "b", "a"])

    def test_a_package_with_every_days_waits_for_its_turn(self):
        merged = datetime.date(2026, 12, 28)
        entry = {"every-days": 7}
        why = detect.not_yet(entry, merged, datetime.date(2027, 1, 3))
        self.assertIn("at most every 7 days, last on 2026-12-28", why)
        self.assertIn("its turn is on 2027-01-04", why)
        self.assertIsNone(detect.not_yet(entry, merged, datetime.date(2027, 1, 4)))
        self.assertIsNone(detect.not_yet({}, merged, merged))
        self.assertIsNone(detect.not_yet(entry, None, merged))

    def test_the_day_of_a_merge_comes_from_the_closed_pull_request(self):
        def item(state, target, closed_at):
            return {
                "state": state,
                "closed_at": closed_at,
                "body": f"<!-- bump-target: clickhouse {target} -->",
            }

        items = [
            item("open", "3", None),
            item("closed", "2", "2026-12-28T11:57:03Z"),
            item("closed", "1", "2026-12-20T11:57:03Z"),
        ]
        with mock.patch.object(detect, "pages", side_effect=[items, [], []]):
            _, _, closed, _ = detect.handled()
        self.assertEqual(
            closed,
            {
                ("clickhouse", "2"): datetime.date(2026, 12, 28),
                ("clickhouse", "1"): datetime.date(2026, 12, 20),
            },
        )

    def test_a_finished_bump_holds_no_folder(self):
        sources = {"a": {"packages": ["a"]}}
        runs = {("a", "1"): [("success", 1, 1), ("failure", 2, 1)]}
        self.assertEqual(detect.running_folders(sources, runs), {})


class ApiTest(unittest.TestCase):
    def ask(self, *answers, data=None):
        with mock.patch("urllib.request.urlopen", side_effect=answers) as urlopen:
            try:
                return detect.api("x", data), urlopen.call_count
            except (OSError, http.client.HTTPException) as e:
                return type(e), urlopen.call_count

    def test_a_read_that_breaks_off_is_repeated(self):
        cut = http.client.IncompleteRead(b"", 10)
        self.assertEqual(self.ask(cut, io.BytesIO(b"[1]")), ([1], 2))
        self.assertEqual(self.ask(cut, cut, cut), (http.client.IncompleteRead, 3))

    def test_a_refused_request_is_not_repeated(self):
        refused = urllib.error.HTTPError("x", 404, "", None, None)
        self.assertEqual(self.ask(refused), (urllib.error.HTTPError, 1))

    def test_a_request_that_starts_something_is_sent_once(self):
        cut = http.client.IncompleteRead(b"", 10)
        self.assertEqual(self.ask(cut, data={}), (http.client.IncompleteRead, 1))


if __name__ == "__main__":
    unittest.main()
