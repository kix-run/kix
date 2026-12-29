"""Tests for library_images.py. They ask no registry."""

import json
import re
import unittest
from pathlib import Path
from unittest import mock

import library_images as li

PIN = {"repository": "example/curl", "tag": "8.14.1", "digest": "sha256:old"}
CURL = li.FOLLOW["curl"]


class Newer(unittest.TestCase):
    def test_the_newest_version_is_first(self):
        tags = ["8.9.0", "8.14.1", "8.24.0", "8.15.0", "latest", "8.25.0-rc1"]
        self.assertEqual(li.newer_tags(tags, "8.14.1", CURL), ["8.24.0", "8.15.0"])

    def test_python_stays_on_its_minor_version(self):
        tags = ["3.13.9-slim", "3.13.11-slim", "3.14.2-slim", "3.13.12", "3.13-slim"]
        got = li.newer_tags(tags, "3.13.9-slim", li.FOLLOW["python"])
        self.assertEqual(got, ["3.13.11-slim"])

    def test_a_pinned_tag_without_a_full_version_is_refused(self):
        with self.assertRaises(ValueError):
            li.newer_tags([], "3.13-slim", li.FOLLOW["python"])


class Moved(unittest.TestCase):
    def move(self, problems):
        answers = {"ls": ["8.14.1", "8.15.0", "8.24.0"], "digest": ["sha256:new"]}
        with (
            mock.patch.object(li, "ask", lambda what, _: answers[what]),
            mock.patch.object(li.readiness, "needed", lambda _: {"linux/amd64"}),
            mock.patch.object(
                li.readiness, "problem", lambda ref, _: problems.get(ref)
            ),
        ):
            return li.moved(PIN, CURL)

    def test_the_tag_and_the_digest_move_together(self):
        self.assertEqual(self.move({}), PIN | {"tag": "8.24.0", "digest": "sha256:new"})

    def test_a_version_without_a_build_for_a_platform_is_passed_over(self):
        got = self.move({"example/curl:8.24.0": "no linux/arm64 build"})
        self.assertEqual(got["tag"], "8.15.0")

    def test_the_pin_stays_when_no_newer_version_is_ready(self):
        problems = {f"example/curl:{v}": "not published" for v in ("8.24.0", "8.15.0")}
        self.assertEqual(self.move(problems), PIN)


class Pins(unittest.TestCase):
    def test_each_pin_is_whole_and_has_a_rule(self):
        pins = json.loads((Path(__file__).parents[2] / li.PINS).read_text())
        self.assertEqual(set(pins), set(li.FOLLOW))
        for name, pin in pins.items():
            self.assertIsNotNone(li.version(pin["tag"], li.FOLLOW[name]), name)
            self.assertTrue(re.fullmatch(r"sha256:[0-9a-f]{64}", pin["digest"]), name)


if __name__ == "__main__":
    unittest.main()
