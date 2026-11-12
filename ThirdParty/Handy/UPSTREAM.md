# Handy source reuse

Current release: Listening Cat 1.00 (build 40), 2026-11-12. The upstream revision and copied-source checksums below remain unchanged. The application also offers Apple SpeechAnalyzer through a separate Swift implementation; this document describes the Whisper backend only.

- Repository: https://github.com/cjpais/Handy
- Revision: `73cc8579cff74e97e08de9d86035a92e4335ff7f` (package 0.10.0)
- License: MIT, Copyright (c) 2025 CJ Pais. Full notice: `LICENSE`.
- `src/engine_supervisor/{mod,protocol,supervisor,worker}.rs`: original process isolation, IPC, model loading, inference, cancellation, timeout/crash handling and CPU retry.
- `src/memory.rs`: original platform allocator helpers.
- `src/audio_toolkit/vad/*`, `constants.rs`, `cpu_engine.rs`: original voice detection and smoothing. The adapter selects Earshot with threshold 0.5 and Handy's 450 ms prefill, 450 ms hangover, 60 ms onset profile.
- `src/audio_toolkit/audio/utils.rs`: original WAV fixture utility used when compiling upstream tests.

All listed Rust source files are copied **without modification**. `SOURCE.json` records their source paths and checksums. Only selected modules are compiled; Tauri UI, app state, recording history, cloud/LLM integrations and updater are not embedded.

`Native/HandyWhisper` supplies our small stdin/stdout adapter, using Handy's exact `transcribe-cpp 0.4.0` and `transcribe-cpp-sys 0.4.0` engine versions and the Apple Silicon Metal feature. The native library includes the Whisper implementation. `Cargo.lock` pins all resolved dependencies. The app bundles the helper and dependency license notices.

The selected model is **Whisper Large v3 Turbo Q8_0** (user choice):
- File: `ggml-large-v3-turbo-q8_0.bin`, 874,188,075 bytes (multilingual)
- SHA-256: `317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1`
- Download: https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q8_0.bin
- Catalog reference: https://huggingface.co/ggerganov/whisper.cpp/tree/5359861c739e955e79d9a303bcbc70fb988958b1
- Handy's built-in Turbo catalog entry uses the full precision `ggml-large-v3-turbo.bin` (1,624,555,275 bytes). We select the smaller Q8 variant of the same model family. The screenshot's 845 MB label does not establish the exact format or quantization; we do not claim byte-identical weights to that screenshot.
- The app verifies the full model hash before installation. Model weights are not committed to Git or bundled in the executable.

Our Swift code owns microphone selection, resampling, shortcut, overlay, model preparation and clipboard/paste integration. Dictation is forced to Korean transcription (`language=ko`, `task=Transcribe`), with no translation or Apple Speech fallback. Recording and file import now also use Whisper: our adapter adds a persistent framed `--serve` mode around the unchanged Handy supervisor. A model stays loaded across 6–25 second windows. The original audio is passed intact in this mode, preserving native segment timestamps; VAD only skips windows without detected speech. The selected model is frozen for the operation. Additional selectable models (Large v3, Large v3 Q5 and Small) and SHA-256 values are pinned in `Sources/RecorderCapture/WhisperModels.swift` to the same whisper.cpp model catalog revision.
