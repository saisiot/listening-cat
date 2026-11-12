#!/usr/bin/env python3
"""Verify the actual optimized microphone callbacks have no MainActor entry guard.

This supplements the offline runtime test; it compiles code without opening a device.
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
with tempfile.TemporaryDirectory(prefix="recorder-tap-codegen-") as tmp:
    output = pathlib.Path(tmp) / "RecorderCapture.sil"
    sources = sorted(str(p.relative_to(ROOT)) for p in (ROOT / "Sources/RecorderCapture").glob("*.swift"))
    run("xcrun", "swiftc", "-swift-version", "6", "-O", "-whole-module-optimization",
        "-warnings-as-errors", "-parse-as-library", "-module-name", "RecorderCapture",
        "-I", str(bin_path / "Modules"),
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
    start = "in MicrophoneInput.start(device:lowLatencyMetering:onFrame:onFailure:)"
    # Input validation and failure delivery now explicitly run on MainActor.
    # The tap, watchdog and notification entry still run on system/background queues.
    callbacks = [name for name in blocks
                 if name in [f"closure #1 {start}", f"closure #4 {start}"]
                 or (name.startswith("closure #1 in AudioConfigurationObserver.init(") and " in closure" not in name)]
    assert len(callbacks) == 3, (
        "Expected tap, watchdog and notification entry callbacks; inspect the new SIL structure: "
        + repr(callbacks)
    )
    # Closure indices are compiler details: confirm these are still the actual
    # audio tap and watchdog bodies, rather than merely matching numbered names.
    assert "function_ref CaptureState.receive(_:at:)" in blocks[f"closure #1 {start}"], "Tap callback target changed"
    assert "function_ref CaptureState.checkHealth()" in blocks[f"closure #4 {start}"], "Watchdog callback target changed"
    for name in callbacks:
        forbidden_symbols = ["swift_task_isCurrentExecutor", "swift_task_checkIsolated", "extract_executor"]
        # The notification entry may reference MainActor.shared to enqueue its Task;
        # it must still have no actor executor assertion on the calling system queue.
        if "AudioConfigurationObserver.init(" not in name:
            forbidden_symbols.append("MainActor.shared")
        for forbidden in forbidden_symbols:
            assert forbidden not in blocks[name], f"Actor isolation reintroduced in {name}: {forbidden}"
    print(json.dumps({"toolchain": run("swift", "--version").strip(),
                      "nonisolated_production_callbacks": callbacks}, indent=2))
