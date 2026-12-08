"""Pass the collector's live state to the native read-only report."""

import json
import platform
import subprocess
import time
from pathlib import Path

REPORT_PROGRAM = Path(__file__).resolve().parents[1] / "duo2-battery-report"


def build(
    path, now=None, open_periods=(), collector=None, profile=None, calibration=None, live=None
):
    context = {
        "now": time.time() if now is None else now,
        "open_periods": open_periods,
        "collector": collector,
        "capacity_mah": profile.capacity_mah() if profile else None,
        "profile": profile.summary() if profile else None,
        "scales": calibration.scales() if calibration else None,
        "status": (live or {}).get("status"),
    }
    program = REPORT_PROGRAM
    if not program.is_file():
        repo = program.parents[1]
        if (repo / "nim/duo2_battery_report.nim").is_file():
            host = f"{platform.system()}-{platform.machine()}"
            program = repo / "out-host" / host / program.name
    result = subprocess.run(
        [program, path, "--context"],
        input=json.dumps(context),
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "battery report failed")
    return json.loads(result.stdout)
