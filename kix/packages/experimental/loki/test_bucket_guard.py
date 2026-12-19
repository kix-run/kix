"""Tests for bucket-guard.py on a temporary directory standing in for the claim.

Run: python3 -m unittest discover -s kix/packages/experimental/loki
"""

import datetime
import importlib.util
import io
import os
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

TODAY = datetime.datetime.now(datetime.timezone.utc).date()
DAY = datetime.timedelta(days=1)


def load():
    spec = importlib.util.spec_from_file_location(
        "bucket_guard", Path(__file__).with_name("bucket-guard.py")
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


guard = load()


class BucketGuard(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.data = self.dir.name
        self.marker = os.path.join(self.data, "bucket-from")
        self.tenants = os.path.join(self.data, "tenants-enabled")

    def tearDown(self):
        self.dir.cleanup()

    def table(self, date, empty=False, where=("chunks", "index")):
        number = guard.day_number(date)
        path = os.path.join(self.data, *where, f"index_{number}")
        os.makedirs(path)
        if not empty:
            with open(os.path.join(path, "fake.tsdb.gz"), "w", encoding="utf-8") as f:
                f.write("index")

    def run_guard(self, bucket_from, today=None, filesystem_period=True, tenants=False):
        os.environ.update(
            BUCKET_FROM=str(bucket_from),
            DATA_DIR=self.data,
            MARKER_FILE=self.marker,
            TENANTS_ENABLED="true" if tenants else "false",
            TENANTS_FILE=self.tenants,
        )
        os.environ.pop("NO_FILESYSTEM_PERIOD", None)
        if not filesystem_period:
            os.environ["NO_FILESYSTEM_PERIOD"] = "1"
        err = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(err):
            code = guard.main(today)
        return code, err.getvalue()

    def record(self, text):
        with open(self.marker, "w", encoding="utf-8") as f:
            f.write(text)

    def recorded(self):
        with open(self.marker, encoding="utf-8") as f:
            return f.read().strip()

    def test_first_start_on_an_empty_claim_records_the_date(self):
        self.assertEqual(self.run_guard(TODAY - 30 * DAY)[0], 0)
        self.assertEqual(self.recorded(), str(TODAY - 30 * DAY))

    def test_a_past_date_on_a_claim_with_logs_from_then_is_refused(self):
        self.table(TODAY)
        code, err = self.run_guard(TODAY - DAY)
        self.assertEqual(code, 1)
        self.assertIn(f"set bucketFrom to {TODAY + DAY}", err)
        self.assertFalse(os.path.exists(self.marker))

    def test_without_a_filesystem_period_old_claim_logs_are_refused(self):
        self.table(TODAY - 30 * DAY)
        code, err = self.run_guard(TODAY - DAY, filesystem_period=False)
        self.assertEqual(code, 1)
        self.assertIn("no filesystem period", err)
        self.assertIn(f"set bucketFrom to {TODAY - 29 * DAY} or later", err)
        self.assertFalse(os.path.exists(self.marker))
        # The same claim with the filesystem period restated starts.
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 0)

    def test_without_a_filesystem_period_bucket_tables_are_accepted(self):
        self.assertEqual(self.run_guard(TODAY - DAY, filesystem_period=False)[0], 0)
        self.table(TODAY, where=("tsdb-shipper-active", "multitenant"))
        self.table(TODAY, where=("tsdb-shipper-cache",))
        self.assertEqual(self.run_guard(TODAY - DAY, filesystem_period=False)[0], 0)

    def test_an_empty_table_directory_left_by_a_query_is_not_logs(self):
        self.table(TODAY - DAY, empty=True)
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 0)

    def test_a_future_date_on_a_claim_with_logs_is_accepted(self):
        self.table(TODAY - DAY)
        self.table(TODAY)
        self.assertEqual(self.run_guard(TODAY + DAY)[0], 0)
        self.assertEqual(self.recorded(), str(TODAY + DAY))

    def test_the_same_date_starts_again_with_the_bucket_tables_on_the_claim(self):
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 0)
        # The bucket store's tables, as Loki builds and caches them.
        self.table(TODAY, where=("tsdb-shipper-active", "multitenant"))
        self.table(TODAY, where=("tsdb-shipper-cache",))
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 0)

    def test_an_empty_or_corrupt_record_names_the_fix(self):
        for text in ("", "not a date\n"):
            self.record(text)
            code, err = self.run_guard(TODAY - DAY)
            self.assertEqual(code, 1)
            self.assertIn(
                f"into the file bucket-from at the claim's root ({self.marker} in this pod)",
                err,
            )
        # The fix: write the date the instance ran with. With the bucket's
        # tables on the claim, deleting the record instead would be refused.
        self.table(TODAY, where=("tsdb-shipper-active", "multitenant"))
        os.remove(self.marker)
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 1)
        self.record(f"{TODAY - DAY}\n")
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 0)

    # The bucket was wired with bucketFrom 2026-12-12, removed the same day,
    # and Loki then wrote to the claim until 2026-12-15, when the bucket is
    # added again.
    def readded(self):
        self.record("2026-12-12\n")
        for day in range(12, 16):
            self.table(datetime.date(2026, 12, day))

    def test_readding_a_bucket_after_the_claim_took_logs_accepts_the_day_after(self):
        self.readded()
        today = datetime.date(2026, 12, 15)
        self.assertEqual(self.run_guard(datetime.date(2026, 12, 16), today)[0], 0)
        self.assertEqual(self.recorded(), "2026-12-16")

    def test_readding_a_bucket_with_its_old_date_is_refused(self):
        self.readded()
        code, err = self.run_guard(
            datetime.date(2026, 12, 12), datetime.date(2026, 12, 15)
        )
        self.assertEqual(code, 1)
        self.assertIn("set bucketFrom to 2026-12-16 or later", err)
        self.assertNotIn("back to", err)

    def test_readding_a_bucket_with_a_day_inside_the_claims_logs_is_refused(self):
        self.readded()
        code, err = self.run_guard(
            datetime.date(2026, 12, 14), datetime.date(2026, 12, 15)
        )
        self.assertEqual(code, 1)
        self.assertIn("set bucketFrom to 2026-12-16 or later", err)

    def test_a_date_inside_the_claims_logs_names_days_up_to_the_recorded_one(self):
        # The claim took logs before the bucket's date, 2026-12-10.
        self.record("2026-12-10\n")
        for day in range(5, 8):
            self.table(datetime.date(2026, 12, day))
        today = datetime.date(2026, 12, 15)
        code, err = self.run_guard(datetime.date(2026, 12, 6), today)
        self.assertEqual(code, 1)
        self.assertIn("set bucketFrom to a day from 2026-12-08 to 2026-12-10", err)
        # A day after the recorded one would be refused by the next check.
        self.assertEqual(self.run_guard(datetime.date(2026, 12, 12), today)[0], 1)
        self.assertEqual(self.run_guard(datetime.date(2026, 12, 9), today)[0], 0)

    def test_a_begun_date_under_a_future_record_names_days_after_today(self):
        self.record("2026-12-20\n")
        for day in range(13, 16):
            self.table(datetime.date(2026, 12, day))
        today = datetime.date(2026, 12, 15)
        code, err = self.run_guard(datetime.date(2026, 12, 14), today)
        self.assertEqual(code, 1)
        self.assertIn("set bucketFrom to 2026-12-16 or later", err)
        self.assertEqual(self.run_guard(datetime.date(2026, 12, 16), today)[0], 0)

    def test_moving_a_past_date_earlier_with_no_claim_logs_is_accepted(self):
        self.record("2026-12-10\n")
        today = datetime.date(2026, 12, 15)
        self.assertEqual(self.run_guard(datetime.date(2026, 12, 8), today)[0], 0)

    def test_changing_a_date_that_has_passed_is_refused(self):
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 0)
        code, err = self.run_guard(TODAY + 5 * DAY)
        self.assertEqual(code, 1)
        self.assertIn(f"set bucketFrom back to {TODAY - DAY}", err)
        self.assertEqual(self.recorded(), str(TODAY - DAY))

    def test_changing_to_a_date_that_has_passed_is_refused(self):
        self.assertEqual(self.run_guard(TODAY + 2 * DAY)[0], 0)
        self.assertEqual(self.run_guard(TODAY)[0], 1)

    def recorded_tenants(self):
        with open(self.tenants, encoding="utf-8") as f:
            return f.read().strip()

    def test_first_start_records_the_tenants_setting(self):
        self.assertEqual(self.run_guard(TODAY - DAY, tenants=True)[0], 0)
        self.assertEqual(self.recorded_tenants(), "true")
        self.assertEqual(self.run_guard(TODAY - DAY, tenants=True)[0], 0)

    def test_turning_tenants_on_is_refused(self):
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 0)
        code, err = self.run_guard(TODAY - DAY, tenants=True)
        self.assertEqual(code, 1)
        self.assertIn("changed from false to true", err)
        self.assertIn('names the tenant "fake"', err)
        self.assertIn("set tenants.enabled back to false", err)
        self.assertEqual(self.recorded_tenants(), "false")
        # Deleting the record, as the refusal says, lets the change through.
        os.remove(self.tenants)
        self.assertEqual(self.run_guard(TODAY - DAY, tenants=True)[0], 0)
        self.assertEqual(self.recorded_tenants(), "true")

    def test_turning_tenants_off_is_refused(self):
        self.assertEqual(self.run_guard(TODAY - DAY, tenants=True)[0], 0)
        code, err = self.run_guard(TODAY - DAY)
        self.assertEqual(code, 1)
        self.assertIn("changed from true to false", err)
        self.assertIn("set tenants.enabled back to true", err)
        self.assertIn(
            f"delete the file tenants-enabled at the claim's root ({self.tenants} in this pod)",
            err,
        )
        self.assertEqual(self.recorded_tenants(), "true")

    def test_an_upgraded_claim_records_the_tenants_setting_it_runs_with(self):
        # A claim from before the tenants record: bucketFrom is recorded and
        # the bucket's tables are there, and tenants are on.
        self.record(f"{TODAY - DAY}\n")
        self.table(TODAY, where=("tsdb-shipper-active", "fake"))
        self.assertFalse(os.path.exists(self.tenants))
        code, err = self.run_guard(TODAY - DAY, tenants=True)
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(self.recorded_tenants(), "true")
        self.assertEqual(self.recorded(), str(TODAY - DAY))
        # From then on, a change is refused.
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 1)

    def test_tenants_without_a_filesystem_period(self):
        # The compactor of loki-microservices: no filesystem period, and
        # only the bucket's tables on its claim.
        first = self.run_guard(TODAY - DAY, filesystem_period=False, tenants=True)
        self.assertEqual(first[0], 0)
        self.assertEqual(self.recorded_tenants(), "true")
        self.table(TODAY, where=("tsdb-shipper-active", "multitenant"))
        self.assertEqual(
            self.run_guard(TODAY - DAY, filesystem_period=False, tenants=True)[0], 0
        )
        code, err = self.run_guard(TODAY - DAY, filesystem_period=False)
        self.assertEqual(code, 1)
        self.assertIn("changed from true to false", err)
        self.assertIn("If the claim is ReadWriteOncePod", err)
        self.assertEqual(self.recorded_tenants(), "true")

    def test_a_corrupt_tenants_record_names_the_fix(self):
        with open(self.tenants, "w", encoding="utf-8") as f:
            f.write("yes\n")
        code, err = self.run_guard(TODAY - DAY)
        self.assertEqual(code, 1)
        self.assertIn("delete the file tenants-enabled at the claim's root", err)

    def test_a_refused_start_records_no_tenants_setting(self):
        self.table(TODAY)
        self.assertEqual(self.run_guard(TODAY - DAY)[0], 1)
        self.assertFalse(os.path.exists(self.tenants))

    def test_moving_a_future_date_to_another_future_date_is_accepted(self):
        self.assertEqual(self.run_guard(TODAY + 2 * DAY)[0], 0)
        self.assertEqual(self.run_guard(TODAY + 5 * DAY)[0], 0)
        self.assertEqual(self.recorded(), str(TODAY + 5 * DAY))


if __name__ == "__main__":
    unittest.main()
