"""Run the native battery report against the collector's SQLite schema."""

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_battery import interval, profile  # noqa: E402

from duo2battery import model, report, store  # noqa: E402

BINARY = Path(sys.argv.pop(1)).resolve()
START = 1_800_000_000


class Reporting(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "usage file?.db"
        self.db = store.connect(self.path)
        self.addCleanup(self.db.close)

    def write(self, samples=(), **kwargs):
        store.write(
            self.db,
            samples=[
                (t, level, "", charging, None, None, None, None, None)
                for t, level, charging in samples
            ],
            **kwargs,
        )

    def report(self, now=START, **context):
        proc = subprocess.run(
            [BINARY, self.path, "--context"],
            input=json.dumps({"now": now, **context}),
            capture_output=True,
            text=True,
            check=True,
        )
        return json.loads(proc.stdout)

    def test_empty_existing_store(self):
        info = self.report()
        self.assertEqual(info["version"], 1)
        self.assertEqual(
            info["window"], {"start": START, "end": START, "reason": "empty", "start_level": None}
        )
        self.assertIsNone(info["battery"]["level"])
        self.assertEqual(info["graph"]["points"], [])
        self.assertEqual(info["entries"], {"battery": [], "charger": []})

    def test_latest_full_unplug_and_charging_ranges(self):
        self.write([(0, 95, 1), (20, 94, 0), (80, 93, 0), (110, 70, 1), (120, 72, 0), (451, 71, 0)])
        info = self.report(now=500)
        self.assertEqual(
            info["window"], {"start": 20, "end": 500, "reason": "full", "start_level": 94}
        )
        self.assertEqual(info["graph"]["charging"], [[110, 120]])
        self.assertEqual(info["battery"]["on_battery_s"], 391)
        self.assertEqual(info["battery"]["used_pct"], 2)

    def test_sleep_bridges_long_intervals_and_leaves_other_gaps(self):
        self.write(
            [
                (0, 33, 0),
                (20, 33, 0),
                (3920, 31, 0),
                (3935, 31, 0),
                (11120, 26, 0),
                (11130, 26, 0),
                (40000, 4, 0),
                (41000, 4, 1),
            ],
            periods=[
                (21, 3919, "suspend"),
                (3936, 11119, "suspend"),
                (11131, 18000, "suspend"),
                (18100, 39990, "suspend"),
                (0, 20, "screen"),
            ],
        )
        info = self.report(now=41060, open_periods=[(41020, 41060, "screen")])
        self.assertEqual(info["battery"]["on_battery_s"], 40000)
        self.assertEqual(info["battery"]["used_pct"], 29)
        self.assertEqual(info["graph"]["screen"], [[0, 20], [41020, 41060]])
        self.assertEqual(len(info["graph"]["suspended"]), 4)

        self.db.execute("DELETE FROM periods")
        self.db.commit()
        self.assertEqual(self.report()["battery"]["on_battery_s"], 45)
        self.assertEqual(self.report()["battery"]["used_pct"], 0)

    def test_usage_calibration_and_live_context(self):
        self.write(
            [(START, 99, 0), (START + 450, 97, 0), (START + 900, 94, 0)],
            usage={
                (START, "battery", "app:a"): {
                    "mah": 2.675,
                    "cpu_mah": 1.125,
                    "extra": {"fg_s": 1.125},
                },
                (START + 600, "battery", "app:a"): {"mah": 0.01, "gpu_mah": 0.01},
                (START, "battery", "app:background"): {"mah": 0, "extra": {"fg_s": 2}},
                (START, "charger", "app:a"): {"mah": 1},
            },
            groups=[
                (START, START + 60, "battery", 3, 2, None, None),
                (START, START + 60, "battery", None, 2, None, None),
                (START, START + 60, "battery", 4, 0, None, None),
            ],
        )
        info = self.report(
            now=START + 900,
            status="Discharging",
            capacity_mah=4000,
            scales={"cpu": 1},
            profile={"source": "fixture"},
            collector={"rss_kb": 100},
        )
        self.assertEqual(info["battery"]["remaining_h"], 4.7)
        self.assertEqual(info["battery"]["status"], "Discharging")
        self.assertEqual(info["battery"]["used_mah"], 2.7)
        self.assertEqual(info["battery"]["charger_mah"], 1)
        self.assertEqual(info["battery"]["capacity_mah"], 4000)
        self.assertEqual(
            info["entries"]["battery"][0],
            {
                "key": "app:a",
                "mah": 2.685,
                "cpu_mah": 1.125,
                "gpu_mah": 0.01,
                "extra": {"fg_s": 1.12},
            },
        )
        self.assertEqual(info["entries"]["battery"][1]["key"], "app:background")
        self.assertEqual(info["calibration"]["battery"]["groups"], 1)
        self.assertEqual(info["calibration"]["battery"]["ratio_median"], 1.5)
        self.assertEqual(info["calibration"]["scales"], {"cpu": 1})
        self.assertEqual(info["calibration"]["profile"], {"source": "fixture"})
        self.assertEqual(info["collector"], {"rss_kb": 100})

    def test_graph_downsampling_preserves_both_ends(self):
        self.write([(START + i, 90 - i % 10, 0) for i in range(500)])
        points = self.report()["graph"]["points"]
        self.assertEqual(len(points), 361)
        self.assertEqual(points[0], [START, 90])
        self.assertEqual(points[-1], [START + 499, 81])

    def test_a_missing_database_is_not_created(self):
        missing = self.path.parent / "missing.db"
        proc = subprocess.run([BINARY, missing], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(proc.stdout, "")
        self.assertFalse(missing.exists())

    def test_report_does_not_change_database_contents(self):
        self.write([(START, 95, 0)])
        before = self.path.read_bytes()
        self.report()
        self.assertEqual(self.path.read_bytes(), before)

    def test_usage_list_adds_up_to_modelled_drain(self):
        power = profile()
        cal = model.Calibration()
        usage = {}
        measured_total = 0.0
        samples = [(START - 60, 100, 1)]
        for i in range(30):
            iv = model.interval_model(
                interval(
                    procs={"app:a": {"cpu_s": [20, 2, 0]}, "system:kernel": {"cpu_s": [1, 0, 0]}},
                    lit_s=[60, 0],
                    bright_s=[20, 0],
                ),
                power,
            )
            measured = 3.0 + (i % 3)
            measured_total += measured
            allocations, _ = model.allocate([iv], measured, cal)
            for key, value in allocations[0].items():
                entry = usage.setdefault(
                    (store.bucket_of(START + 60 * i), "battery", key), {"mah": 0.0}
                )
                entry["mah"] += value
            samples.append((START + 60 * i, 99 - i // 10, 0))
        self.write(samples, usage=usage)
        with patch.object(report, "REPORT_PROGRAM", BINARY):
            info = report.build(self.path, now=START + 1800, profile=power, calibration=cal)
        self.assertEqual(info["window"]["reason"], "full")
        self.assertAlmostEqual(
            sum(row["mah"] for row in info["entries"]["battery"]), measured_total, places=2
        )
        self.assertEqual(info["battery"]["used_pct"], 2.0)
        self.assertEqual(info["battery"]["capacity_mah"], 4000.0)

    @unittest.skipUnless(sys.platform.startswith("linux"), "collector uses Linux realtime signals")
    def test_installed_cli_reads_a_store(self):
        self.write([(START, 83, 0)])
        component = Path(__file__).resolve().parents[1]
        install = self.path.parent / "installed"
        install.mkdir()
        shutil.copytree(component / "duo2battery", install / "duo2battery")
        shutil.copy2(component / "duo2-battery-stats", install)
        shutil.copy2(BINARY, install / "duo2-battery-report")
        output = subprocess.check_output(
            [sys.executable, "-I", install / "duo2-battery-stats", "report", self.path]
        )
        self.assertEqual(json.loads(output)["battery"]["level"], 83)

    @unittest.skipUnless(sys.platform.startswith("linux"), "collector uses Linux realtime signals")
    def test_collector_publishes_settings_report(self):
        from duo2battery.collector import Collector

        self.write([(START, 83, 0)])
        path = self.path.parent / "report.json"
        collector = Collector.__new__(Collector)
        collector.db_path = self.path
        collector.report_path = str(path)
        collector.screen_since = START
        collector.collector_info = lambda: {"rss_kb": 42}
        collector.profile = profile()
        collector.calibration = model.Calibration()
        collector.prev = {"bat": {"status": "Discharging"}}
        with (
            patch.object(report, "REPORT_PROGRAM", BINARY),
            patch("time.time", return_value=START + 60),
        ):
            collector.write_report()
            info = json.loads(path.read_text())
            self.assertEqual(info["battery"]["level"], 83)
            self.assertEqual(info["battery"]["status"], "Discharging")
            self.assertEqual(info["graph"]["screen"][0][0], START)
            self.assertEqual(info["collector"], {"rss_kb": 42})
            collector.db_path = self.path.parent / "missing.db"
            with self.assertRaises(RuntimeError):
                collector.write_report()
        self.assertEqual(json.loads(path.read_text()), info)
        self.assertFalse(path.with_suffix(".json.tmp").exists())


if __name__ == "__main__":
    unittest.main()
