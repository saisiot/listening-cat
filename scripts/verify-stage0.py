#!/usr/bin/env python3
"""Abrupt-process-exit recovery checks using only generated PCM; no microphone/network."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3
import subprocess
import uuid
import wave
from datetime import datetime, timezone

REPO = Path(__file__).resolve().parent.parent
POINTS = ('afterIntent', 'afterPartialWrite', 'afterRename', 'beforeDatabaseCommit', 'afterDatabaseCommit')


def run(binary, command, root, *args, expected=0):
    result = subprocess.run([str(binary), command, '--root', str(root), *args], capture_output=True, text=True, timeout=30)
    if result.returncode != expected:
        raise AssertionError(f'{command}: exit {result.returncode}, expected {expected}: {result.stderr}')
    return json.loads(result.stdout) if result.stdout.strip() else None


def snapshot(root):
    pointers = list(root.glob('read/*/current.json'))
    assert len(pointers) == 1
    pointer = json.loads(pointers[0].read_text())
    directory = pointers[0].parent / pointer['directory']
    for name, digest in pointer['sha256'].items():
        assert hashlib.sha256((directory / name).read_bytes()).hexdigest() == digest
    value = json.loads((directory / 'transcript.json').read_text())
    assert value['cursor'] == pointer['cursor']
    assert value['versionID'] == pointer['versionID']
    for chunk in value['audio']:
        path = root / chunk['relativePath']
        assert hashlib.sha256(path.read_bytes()).hexdigest() == chunk['sha256']
        with wave.open(str(path)) as audio:
            assert audio.getnframes() == chunk['sampleCount']
            assert audio.getframerate() == chunk['sampleRate']
            assert audio.getnchannels() == chunk['channels']
    with sqlite3.connect(f'file:{root / "recorder.sqlite"}?mode=ro', uri=True) as db:
        assert db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT COUNT(*) FROM events').fetchone()[0] == db.execute("SELECT COUNT(*) FROM outbox WHERE state='pending'").fetchone()[0]
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=REPO / '.build/release/recorder-lab')
    parser.add_argument('--repetitions', type=int, default=4)
    parser.add_argument('--report', type=Path)
    args = parser.parse_args()
    if not 1 <= args.repetitions <= 100:
        parser.error('repetitions must be 1...100')
    base = REPO / '.local/verification' / str(uuid.uuid4())
    base.mkdir(parents=True)
    demo = base / 'normal'
    run(args.binary, 'demo', demo)
    value = snapshot(demo)
    assert value['recordedDurationMS'] == 6000
    assert value['session']['captureState'] == 'ended'
    assert len(value['segments']) == 1 and value['segments'][0]['revision'] == 2
    assert value['gaps'][0]['kind'] == 'pause'
    rows = []
    for repeat in range(args.repetitions):
        for point in POINTS:
            root = base / f'{repeat}-{point}'
            run(args.binary, 'crash', root, point, expected=86)
            recovered = run(args.binary, 'recover', root)
            value = snapshot(root)
            expected_count = 1 if point == 'afterIntent' else 2
            assert len(value['audio']) == expected_count
            assert value['recordedDurationMS'] == expected_count * 2000
            assert value['session']['captureState'] == 'interrupted'
            assert value['session']['centralState'] == 'not_connected'
            assert len(value['segments']) == 1 and value['segments'][0]['state'] == 'partial'
            assert any(g['kind'] == 'interruption' and 'endMS' not in g for g in value['gaps'])
            sequence = value['cursor']['sequence']
            again = run(args.binary, 'recover', root)
            assert sum(again[k] for k in ('importedChunks', 'salvagedChunks', 'damagedChunks', 'interruptedSessions')) == 0
            assert snapshot(root)['cursor']['sequence'] == sequence
            rows.append({'faultPoint': point, 'repeat': repeat + 1, 'passed': True, 'savedAudioMS': value['recordedDurationMS'], 'recovery': recovered})
    report = {
        'testIDs': ['V03-subset', 'V08-subset', 'V12-subset'],
        'checkedAtUTC': datetime.now(timezone.utc).isoformat(),
        'fixture': 'synthetic PCM16 tone and fabricated Korean transcript events',
        'method': 'deterministic _exit(86); no cleanup; reopen separate process; not power loss or randomized live capture',
        'normalFlowPassed': True,
        'crashCasesPassed': len(rows),
        'audioValidation': 'Python wave decode and SHA-256; SQLite integrity_check and foreign_key_check',
        'artifactDirectory': str(base.relative_to(REPO)),
        'binarySHA256': hashlib.sha256(args.binary.read_bytes()).hexdigest(),
        'cases': rows,
        'limitations': ['No microphone recording', 'No live-capture tail bound measured', 'No four-hour endurance measurement', 'No power-cut test', 'No central server'],
    }
    destination = args.report or base / 'report.json'
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps({'passed': len(rows), 'normalFlowPassed': True, 'report': str(destination), 'artifacts': str(base)}, ensure_ascii=False))


if __name__ == '__main__':
    main()
