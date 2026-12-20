//! Turns what voice servers send (WAV or raw PCM at any rate) into 24 kHz mono 16-bit samples.
use super::{Pcm, SAMPLE_RATE};
use crate::{err, Result};

/// A RIFF/WAVE file: (sample rate, channels, mono-mixed samples). Only 16-bit PCM is supported.
fn read_wav(b: &[u8]) -> Result<(u32, Vec<i16>)> {
    if b.len() < 44 || &b[..4] != b"RIFF" || &b[8..12] != b"WAVE" { return err("The voice did not send WAV audio."); }
    let (mut pos, mut fmt, mut data) = (12, None, None);
    while pos + 8 <= b.len() {
        let size = u32::from_le_bytes(b[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = &b[pos + 8..(pos + 8 + size).min(b.len())];
        match &b[pos..pos + 4] {
            b"fmt " if body.len() >= 16 => fmt = Some((u16::from_le_bytes([body[2], body[3]]), u32::from_le_bytes(body[4..8].try_into().unwrap()), u16::from_le_bytes([body[14], body[15]]))),
            b"data" => data = Some(body),
            _ => {}
        }
        pos += 8 + size + (size & 1);
    }
    let (Some((channels, rate, bits)), Some(data)) = (fmt, data) else { return err("The WAV audio is damaged.") };
    if bits != 16 { return err(format!("{bits}-bit WAV audio is not supported; use 16-bit or PCM.")); }
    let ch = channels.max(1) as usize;
    let samples = data.chunks_exact(2 * ch).map(|f| (f.as_chunks::<2>().0.iter().map(|s| i16::from_le_bytes([s[0], s[1]]) as i32).sum::<i32>() / ch as i32) as i16).collect();
    Ok((rate, samples))
}

/// Linear resampling. Good enough for speech.
pub fn resample(s: &[i16], from: u32, to: u32) -> Vec<i16> {
    if from == to || s.is_empty() { return s.to_vec(); }
    let n = (s.len() as u64 * to as u64 / from as u64) as usize;
    (0..n).map(|i| {
        let pos = i as f64 * from as f64 / to as f64;
        let (a, frac) = (pos as usize, pos.fract());
        let (x, y) = (s[a.min(s.len() - 1)] as f64, s[(a + 1).min(s.len() - 1)] as f64);
        (x + (y - x) * frac) as i16
    }).collect()
}

/// 16-bit mono WAV bytes, for playing a sample in the window.
pub fn mono_wav(rate: u32, samples: &[i16]) -> Vec<u8> {
    let data_len = samples.len() as u32 * 2;
    let mut w = b"RIFF".to_vec();
    w.extend((36 + data_len).to_le_bytes());
    w.extend(b"WAVEfmt ");
    w.extend(16u32.to_le_bytes());
    w.extend([1, 0, 1, 0]);
    w.extend(rate.to_le_bytes());
    w.extend((rate * 2).to_le_bytes());
    w.extend([2, 0, 16, 0]);
    w.extend(b"data");
    w.extend(data_len.to_le_bytes());
    w.extend(samples.iter().flat_map(|x| x.to_le_bytes()));
    w
}

/// `raw_rate`: the sample rate when the bytes are headerless PCM (otherwise they must be WAV).
pub fn to_pipeline_pcm(bytes: &[u8], raw_rate: Option<u32>) -> Result<Pcm> {
    let (rate, samples) = match raw_rate {
        Some(r) if !bytes.starts_with(b"RIFF") => (r, bytes.as_chunks::<2>().0.iter().map(|c| i16::from_le_bytes([c[0], c[1]])).collect()),
        _ => read_wav(bytes)?,
    };
    if samples.is_empty() { return err("The server returned no audio."); }
    Ok(Pcm { samples: resample(&samples, rate, SAMPLE_RATE), rate: SAMPLE_RATE })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub fn wav(rate: u32, channels: u16, samples: &[i16]) -> Vec<u8> {
        let data: Vec<u8> = samples.iter().flat_map(|s| s.to_le_bytes()).collect();
        let mut w = b"RIFF".to_vec();
        w.extend((36 + data.len() as u32).to_le_bytes());
        w.extend(b"WAVEfmt ");
        w.extend(16u32.to_le_bytes());
        w.extend([1, 0]);
        w.extend(channels.to_le_bytes());
        w.extend(rate.to_le_bytes());
        w.extend((rate * 2 * channels as u32).to_le_bytes());
        w.extend([2 * channels as u8, 0, 16, 0]);
        w.extend(b"data");
        w.extend((data.len() as u32).to_le_bytes());
        w.extend(data);
        w
    }

    #[test]
    fn wav_at_other_rates_and_stereo_become_24k_mono() {
        assert_eq!(read_wav(&mono_wav(8000, &[1, -2, 3])).unwrap(), (8000, vec![1, -2, 3]));
        let one_second_22k = vec![1000i16; 22050];
        let p = to_pipeline_pcm(&wav(22050, 1, &one_second_22k), None).unwrap();
        assert!((p.samples.len() as i64 - 24000).abs() <= 1 && p.samples[100] == 1000);
        let stereo: Vec<i16> = (0..2400).flat_map(|_| [100i16, 300]).collect();
        let m = to_pipeline_pcm(&wav(24000, 2, &stereo), None).unwrap();
        assert_eq!((m.samples.len(), m.samples[0]), (2400, 200));
    }

    #[test]
    fn raw_pcm_uses_the_given_rate_and_bad_input_is_an_error() {
        let raw: Vec<u8> = [5i16, 5, 5, 5].iter().flat_map(|s| s.to_le_bytes()).collect();
        assert_eq!(to_pipeline_pcm(&raw, Some(12000)).unwrap().samples.len(), 8);
        assert!(to_pipeline_pcm(b"<html>nope</html>", None).is_err());
        assert!(to_pipeline_pcm(&[], Some(24000)).is_err());
    }
}
