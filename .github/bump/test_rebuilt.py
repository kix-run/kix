"""Tests for rebuilt.py. They ask no registry and build nothing.

Run from the repository root:
    python3 -m unittest discover -s .github/bump -p 'test_*.py'
"""

import contextlib
import datetime
import io
import json
import os
import re
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

import detect
import readiness
import rebuilt

DAY = datetime.date(2026, 12, 31)
WAIT = datetime.timedelta(days=3)
OLD, NEW, OTHER = (f"sha256:{c * 64}" for c in "abc")
BOTH = ("linux/amd64", "linux/arm64")


def image(layers, platforms=BOTH, **settings):
    return {p: {"layers": layers, "settings": settings} for p in platforms}


class Registry:
    """Stand in for `crane`. `tags` maps a tag to a digest, `images` a digest to it."""

    def __init__(self, tags, images):
        self.tags, self.images, self.reads = tags, images, []

    def answer(self, body):
        text = body if isinstance(body, str) else json.dumps(body)
        return subprocess.CompletedProcess([], 0, text + "\n", "")

    def __call__(self, command, ref):
        digest, _, platform = ref.partition("@")[2].partition("/")
        digest = digest or self.tags.get(ref)
        if digest not in self.images:
            return subprocess.CompletedProcess([], 1, "", "Error: MANIFEST_UNKNOWN")
        if command == "digest":
            return self.answer(digest)
        self.reads.append(ref)
        found = self.images[digest]
        if command == "manifest":
            return self.answer(
                {
                    "manifests": [
                        {
                            "platform": dict(zip(("os", "architecture"), p.split("/"))),
                            # The digest of one platform's image.
                            "digest": f"{digest}/{p}",
                        }
                        for p in found
                    ]
                }
            )
        one = found[platform]
        return self.answer(
            {
                "created": "2026-01-01T00:00:00Z",
                "config": {"Labels": {"built": digest}} | one["settings"],
                "rootfs": {"diff_ids": one["layers"]},
            }
        )


class CheckTest(unittest.TestCase):
    def setUp(self):
        rebuilt.manifests.cache_clear()
        rebuilt.contents.cache_clear()

    def check(self, old, new, pushed=datetime.date(2026, 12, 20)):
        images = {OLD: old, NEW: new}
        self.registry = Registry({"r:1": NEW}, {d: i for d, i in images.items() if i})
        with (
            mock.patch.object(readiness, "crane", self.registry),
            mock.patch.object(rebuilt, "pushed", lambda *_: pushed),
        ):
            return rebuilt.check("r", "1", OLD, WAIT, DAY)

    def test_other_layers_are_a_new_build(self):
        self.assertEqual(self.check(image(["1"]), image(["2"])), (NEW, None))

    def test_other_settings_are_a_new_build(self):
        self.assertEqual(
            self.check(image(["1"], User="1"), image(["1"], User="2")), (NEW, None)
        )

    def test_one_changed_platform_is_enough(self):
        new = image(["1"], BOTH[:1]) | image(["2"], BOTH[1:])
        self.assertEqual(self.check(image(["1"]), new), (NEW, None))

    def test_another_index_of_the_same_image_is_none(self):
        # The labels differ here, as they do in every build.
        self.assertEqual(self.check(image(["1"]), image(["1"])), (None, None))

    def test_a_build_without_a_platform_of_today_does_not_come(self):
        new, why = self.check(image(["1"]), image(["2"], BOTH[:1]))
        self.assertIsNone(new)
        self.assertIn("no linux/arm64 image", why)

    def test_a_pinned_build_that_the_registry_deleted_is_replaced(self):
        self.assertEqual(self.check(None, image(["2"])), (NEW, None))

    def test_each_manifest_is_read_once(self):
        # Docker Hub allows a limited number of reads an hour.
        self.check(image(["1"]), image(["2"]))
        self.check(image(["1"]), image(["2"]))
        self.assertEqual(len(self.registry.reads), 0)
        rebuilt.manifests.cache_clear()
        rebuilt.contents.cache_clear()
        self.check(image(["1"]), image(["2"]))
        self.assertEqual(
            len(self.registry.reads), 4, "two indexes, and one platform of each"
        )

    def test_a_build_waits_as_long_as_a_release(self):
        two_days = DAY - datetime.timedelta(days=2)
        new, why = self.check(image(["1"]), image(["2"]), pushed=two_days)
        self.assertIsNone(new)
        self.assertIn("waits until 2027-01-01", why)
        three_days = DAY - WAIT
        self.assertEqual(
            self.check(image(["1"]), image(["2"]), pushed=three_days), (NEW, None)
        )

    def test_a_tag_that_is_gone_is_no_new_build(self):
        with mock.patch.object(readiness, "crane", Registry({}, {})):
            self.assertEqual(rebuilt.check("r", "1", OLD, WAIT, DAY), (None, None))


class PushedTest(unittest.TestCase):
    def day(self, repository, answer):
        asked = []

        def get(url):
            asked.append(url)
            return answer

        with mock.patch.object(rebuilt, "get", get):
            day = rebuilt.pushed(repository, "1.0", lambda: "2026-05-13T00:00:00Z")
            return day, asked

    def test_the_registry_says_since_when(self):
        day, asked = self.day(
            "docker.io/library/busybox", {"tag_last_pushed": "2026-12-28T23:30:00Z"}
        )
        self.assertEqual(day, datetime.date(2026, 12, 28))
        self.assertIn("/library/repositories/busybox/tags/1.0", asked[0])
        day, _ = self.day("quay.io/a/b", {"tags": [{"start_ts": 1798000000}]})
        self.assertEqual(day, datetime.date(2026, 12, 23))

    def test_another_registry_leaves_the_date_in_the_image(self):
        self.assertEqual(
            self.day("ghcr.io/a/b", None), (datetime.date(2026, 5, 13), [])
        )

    def test_no_date_is_an_error_and_not_an_old_build(self):
        with self.assertRaises(readiness.CouldNotCheck):
            self.day("quay.io/a/b", {"tags": []})


class PackagesTest(unittest.TestCase):
    def test_a_digest_moves_in_the_folder_that_holds_it(self):
        def pin(repository, digest):
            return {"path": "image", "repository": repository, "tag": "1"} | {
                "digest": digest
            }

        images = {
            "stable": {"app": [pin("app", OLD)], "app-worker": [pin("worker", NEW)]},
            "experimental": {"db": [pin("python", OTHER), pin("db", None)]},
        }
        held = {OLD: {"stable.app", "stable.other"}, NEW: {"stable.app"}}
        self.assertEqual(
            rebuilt.pins(images, held),
            {
                ("stable.app", "app", "1", OLD): {"stable.app"},
                ("stable.app", "worker", "1", NEW): {"stable.app-worker"},
            },
            "an image of the library has no folder and is left out",
        )

    def test_a_registry_that_refuses_is_one_line(self):
        errors = [("docker.io/a", "429"), ("quay.io/b", "500"), ("docker.io/c", "429")]
        self.assertEqual(
            rebuilt.by_registry(errors),
            [
                ("images on `docker.io` (2), such as `docker.io/a`", "429"),
                ("images on `quay.io` (1), such as `quay.io/b`", "500"),
            ],
        )

    def test_a_later_build_is_another_target(self):
        one = rebuilt.target([{"new": NEW}])
        self.assertEqual(one, "build-" + "b" * 12)
        two = rebuilt.target([{"new": NEW}, {"new": OTHER}])
        self.assertRegex(two, r"^build-[0-9a-f]{12}$")
        self.assertNotIn(two, (one, rebuilt.target([{"new": OTHER}])))

    def test_only_the_digest_and_a_record_change(self):
        images = [{"repository": "docker.io/a/b", "tag": "1.0", "old": OLD, "new": NEW}]
        here = os.getcwd()
        with tempfile.TemporaryDirectory() as d:
            self.addCleanup(os.chdir, here)
            os.chdir(d)
            package = Path("kix/packages/experimental/app/default.nix")
            package.parent.mkdir(parents=True)
            Path("changes").mkdir()
            package.write_text(f'tag = "1.0"; digest = "{OLD}"; other = "{OTHER}";')
            rebuilt.apply("experimental.app", images)
            self.assertEqual(
                package.read_text(),
                f'tag = "1.0"; digest = "{NEW}"; other = "{OTHER}";',
            )
            text = Path("changes/rebuilt-experimental-app.md").read_text()
            header = tomllib.loads(text.split("+++")[1])
            self.assertEqual(header, {"kind": "note", "packages": ["experimental/app"]})
            self.assertIn(f"docker.io/a/b:1.0@{NEW}", text)
            with self.assertRaises(SystemExit):
                rebuilt.apply("experimental.app", images)
            os.chdir(here)


class TestsTest(unittest.TestCase):
    code = {
        "app": "packages.app packages.db",
        "db": "packages.db",
        "web": "packages.experimental.db",
    }
    covers = {"app": ["stable.app"], "db": [], "web": []}

    def fits(self, package, stores):
        return rebuilt.tests_for(package, self.code, self.covers, stores)

    def test_a_package_that_stores_data_needs_a_test_that_reads_it(self):
        self.assertEqual(self.fits("stable.app", stores=True), ["app"])
        self.assertEqual(
            self.fits("stable.db", stores=True),
            [],
            "the data script of `app` says nothing about `db`",
        )

    def test_a_store_without_a_data_test_stops_the_run(self):
        with (
            mock.patch.object(
                rebuilt, "read_clusters", lambda: (self.code, self.covers)
            ),
            mock.patch.object(rebuilt.upgrade, "stores_data", lambda folders: True),
            mock.patch("sys.argv", ["rebuilt.py", "tests", "stable.app", "stable.db"]),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()) as err,
        ):
            self.assertEqual(rebuilt.main(), 1)
        self.assertIn("stable.db stores data, and no data script", err.getvalue())
        self.assertNotIn("stable.app", err.getvalue())

    def test_the_run_cannot_pass_the_step_that_stops_it(self):
        text = Path(".github/workflows/bump-rebuilt.yml").read_text()
        test, publish = text.split("\n  publish:\n")
        step = test.split(f"- name: {detect.UNTESTED_STEP}\n")[1].split("\n      - ")[0]
        self.assertIn('rebuilt.py tests "${users[@]}"', step)
        self.assertNotIn("continue-on-error", text)
        # A condition without a status function also needs `test` to succeed.
        self.assertEqual(
            re.findall(r"if: (.*)", publish), ["github.ref == 'refs/heads/main'"]
        )
        self.assertRegex(publish, r"^    needs: test\n")

    def test_another_package_needs_a_cluster_that_deploys_it(self):
        self.assertEqual(self.fits("stable.db", stores=False), ["db", "app"])
        self.assertEqual(self.fits("experimental.db", stores=False), ["web"])
        self.assertEqual(self.fits("stable.none", stores=False), [])

    def test_a_cluster_counts_only_when_it_deploys_the_new_build(self):
        images = [
            {"repository": "app", "tag": "1", "new": NEW},
            {"repository": "init", "tag": "2", "new": OTHER},
        ]
        found = {"stable.app": ["a", "b"], "stable.worker": ["b"]}
        both = {"a": "nothing new", "b": f"{NEW} {OTHER}"}
        self.assertEqual(rebuilt.clusters(images, found, both.get), (["b"], []))
        one = {"a": NEW, "b": NEW}
        self.assertEqual(
            rebuilt.clusters(images, found, one.get), (["a", "b"], ["init:2"])
        )

    def test_every_data_script_names_what_it_covers(self):
        code, covers = rebuilt.read_clusters()
        for script in Path("clusters").glob("test-*.data.sh"):
            key = script.name.removeprefix("test-").removesuffix(".data.sh")
            self.assertTrue(covers.get(key), f"{script} has no line `# covers:`")
            for package in covers[key]:
                folder = rebuilt.folder(package)
                self.assertTrue(Path(folder).is_dir(), f"{script}: {package}")
                self.assertTrue(rebuilt.upgrade.stores_data([folder]), package)
                name = re.sub(r"^stable\.", "", package)
                self.assertRegex(code[key], rf"\b{re.escape(name)}\b", script)


class DetectTest(unittest.TestCase):
    build = {
        "name": "stable.app",
        "target": "build-1",
        "dirs": ["kix/packages/stable/app"],
    }

    def why(self, targets=(), open_dirs=(), runs=None, busy=None):
        start, wait = detect.new_builds(
            [self.build], set(targets), set(open_dirs), runs or {}, busy or {}
        )
        return wait[0]["why"] if wait else start[0]["try"]

    def test_a_new_version_comes_first(self):
        folder = self.build["dirs"][0]
        self.assertEqual(self.why(), 1)
        self.assertIn("app changes the same", self.why(busy={folder: "app"}))
        self.assertIn("open issue or pull", self.why(open_dirs=[folder]))

    def test_a_build_is_handled_once(self):
        key = ("stable.app", "build-1")
        self.assertIn("names this build", self.why(targets=[key]))
        failed = [("failure", 7, 1)]
        with mock.patch.object(detect, "pages", lambda *_, **__: []):
            self.assertEqual(self.why(runs={key: failed}), 2)
            self.assertIn("3 bump runs", self.why(runs={key: [("failure", 7, 3)]}))
        self.assertIn("is running", self.why(runs={key: [("queued", 7, 1)]}))

    def test_a_run_without_a_test_does_not_use_up_a_try(self):
        self.assertEqual(
            detect.next_try([("failure", 7, 1)], reason=lambda _: "untested"),
            (1, None),
        )
        step = {"name": detect.UNTESTED_STEP, "conclusion": "failure"}
        with mock.patch.object(detect, "pages", lambda *_: [{"steps": [step]}]):
            self.assertEqual(detect.reason(7), "untested")

    def test_a_running_build_holds_the_folder(self):
        runs = {
            ("stable.app", "build-1"): [("queued", 7, 1)],
            ("workflow-test", "0.0.0"): [("queued", 8, 1)],
        }
        self.assertEqual(
            detect.running_folders({}, runs), {self.build["dirs"][0]: "stable.app"}
        )


if __name__ == "__main__":
    unittest.main()
