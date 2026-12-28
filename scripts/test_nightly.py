"""Tests for nightly.py. Run from scripts/: python3 -m unittest -v test_nightly"""

import re
import tempfile
import unittest
from pathlib import Path

import nightly

STAMP = "202612190317"

# The regular expression semver.org gives. Unlike nightly.VERSION, it refuses
# a numeric identifier with a leading zero, as Cargo does.
SEMVER = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?$"
)


class VersionOrder(unittest.TestCase):
    def test_a_nightly_sorts_below_the_release_and_its_candidates(self):
        ordered = [
            "0.13.0",
            "0.14.0-nightly.202612180317",
            "0.14.0-nightly.202612190317",
            "0.14.0-rc.1",
            "0.14.0-rc.1.nightly.202612200317",
            "0.14.0-rc.2",
            "0.14.0",
        ]
        self.assertEqual(sorted(reversed(ordered), key=nightly.version_key), ordered)


class NextVersion(unittest.TestCase):
    def test_a_minor_bump_gives_a_nightly_of_the_next_minor(self):
        self.assertEqual(
            nightly.next_version("0.13.0", {"0.13.0"}, "minor", STAMP),
            ("0.14.0-nightly.202612190317", "0.14.0"),
        )

    def test_a_patch_bump_gives_a_nightly_of_the_next_patch(self):
        self.assertEqual(
            nightly.next_version("0.13.0", {"0.13.0"}, "patch", STAMP),
            ("0.13.1-nightly.202612190317", "0.13.1"),
        )

    def test_a_release_candidate_gets_a_nightly_after_it(self):
        self.assertEqual(
            nightly.next_version(
                "0.14.0-rc.1", {"0.13.0", "0.14.0-rc.1"}, "minor", STAMP
            ),
            ("0.14.0-rc.1.nightly.202612190317", "0.14.0"),
        )

    def test_no_records_means_no_nightly(self):
        version, reason = nightly.next_version("0.13.0", {"0.13.0"}, "none", STAMP)
        self.assertIsNone(version)
        self.assertIn("no unreleased change records", reason)

    def test_a_release_being_published_means_no_nightly(self):
        version, reason = nightly.next_version("0.14.0", {"0.13.0"}, "minor", STAMP)
        self.assertIsNone(version)
        self.assertIn("no tag v0.14.0", reason)

    def test_a_nightly_already_published_today_is_not_made_again(self):
        version, reason = nightly.next_version(
            "0.13.0", {"0.13.0", "0.14.0-nightly.202612190317"}, "minor", STAMP
        )
        self.assertIsNone(version)
        self.assertIn("already published", reason)

    def test_two_builds_on_one_day_get_their_own_versions(self):
        first, _ = nightly.next_version("0.13.0", {"0.13.0"}, "minor", "202612190317")
        second, _ = nightly.next_version(
            "0.13.0", {"0.13.0", first}, "minor", "202612191442"
        )
        self.assertEqual(second, "0.14.0-nightly.202612191442")
        self.assertLess(nightly.version_key(first), nightly.version_key(second))

    def test_a_build_before_ten_is_a_version_cargo_accepts(self):
        # The form YYYYMMDD.HHMM made 0830 an identifier with a leading zero.
        for cargo, tags in (
            ("0.13.0", {"0.13.0"}),
            ("0.14.0-rc.1", {"0.13.0", "0.14.0-rc.1"}),
        ):
            version, _ = nightly.next_version(cargo, tags, "minor", "202612200830")
            self.assertRegex(version, SEMVER)

    def test_a_bad_date_is_refused(self):
        with self.assertRaises(ValueError):
            nightly.next_version("0.13.0", {"0.13.0"}, "minor", "20261219")
        with self.assertRaises(ValueError):
            nightly.next_version("0.13.0", {"0.13.0"}, "minor", "20261219.0317")


class LastNightly(unittest.TestCase):
    def test_the_newest_nightly_is_found(self):
        tags = {
            "0.13.0",
            "0.14.0-rc.1",
            "0.14.0-nightly.202612300317",
            "0.14.0-rc.1.nightly.202612310317",
        }
        self.assertEqual(nightly.last_nightly(tags), "0.14.0-rc.1.nightly.202612310317")

    def test_a_nightly_of_the_earlier_form_is_found_and_sorts_first(self):
        # 0.14.0-nightly.20261219.1051 was published before the form changed.
        tags = {"0.13.0", "0.14.0-nightly.20261219.1051"}
        self.assertEqual(nightly.last_nightly(tags), "0.14.0-nightly.20261219.1051")
        tags.add("0.14.0-nightly.202612200830")
        self.assertEqual(nightly.last_nightly(tags), "0.14.0-nightly.202612200830")

    def test_the_day_of_a_nightly_in_each_form(self):
        for version in (
            "0.14.0-nightly.202612190317",
            "0.14.0-rc.1.nightly.202612190317",
            "0.14.0-nightly.20261219.1051",
        ):
            self.assertEqual(nightly.day_of(version), "20261219")

    def test_no_nightly(self):
        self.assertIsNone(nightly.last_nightly({"0.13.0", "0.14.0-rc.1"}))


CARGO_TOML = """[workspace]
members = ["kix-cli"]

[workspace.package]
version = "0.13.0"
edition = "2024"

[workspace.dependencies]
serde = { version = "0.13.0" }
"""

LOCK = """# This file is automatically @generated by Cargo.
version = 4

[[package]]
name = "kix-cli"
version = "0.13.0"
dependencies = [
 "serde",
]

[[package]]
name = "kix-fuzz"
version = "0.0.0"

[[package]]
name = "serde"
version = "0.13.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
"""


class SetVersion(unittest.TestCase):
    def test_the_workspace_and_its_own_crates_get_the_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "cli" / "fuzz").mkdir(parents=True)
            (root / "cli" / "Cargo.toml").write_text(CARGO_TOML)
            (root / "cli" / "Cargo.lock").write_text(LOCK)
            (root / "cli" / "fuzz" / "Cargo.lock").write_text(LOCK)

            nightly.set_version("0.14.0-nightly.202612190317", root)

            toml = (root / "cli" / "Cargo.toml").read_text()
            self.assertIn(
                '[workspace.package]\nversion = "0.14.0-nightly.202612190317"\n', toml
            )
            self.assertIn('serde = { version = "0.13.0" }', toml)
            for lock in (
                root / "cli" / "Cargo.lock",
                root / "cli" / "fuzz" / "Cargo.lock",
            ):
                text = lock.read_text()
                self.assertIn(
                    'name = "kix-cli"\nversion = "0.14.0-nightly.202612190317"', text
                )
                self.assertIn('name = "kix-fuzz"\nversion = "0.0.0"', text)
                self.assertIn('name = "serde"\nversion = "0.13.0"', text)


if __name__ == "__main__":
    unittest.main()
