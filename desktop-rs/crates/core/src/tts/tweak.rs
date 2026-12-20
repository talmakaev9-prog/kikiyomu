//! Pitch and volume for a voice, which the engines do not offer. Done on the audio itself, so it works with every engine.
use super::{audio::resample, Engine, Pcm, SynthParams, TtsError};
use std::sync::Arc;

/// `pitch` in semitones (+-4 sounds natural; more sounds like a different speaker), `volume` as a factor.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Tweaks { pub pitch: f64, pub volume: f64 }

impl Tweaks {
    pub fn new(pitch: f64, volume: f64) -> Self { Tweaks { pitch: pitch.clamp(-4.0, 4.0), volume: volume.clamp(0.25, 2.0) } }
    pub fn is_neutral(&self) -> bool { self.pitch == 0.0 && self.volume == 1.0 }
}

/// Wraps an engine. Pitch is a change of playback rate, which also changes length, so the engine is asked to speak
/// that much slower or faster first and the result keeps the length the speed asked for.
pub struct Tweaked { pub inner: Arc<dyn Engine>, pub tweaks: Tweaks }

impl Engine for Tweaked {
    fn name(&self) -> String { self.inner.name() }
    fn max_chars(&self) -> usize { self.inner.max_chars() }
    fn max_parallel(&self) -> usize { self.inner.max_parallel() }
    fn synth(&self, text: &str, voice: &str, p: &SynthParams) -> std::result::Result<Pcm, TtsError> {
        let factor = 2f64.powf(self.tweaks.pitch / 12.0);
        let mut pcm = self.inner.synth(text, voice, &SynthParams { speed: (p.speed as f64 / factor) as f32, ..p.clone() })?;
        if self.tweaks.pitch != 0.0 { pcm.samples = resample(&pcm.samples, (pcm.rate as f64 * factor) as u32, pcm.rate); }
        if self.tweaks.volume != 1.0 { for s in &mut pcm.samples { *s = (*s as f64 * self.tweaks.volume).clamp(-32768.0, 32767.0) as i16; } }
        Ok(pcm)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Tone;
    impl Engine for Tone {
        fn name(&self) -> String { "t".into() }
        /// One second of a constant value per unit of 1/speed, so the length shows what speed was asked for.
        fn synth(&self, _: &str, _: &str, p: &SynthParams) -> std::result::Result<Pcm, TtsError> { Ok(Pcm { samples: vec![1000; (24000.0 / p.speed) as usize], rate: 24000 }) }
    }
    fn run(t: Tweaks) -> Pcm { Tweaked { inner: Arc::new(Tone), tweaks: t }.synth("x", "v", &SynthParams { lang: "en".into(), speed: 1.0 }).unwrap() }

    #[test]
    fn pitch_keeps_the_length_and_volume_scales_and_clips() {
        let up = run(Tweaks::new(12.0, 1.0)); // clamped to +4 semitones
        assert!((up.samples.len() as i64 - 24000).abs() < 50, "{}", up.samples.len());
        assert_eq!(run(Tweaks::new(0.0, 2.0)).samples[0], 2000);
        assert_eq!(run(Tweaks::new(0.0, 0.5)).samples[0], 500);
        assert!(Tweaks::new(0.0, 1.0).is_neutral() && !Tweaks::new(1.0, 1.0).is_neutral());
        assert_eq!(Tweaks::new(-9.0, 9.0), Tweaks { pitch: -4.0, volume: 2.0 });
    }
}
