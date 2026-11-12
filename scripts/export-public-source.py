#!/usr/bin/env python3
"""Export reviewed tracked source into an empty directory, without private Git history.

Stage new release files before running. Never exports recordings, models, build
outputs, internal historical notes, benchmarks, or the original .git directory.
"""
import argparse
import hashlib
import json
import pathlib
import shutil
import subprocess

ROOT = pathlib.Path(__file__).resolve().parents[1]
ROOT_FILES = {'.gitignore', 'Package.swift', 'VERSION', 'BUILD_NUMBER',
              'README.md', 'LICENSE', 'CHANGELOG.md'}
DIRECTORIES = ('Sources/', 'Tests/', 'Native/HandyWhisper/', 'ThirdParty/', 'Assets/', 'Fixtures/', 'scripts/')
DOCS = {
    'README.md', 'release.md', 'quick-dictation.md', 'audio-import.md',
    'online-meeting.md', 'transcription-engines.md', 'recording-review.md',
    'implementation-status.md', 'product-editions.md', 'whisper-transcription.md',
    'annotations-and-copy.md', 'recording-time-model.md',
    'images/README.md', 'images/recording.png', 'images/dictation.png',
}


def included(name):
    return name in ROOT_FILES or name.startswith(DIRECTORIES) or (name.startswith('docs/') and name[5:] in DOCS)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=pathlib.Path)
    args = parser.parse_args()
    dest = args.destination.expanduser().resolve()
    if dest == ROOT or (dest.exists() and any(dest.iterdir())):
        parser.error('Destination must be an empty, separate directory')
    tracked = subprocess.check_output(['git', 'ls-files', '-z'], cwd=ROOT).decode().split('\0')
    names = sorted(name for name in tracked if name and included(name))
    for required in ROOT_FILES | {'scripts/build-dmg.sh', 'docs/release.md'}:
        if required not in names:
            parser.error(f'Missing tracked release file: {required}; stage new files first')
    dest.mkdir(parents=True, exist_ok=True)
    manifest = {}
    for name in names:
        source = ROOT / name
        if source.is_symlink() or not source.is_file():
            parser.error(f'Expected a regular source file: {name}')
        target = dest / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target)
        manifest[name] = hashlib.sha256(target.read_bytes()).hexdigest()
    (dest / 'PUBLIC_SOURCE.json').write_text(json.dumps({
        'version': (ROOT / 'VERSION').read_text().strip(),
        'build': (ROOT / 'BUILD_NUMBER').read_text().strip(),
        'files': manifest,
    }, ensure_ascii=False, indent=2) + '\n')
    print(f'Exported {len(names)} reviewed source files to {dest}')


if __name__ == '__main__':
    main()
