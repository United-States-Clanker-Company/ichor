"""Exercise the benchmark command with controlled child timings and real report parsing."""
import contextlib
import io
import json
import unittest
from unittest.mock import patch

from tools import compare


class BenchmarkChecks(unittest.TestCase):
    def run_check(self, **changes):
        traces = json.loads((compare.ROOT / "benchmarks/results.json").read_text())["checksums"]
        ppm = b"P6\n960 600\n255\n" + bytes(960 * 600 * 3)
        rounds = {"old": 0, "new": 0}

        def run(folder, args, log):
            side = folder.name
            if args[0] == "ichor":
                image = ppm
                if changes.get("bad_export") and side == "new":
                    image = ppm[:-1] + b"\x01"
                args[2].write_bytes(image)
                rounds[side] += 1
                return 10_000_000, 1234567, 1500
            _, kind, count = args
            sample, first, second, final = traces[0 if kind == "reflow" else 1]
            if changes.get("changed_workload") or (changes.get("bad_pixels") and side == "new"):
                sample += 1
            dt = 50000 if kind == "letter" else 10000
            heap = 600000
            if side == "new" and rounds[side] > 0:
                dt = changes.get(kind + "_ns", 500 if kind == "letter" else 10000)
                heap = changes.get(kind + "_new_bytes", 6000)
                if changes.get("outlier") and rounds[side] == 1:
                    dt *= 1000
            log.write_text(f"{dt * count} {heap * count} {sample} {first} {second} {final}")
            return 1, 1234567, 1

        out = io.StringIO()
        with patch.object(compare, "build"), patch.object(compare, "run", side_effect=run), \
                patch.object(compare.subprocess, "check_output", return_value="test"), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = compare.main(["--check"])
        return code, json.loads(out.getvalue())

    def test_exact_floor_passes_despite_one_outlier_and_flat_rss_and_reflow_time(self):
        code, report = self.run_check(outlier=True)
        self.assertEqual(code, 0)
        self.assertEqual(report["failures"], [])
        self.assertEqual(len(report["trials"]["new"]), 7)
        self.assertEqual(report["summary"]["letter_ns"]["median_ratio"], 100)
        self.assertEqual(report["summary"]["cli_rss"]["median_ratio"], 1)

    def test_each_regression_fails_independently(self):
        for metric, value in [("letter_ns", 501), ("letter_new_bytes", 6001), ("reflow_new_bytes", 6001)]:
            with self.subTest(metric=metric):
                code, report = self.run_check(**{metric: value})
                self.assertEqual(code, 1)
                self.assertEqual(report["failures"], [metric])

    def test_missing_counters_and_wrong_pixels_are_invalid_runs(self):
        for change in (dict(letter_ns=0), dict(reflow_new_bytes=0), dict(bad_pixels=True),
                       dict(changed_workload=True), dict(bad_export=True)):
            with self.subTest(change=change):
                code, report = self.run_check(**change)
                self.assertEqual(code, 2)
                self.assertEqual(report["errors"], 1)
