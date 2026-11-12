#!/usr/bin/env python3
"""Validate a completed synthetic speech-probe JSONL run; never sends data anywhere."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import unicodedata


def normalize(text):
    return ''.join(c for c in unicodedata.normalize('NFC', text) if not c.isspace() and not unicodedata.category(c).startswith('P'))


def distance(left, right):
    row = list(range(len(right) + 1))
    for i, a in enumerate(left, 1):
        new = [i]
        for j, b in enumerate(right, 1):
            new.append(min(new[-1] + 1, row[j] + 1, row[j - 1] + (a != b)))
        row = new
    return row[-1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--events', type=Path, required=True)
    parser.add_argument('--reference', type=Path, required=True)
    parser.add_argument('--audio', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True)
    args = parser.parse_args()
    events = [json.loads(line) for line in args.events.read_text().splitlines() if line.strip()]
    assert not [e for e in events if e['type'] == 'error'], 'Incomplete run includes error'
    complete = [e for e in events if e['type'] == 'completed']
    assert len(complete) == 1 and events[-1] == complete[0]
    complete = complete[0]
    results = [e for e in events if e['type'] == 'transcript']
    finals = sorted([e for e in results if e['state'] == 'final'], key=lambda e: e['audioStartSeconds'])
    partials = [e for e in results if e['state'] == 'volatile']
    assert partials and finals, 'Both volatile and final results are required'
    assert len(results) == complete['resultCount']
    assert len(partials) == complete['volatileCount'] and len(finals) == complete['finalCount']
    position = 0.0
    ranges = []
    for event in finals:
        start, duration = event['audioStartSeconds'], event['audioDurationSeconds']
        assert abs(start - position) <= 0.02, 'Final ranges overlap or contain an unexplained gap'
        position = start + duration
        ranges.append({'startSeconds': start, 'endSeconds': position})
    assert abs(position - complete['audioDurationSeconds']) <= 0.02
    input_end = next((i for i, e in enumerate(events) if e['type'] == 'input_completed_finalizing'), None)
    volatile_before_input_end = input_end is not None and any(e['type'] == 'transcript' and e['state'] == 'volatile' for e in events[:input_end])
    if complete['realtimePaced']:
        assert volatile_before_input_end
    reference = args.reference.read_text().strip()
    hypothesis = ''.join(e['text'] for e in finals)
    normalized_reference, normalized_hypothesis = normalize(reference), normalize(hypothesis)
    assert normalized_reference
    report = {
        'testIDs': ['V09-synthetic-smoke-only'],
        'checkedAtUTC': datetime.now(timezone.utc).isoformat(),
        'passedSyntheticStreamingSmoke': True,
        'fixture': 'macOS say Yuna, rate 155, Fixtures/korean-smoke.txt',
        'audioSHA256': hashlib.sha256(args.audio.read_bytes()).hexdigest(),
        'referenceSHA256': hashlib.sha256(args.reference.read_bytes()).hexdigest(),
        'eventsSHA256': hashlib.sha256(args.events.read_bytes()).hexdigest(),
        'sourceAudioSeconds': complete['audioDurationSeconds'],
        'realtimePaced': complete['realtimePaced'],
        'fastResultsEnabled': complete.get('fastResultsEnabled', False),
        'volatileBeforeInputCompleted': volatile_before_input_end,
        'volatileCount': len(partials), 'finalCount': len(finals),
        'firstVolatileAfterAnalysisStartSeconds': partials[0]['receivedAfterStartSeconds'],
        'elapsedSeconds': complete['elapsedSeconds'], 'finalRanges': ranges,
        'inputPacing': next((e for e in events if e['type'] == 'input_completed_finalizing'), None),
        'syntheticOnlyCER': distance(normalized_reference, normalized_hypothesis) / len(normalized_reference),
        'cerNormalization': 'Unicode NFC; remove whitespace and Unicode punctuation; preserve digits, case, symbols; no spoken-number normalization',
        'cerReferenceCharacters': len(normalized_reference),
        'rawCER': distance(reference, hypothesis) / len(reference),
        'limitations': ['Synthetic voice only; not human Korean accuracy qualification', 'No microphone/display latency measurement', 'No network-disconnected validation or egress audit', 'No whisper comparison', 'No 60-minute or 4-hour endurance measurement'],
    }
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps({'report': str(args.report), 'volatile': len(partials), 'final': len(finals), 'syntheticOnlyCER': report['syntheticOnlyCER'], 'passed': True}, ensure_ascii=False))


if __name__ == '__main__':
    main()
