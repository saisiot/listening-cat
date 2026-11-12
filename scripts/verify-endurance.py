#!/usr/bin/env python3
"""Accelerated synthetic storage volume test, not a live microphone endurance claim."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent
validate = runpy.run_path(str(ROOT / "scripts/verify-stage0.py"))["snapshot"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--minutes", type=int, choices=range(1, 241), default=60)
    parser.add_argument("--binary", type=Path, default=ROOT / ".build/release/recorder-lab")
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    root = ROOT / ".local/verification" / f"endurance-{uuid.uuid4()}"
    started = time.monotonic()
    binary_hash = hashlib.sha256(args.binary.read_bytes()).hexdigest()
    result = subprocess.run([str(args.binary), "endurance", "--root", str(root), str(args.minutes)],
                            capture_output=True, text=True, check=True, timeout=3600)
    metrics = json.loads(result.stdout)
    value = validate(root)
    assert len(value["audio"]) == args.minutes * 30
    assert len(value["segments"]) == args.minutes
    assert value["recordedDurationMS"] == args.minutes * 60_000
    assert value["lastDurableEndMS"] == args.minutes * 60_000
    assert value["session"]["captureState"] == "ended"
    assert value["session"]["transcriptionState"] == "processed"
    assert not value["gaps"]
    original_cursor = value["cursor"]
    ordered = sorted(value["audio"], key=lambda chunk: chunk["sampleStart"])
    for index, chunk in enumerate(ordered):
        assert chunk["sampleStart"] == index * 32_000
        assert chunk["sampleCount"] == 32_000
        assert chunk["sessionStartMS"] == index * 2_000
    recovery_started = time.monotonic()
    recovered = subprocess.run([str(args.binary), "recover", "--root", str(root)],
                               capture_output=True, text=True, check=True, timeout=1800)
    recovery_seconds = time.monotonic() - recovery_started
    recovery = json.loads(recovered.stdout)
    assert recovery["issues"] == []
    assert all(recovery[key] == 0 for key in
               ("importedChunks", "salvagedChunks", "damagedChunks", "interruptedSessions"))
    assert validate(root)["cursor"] == original_cursor
    report = {
        "passed": True, "checkedAtUTC": datetime.now(timezone.utc).isoformat(),
        "fixture": "Generated 16 kHz mono PCM16 tone and fabricated transcript, accelerated input",
        "metrics": metrics, "recoverySeconds": recovery_seconds,
        "totalVerificationSeconds": time.monotonic() - started,
        "checks": ["all WAV frames and SHA256", "continuous sample and time ranges", "transcript count",
                   "SQLite integrity and foreign keys", "event/outbox equality", "reopen and recovery cursor stability"],
        "artifactDirectory": str(root.relative_to(ROOT)),
        "binarySHA256": binary_hash,
        "limitations": ["Not wall-clock microphone endurance", "No speech engine or hardware capture",
                        "No live CPU, battery, thermal or transcription latency claim"],
    }
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
