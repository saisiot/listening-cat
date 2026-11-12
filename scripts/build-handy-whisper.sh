#!/bin/sh
set -eu
RECORDER_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export CARGO_TARGET_DIR="$RECORDER_ROOT/.local/handy-whisper-build"
export CARGO_BUILD_JOBS=2
# Rust panic locations must not expose the release builder's local home path.
python3 - "$RECORDER_ROOT" <<'PYBUILD'
import os, pathlib, shlex, subprocess, sys
root = pathlib.Path(sys.argv[1])
env = os.environ.copy()
flags = (env['CARGO_ENCODED_RUSTFLAGS'].split('\x1f') if env.get('CARGO_ENCODED_RUSTFLAGS')
         else shlex.split(env.get('RUSTFLAGS', '')))
flags += [f'--remap-path-prefix={pathlib.Path.home()}=/build-user', f'--remap-path-prefix={root}=/source']
env['CARGO_ENCODED_RUSTFLAGS'] = '\x1f'.join(flags)
# C/C++ __FILE__ locations in the native engine need the same privacy treatment.
for key in ('CFLAGS', 'CXXFLAGS'):
    native_flags = shlex.split(env.get(key, ''))
    native_flags += [f'-ffile-prefix-map={pathlib.Path.home()}=/build-user', f'-ffile-prefix-map={root}=/source']
    env[key] = shlex.join(native_flags)
# The upstream build script watches this variable; CFLAGS changes alone may not
# invalidate an already cached native archive. Pass explicit CMake definitions.
cmake_args = env.get('TRANSCRIBE_CMAKE_ARGS', env.get('CMAKE_ARGS', ''))
for language, key in [('C', 'CFLAGS'), ('CXX', 'CXXFLAGS'), ('OBJC', 'CFLAGS'), ('OBJCXX', 'CXXFLAGS')]:
    cmake_args += f' -DCMAKE_{language}_FLAGS="{env[key]}"'
env['TRANSCRIBE_CMAKE_ARGS'] = cmake_args
subprocess.run(['cargo', 'build', '--manifest-path', str(root / 'Native/HandyWhisper/Cargo.toml'),
                '--release', '--locked'], env=env, check=True)
PYBUILD
cargo metadata --manifest-path "$RECORDER_ROOT/Native/HandyWhisper/Cargo.toml" --format-version 1 --locked > "$RECORDER_ROOT/.local/handy-whisper-metadata.json"
python3 - "$RECORDER_ROOT" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
dest = root / '.local/handy-whisper-licenses'
dest.mkdir(exist_ok=True)
meta = json.loads((root / '.local/handy-whisper-metadata.json').read_text())
parts = ['# Bundled Handy Whisper engine: dependency notices\n']
for p in sorted(meta['packages'], key=lambda p: p['name']):
    folder = pathlib.Path(p['manifest_path']).parent
    parts.append(f"\n## {p['name']} {p['version']}\nLicense: {p.get('license')}\nSource: {p.get('repository') or p.get('source')}\n")
    for f in sorted(folder.rglob('*')):
        if f.is_file() and (f.name.upper().startswith(('LICENSE', 'COPYING', 'NOTICE', 'THIRD-PARTY-LICENSE'))):
            parts.append(f'\n### {f.relative_to(folder)}\n\n' + f.read_text(errors='replace'))
(dest / 'DEPENDENCY-LICENSES.md').write_text('\n'.join(parts))
PY
