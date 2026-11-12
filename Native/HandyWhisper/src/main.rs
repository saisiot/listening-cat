#![allow(dead_code, unused_imports)]
mod audio_toolkit;
// The process supervisor and worker below are unmodified Handy source (MIT).
#[path = "../../../ThirdParty/Handy/src/engine_supervisor/mod.rs"]
mod engine_supervisor;
#[path = "../../../ThirdParty/Handy/src/memory.rs"]
mod memory;
use std::io::{self, Read, Write};
use engine_supervisor::{DeviceSelector, EngineSupervisor, LoadSpec};
use transcribe_cpp::{Backend, RunOptions, Task};

fn main() {
    if engine_supervisor::is_worker_invocation() {
        std::process::exit(engine_supervisor::run_worker());
    }
    if std::env::args().nth(1).as_deref() == Some("--serve") {
        if serve().is_err() { eprintln!("whisper_worker_failed"); std::process::exit(1); }
        return;
    }
    // Only one JSON result goes to stdout. Never echo audio, paths or transcripts
    // to stderr; Swift shows fixed errors and consumes this result in memory.
    match transcribe() {
        Ok(text) => println!("{}", serde_json::json!({"text": text})),
        Err(_) => { eprintln!("whisper_failed"); std::process::exit(1); }
    }
}
fn transcribe() -> Result<String, Box<dyn std::error::Error>> {
    let model = std::env::args_os().nth(1).ok_or("model_missing")?;
    // Bounded: at most five minutes, 16 kHz mono f32 LE, plus one sentinel byte.
    let limit = 16_000 * 300 * 4;
    let mut bytes = Vec::new();
    io::stdin().take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.is_empty() || bytes.len() as u64 > limit || bytes.len() % 4 != 0 { return Err("invalid_pcm".into()); }
    let pcm: Vec<f32> = bytes.chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap())).collect();
    if pcm.iter().any(|v| !v.is_finite()) { return Err("invalid_pcm".into()); }
    // Silence should never hallucinate a sentence or overwrite the clipboard.
    if pcm.iter().all(|v| v.abs() < 0.0001) { return Ok(String::new()); }
    // Reuse Handy's Earshot detector and exact timing profile. Filter silence
    // before Whisper so empty/noisy recordings do not fabricate dictation.
    use audio_toolkit::vad::*;
    let inner = EarshotVad::new(0.5)?;
    let frame_size = inner.frame_samples();
    let mut vad = SmoothedVad::new(Box::new(inner),
        frames_for_duration_ms(VAD_PREFILL_MS, frame_size),
        frames_for_duration_ms(VAD_OFFLINE_HANGOVER_MS, frame_size),
        frames_for_duration_ms(VAD_ONSET_MS, frame_size));
    let mut voiced = Vec::new();
    for chunk in pcm.chunks(frame_size) {
        let mut padded = vec![0.0; frame_size];
        padded[..chunk.len()].copy_from_slice(chunk);
        if let VadFrame::Speech(frame) = vad.push_frame(&padded)? { voiced.extend_from_slice(frame); }
    }
    if voiced.is_empty() { return Ok(String::new()); }
    let engine = EngineSupervisor::new(true);
    engine.load(LoadSpec { path: model.into(), backend: Backend::Auto, device: DeviceSelector::Auto })
        .map_err(|_| "model_load_failed")?;
    let run = RunOptions { language: Some("ko".into()), task: Task::Transcribe, ..Default::default() };
    let result = engine.transcribe(voiced, run).map_err(|_| "transcribe_failed")?;
    engine.unload().wait();
    Ok(result.text.trim().to_owned())
}

// Persistent recording/file mode. One model load, sequential bounded chunks.
// VAD gates silence but does not remove time from the PCM. Native segment
// timestamps therefore remain relative to the original recording window.
fn write_reply(value: serde_json::Value) -> Result<(), Box<dyn std::error::Error>> {
    let bytes = serde_json::to_vec(&value)?;
    let mut out = io::stdout().lock();
    out.write_all(&(bytes.len() as u32).to_le_bytes())?;
    out.write_all(&bytes)?;
    out.flush()?;
    Ok(())
}
fn serve() -> Result<(), Box<dyn std::error::Error>> {
    let model = std::env::args_os().nth(2).ok_or("model_missing")?;
    let engine = EngineSupervisor::new(true);
    let loaded = engine.load(LoadSpec { path: model.into(), backend: Backend::Auto, device: DeviceSelector::Auto })
        .map_err(|_| "model_load_failed")?;
    write_reply(serde_json::json!({"ready": true, "backend": loaded.backend}))?;
    let mut input = io::stdin().lock();
    loop {
        let mut size = [0u8; 4];
        match input.read(&mut size[..1])? { 0 => break, _ => input.read_exact(&mut size[1..])? }
        let count = u32::from_le_bytes(size) as usize;
        if count == 0 || count > 16_000 * 30 * 4 || count % 4 != 0 { return Err("invalid_frame".into()); }
        let mut bytes = vec![0; count]; input.read_exact(&mut bytes)?;
        let pcm: Vec<f32> = bytes.chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap())).collect();
        if pcm.iter().any(|v| !v.is_finite()) { return Err("invalid_pcm".into()); }
        use audio_toolkit::vad::*;
        let mut vad = EarshotVad::new(0.5)?;
        let frame_size = vad.frame_samples();
        let mut voiced = false;
        for chunk in pcm.chunks(frame_size) {
            let mut padded = vec![0.0; frame_size]; padded[..chunk.len()].copy_from_slice(chunk);
            if vad.is_voice(&padded)? { voiced = true; }
        }
        if !voiced {
            write_reply(serde_json::json!({"text":"", "segments":[]}))?;
            continue;
        }
        let duration = pcm.len() as i64 * 1000 / 16000;
        let run = RunOptions { language: Some("ko".into()), task: Task::Transcribe,
            timestamps: transcribe_cpp::TimestampKind::Segment, ..Default::default() };
        let transcript = engine.transcribe(pcm, run).map_err(|_| "decode_failed")?;
        let segments: Vec<_> = transcript.segments.iter().filter(|s| !s.text.trim().is_empty()).map(|s|
            serde_json::json!({"startMS":s.t0_ms.max(0).min(duration), "endMS":s.t1_ms.max(0).min(duration), "text":s.text.trim()})
        ).collect();
        write_reply(serde_json::json!({"text":transcript.text.trim(), "segments":segments}))?;
    }
    engine.unload().wait();
    Ok(())
}
