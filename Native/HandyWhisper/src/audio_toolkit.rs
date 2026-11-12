// Glue only; all selected Handy modules below are byte-for-byte upstream copies.
#[path = "../../../ThirdParty/Handy/src/audio_toolkit/constants.rs"]
pub mod constants;
#[path = "../../../ThirdParty/Handy/src/audio_toolkit/cpu_engine.rs"]
pub mod cpu_engine;
#[path = "../../../ThirdParty/Handy/src/audio_toolkit/vad/mod.rs"]
pub mod vad;
#[cfg(test)]
#[path = "../../../ThirdParty/Handy/src/audio_toolkit/audio/utils.rs"]
mod wav;
#[cfg(test)]
pub use wav::read_wav_samples;
