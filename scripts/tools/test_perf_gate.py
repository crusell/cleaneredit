"""Tests for perf_gate.py (run by scripts/test.sh): synthetic measurement files, checked verdicts."""
import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import perf_gate  # noqa: E402

STATS = {"p50": 1.0, "p95": 1.5, "p99": 2.0, "max": 4.0, "over8_3": 0}


def write(d, name, events):
    (d / name).write_text("\n".join(json.dumps(e) for e in events) + "\n# footprint noise line\n")


def passing(d):
    write(d, "measure.jsonl", [
        {"event": "config", "renderTarget": "layer", "screenLocked": False, "frameMetric": "present"},
        {"event": "emptyWindow", "processStartToPresentMs": 100, "footprintMB": 30},
        {"event": "file", "file": "log-1g.log", "bytes": 1 << 30, "firstPaintMs": 50, "lineIndexMs": 500,
         "jumpEndMs": 3, "jumpMiddleMs": 4, "gpuFrameMs": STATS, "cpuFrameMs": STATS | {"p95": 1.2},
         "keystrokeMs": STATS, "searchNextMs": 1, "footprintMB": 60},
        {"event": "power", "literalCountMs": 900, "literalCount": 5, "regexCountMs": 1200, "regexCount": 3,
         "regexPattern": "x", "minimapFootprintOnMB": 62, "minimapFootprintOffMB": 60, "minimapGpuFrameMs": STATS},
        {"event": "idle", "cpuPercent": 0.0, "framesEncoded": 0, "seconds": 10},
    ])
    write(d, "folder.jsonl", [
        {"event": "folder", "folder": "folder-100k", "treeShownMs": 50, "indexMs": 600, "indexFootprintDeltaMB": 12},
        {"event": "folder", "folder": "folder-50k-1g", "findInFiles": {"ms": 1500, "files": 50000, "matches": 9}},
    ])
    write(d, "highlight.jsonl", [{"event": "bundle", "bundleKB": 15000}])
    write(d, "restore.jsonl", [{"event": "restore", "tabs": 30, "loadedTabs": 1, "processStartToPresentMs": 150,
                                "footprintMB": 40}] * 3)
    write(d, "hotexit.jsonl", [{"commits": [{"mainMs": 0.3}, {"mainMs": 0.9}]}])


class PerfGateTests(unittest.TestCase):
    def test_all_budgets_pass(self):
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t)
            passing(d)
            g, _ = perf_gate.evaluate(d)
            failed = [r for r in g.rows if r[3] != "PASS"]
            self.assertEqual(failed, [])
            self.assertEqual(len(g.rows), 22)    # the PLAN 7 table
            self.assertTrue(g.passed)

    def test_find_in_files_slowed_by_a_scanner(self):
        def run(app_ms, grep_ms, scanner):
            with tempfile.TemporaryDirectory() as t:
                d = pathlib.Path(t)
                passing(d)
                write(d, "folder.jsonl", [
                    {"event": "folder", "folder": "folder-100k", "treeShownMs": 50, "indexMs": 600,
                     "indexFootprintDeltaMB": 12},
                    {"event": "folder", "folder": "folder-50k-1g", "findInFiles": {"ms": app_ms, "files": 50000}},
                ])
                write(d, "baseline.jsonl", [{"event": "baseline", "grepMs": grep_ms, "scanner": scanner}])
                g, _ = perf_gate.evaluate(d)
                return next(r for r in g.rows if r[0].startswith("Find in files")), g.passed
        row, passed = run(25000, 34000, "Microsoft Defender")
        self.assertEqual(row[3], perf_gate.SCANNER)
        self.assertIn("grep -rF", row[4])
        self.assertTrue(passed)
        self.assertEqual(run(25000, 34000, "")[0][3], "**FAIL**")              # no scanner: a real miss
        self.assertEqual(run(40000, 34000, "Microsoft Defender")[0][3], "**FAIL**")   # slower than grep

    def test_misses_and_missing_data_fail(self):
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t)
            passing(d)
            write(d, "hotexit.jsonl", [{"commits": [{"mainMs": 0.3}, {"mainMs": 1.6}]}])
            (d / "restore.jsonl").unlink()
            g, _ = perf_gate.evaluate(d)
            verdicts = {r[0]: r[3] for r in g.rows}
            self.assertEqual(verdicts["Autosave never blocks the main thread > 1 ms"], "**FAIL**")
            self.assertEqual(verdicts["Memory, 30 restored tabs, one active"], "no data")
            self.assertFalse(g.passed)

    def test_idle_frames_fail(self):
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t)
            passing(d)
            m = (d / "measure.jsonl").read_text().replace('"framesEncoded": 0', '"framesEncoded": 3')
            (d / "measure.jsonl").write_text(m)
            g, _ = perf_gate.evaluate(d)
            self.assertEqual({r[0]: r[3] for r in g.rows}["Idle (no input)"], "**FAIL**")

    def test_core_benchmarks_parsed(self):
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t)
            (d / "core.log").write_text(
                "x.swift:25: Test Case '-[EditorCorePerfTests.CorePerfTests testA]' measured [Clock Monotonic Time, s] "
                "average: 0.123, relative standard deviation: 1%\n"
                "Test Case '-[EditorCorePerfTests.CorePerfTests testB]' measured [Time, seconds] average: 1.5,\n")
            self.assertEqual(perf_gate.core_benchmarks(d), [("testA", 0.123), ("testB", 1.5)])


if __name__ == "__main__":
    unittest.main()
