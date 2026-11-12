#!/usr/bin/env python3
"""Check the generated code at the reported macOS executor-check crash boundary.

Uses the installed Swift toolchain. No app launch, microphone, or recording store.
The separate hosted regression is:
swift test -c release -Xswiftc -DRECORDER_UI_TESTING --filter RecorderViewTests
"""
import json
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent


def run(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True)


run("swift", "build", "-c", "release", "--product", "my-recorder", "-Xswiftc", "-warnings-as-errors")
bin_path = pathlib.Path(run("swift", "build", "-c", "release", "--show-bin-path").strip())
with tempfile.TemporaryDirectory(prefix="recorder-ui-codegen-") as tmp:
    output = pathlib.Path(tmp) / "RecorderApp.sil"
    sources = sorted(str(path.relative_to(ROOT)) for path in (ROOT / "Sources/RecorderApp").glob("*.swift"))
    run("xcrun", "swiftc", "-swift-version", "6", "-O", "-whole-module-optimization", "-warnings-as-errors", "-parse-as-library",
        "-module-name", "RecorderApp", "-I", str(bin_path / "Modules"),
        "-Xcc", "-fmodule-map-file=Sources/CSQLite/module.modulemap",
        "-Xcc", "-fmodule-map-file=" + str(bin_path / "RecorderAudioBridge.build/module.modulemap"),
        "-emit-sil", *sources, "-o", str(output))
    blocks = {}
    label, current, body = "", None, []
    for line in output.read_text().splitlines():
        if line.startswith("// ") and not line.startswith("// Isolation:"):
            label = line[3:]
        if line.startswith("sil "):
            current, body = label, []
        if current is not None:
            body.append(line)
        if line.startswith("} // end sil function") and current is not None:
            blocks[current] = "\n".join(body)
            current = None

    boundaries = [name for name in blocks if name == "closure #1 in RecorderView.body.getter"
                  or "closure #1 in assembledSplit" in name]
    assert len(boundaries) >= 2, "Expected split callbacks not found; inspect this toolchain's generated SIL"
    for name in boundaries:
        assert "swift_task_isCurrentExecutor" not in blocks[name], f"Executor guard reintroduced: {name}"
        assert "extract_executor" not in blocks[name], f"Dynamic executor capture reintroduced: {name}"
    print(json.dumps({"toolchain": run("swift", "--version").strip(),
                      "split_callbacks_without_dynamic_executor_check": boundaries,
                      "runtime_crash_reproduced": False}, indent=2))
