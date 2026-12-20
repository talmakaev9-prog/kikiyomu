//! Pure-Rust M4B writer, byte-compatible with the mobile app's: copies AAC frames from ADTS
//! files into one `.m4b` with chapter marks (Nero `chpl` plus a QuickTime text track), cover
//! art and tags. No re-encoding, so combining chapters takes seconds.
use crate::{err, Result};
use std::path::{Path, PathBuf};

pub struct AacChapter {
    pub title: String,
    pub adts_path: PathBuf,
}

pub struct M4bInfo<'a> {
    pub sample_rate: u32,
    pub channels: u16,
    pub bitrate: u32,
    pub title: &'a str,
    pub artist: &'a str,
    pub album: &'a str,
    pub cover: Option<&'a [u8]>,
}

#[derive(Debug)]
pub struct M4bResult {
    pub duration_ms: u64,
    pub chapter_start_ms: Vec<u64>,
}

struct Frames {
    sizes: Vec<usize>,
    offsets: Vec<usize>,
    header_lens: Vec<usize>,
}

impl Frames {
    fn bytes(&self) -> usize { self.sizes.iter().sum() }
}

fn scan_adts(b: &[u8]) -> Frames {
    let mut f = Frames { sizes: vec![], offsets: vec![], header_lens: vec![] };
    let mut pos = 0;
    while pos + 7 <= b.len() {
        if b[pos] != 0xFF || b[pos + 1] & 0xF0 != 0xF0 {
            pos += 1; // resync
            continue;
        }
        let header = if b[pos + 1] & 1 == 1 { 7 } else { 9 };
        let len = ((b[pos + 3] as usize & 3) << 11) | ((b[pos + 4] as usize) << 3) | ((b[pos + 5] as usize & 0xE0) >> 5);
        if len < header || pos + len > b.len() { break; }
        f.sizes.push(len - header);
        f.offsets.push(pos);
        f.header_lens.push(header);
        pos += len;
    }
    f
}

/// Number of whole ADTS frames in [b], as [`write`] will mux them.
pub fn count_adts_frames(b: &[u8]) -> usize { scan_adts(b).sizes.len() }

/// Duration and chapter list of an MP4/M4B file: Nero `chpl` (what [`write`] and most tools use).
/// Anything unreadable gives no chapters rather than an error.
pub fn read_chapters(path: &Path) -> Result<(u64, Vec<(String, u64)>)> {
    use std::io::{Read, Seek, SeekFrom};
    let mut f = std::fs::File::open(path)?;
    let len = f.metadata()?.len();
    // Walk top-level boxes to find moov without reading the audio.
    let mut pos = 0u64;
    let mut moov = None;
    while pos + 8 <= len {
        f.seek(SeekFrom::Start(pos))?;
        let mut h = [0u8; 16];
        let n = f.read(&mut h)?;
        if n < 8 { break; }
        let mut size = u32::from_be_bytes(h[..4].try_into().unwrap()) as u64;
        let mut head = 8;
        if size == 1 && n >= 16 { size = u64::from_be_bytes(h[8..16].try_into().unwrap()); head = 16; }
        if size == 0 { size = len - pos; }
        if size < head { break; }
        if &h[4..8] == b"moov" { moov = Some((pos + head, size - head)); break; }
        pos += size;
    }
    let Some((off, size)) = moov else { return Ok((0, vec![])) };
    if size > 64 << 20 { return Ok((0, vec![])); }
    f.seek(SeekFrom::Start(off))?;
    let mut m = vec![0u8; size as usize];
    f.read_exact(&mut m)?;
    let find = |hay: &[u8], name: &[u8; 4]| hay.windows(4).position(|w| w == name);
    let dur = find(&m, b"mvhd").map(|i| i + 4).and_then(|i| {
        let v = *m.get(i)?;
        let (ts, d) = if v == 1 { (u32::from_be_bytes(m.get(i + 20..i + 24)?.try_into().ok()?) as u64, u64::from_be_bytes(m.get(i + 24..i + 32)?.try_into().ok()?)) }
                      else { (u32::from_be_bytes(m.get(i + 12..i + 16)?.try_into().ok()?) as u64, u32::from_be_bytes(m.get(i + 16..i + 20)?.try_into().ok()?) as u64) };
        (ts > 0).then(|| d * 1000 / ts)
    }).unwrap_or(0);
    let mut chapters = vec![];
    if let Some(i) = find(&m, b"chpl") {
        let mut p = i + 4 + 4 + 4; // after the name: version+flags, reserved
        if let Some(&count) = m.get(p) {
            p += 1;
            for _ in 0..count {
                let (Some(t), Some(&l)) = (m.get(p..p + 8), m.get(p + 8)) else { break };
                let Some(title) = m.get(p + 9..p + 9 + l as usize) else { break };
                chapters.push((String::from_utf8_lossy(title).into_owned(), u64::from_be_bytes(t.try_into().unwrap()) / 10_000));
                p += 9 + l as usize;
            }
        }
    }
    Ok((dur, chapters))
}

const FREQS: [u32; 13] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];
const MATRIX: [u32; 9] = [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000];

#[derive(Default)]
struct B(Vec<u8>);
impl B {
    fn u8(&mut self, v: u32) -> &mut Self { self.0.push(v as u8); self }
    fn u16(&mut self, v: u32) -> &mut Self { self.0.extend((v as u16).to_be_bytes()); self }
    fn u24(&mut self, v: u32) -> &mut Self { self.0.extend(&v.to_be_bytes()[1..]); self }
    fn u32(&mut self, v: u32) -> &mut Self { self.0.extend(v.to_be_bytes()); self }
    fn u64(&mut self, v: u64) -> &mut Self { self.0.extend(v.to_be_bytes()); self }
    fn bytes(&mut self, v: &[u8]) -> &mut Self { self.0.extend(v); self }
    fn zeros(&mut self, n: usize) -> &mut Self { self.0.resize(self.0.len() + n, 0); self }
}

fn boxed(kind: &str, payload: &[u8]) -> Vec<u8> {
    let mut b = B::default();
    b.u32(payload.len() as u32 + 8).bytes(kind.as_bytes()).bytes(payload);
    b.0
}
fn full(kind: &str, version: u32, flags: u32, payload: &[u8]) -> Vec<u8> {
    let mut b = B::default();
    b.u8(version).u24(flags).bytes(payload);
    boxed(kind, &b.0)
}
fn cat(parts: &[&[u8]]) -> Vec<u8> { parts.concat() }

fn mdhd(timescale: u32, duration: u64) -> Vec<u8> {
    let big = duration > 0xFFFF_FFFF;
    let mut o = B::default();
    if big { o.u64(0).u64(0).u32(timescale).u64(duration); } else { o.u32(0).u32(0).u32(timescale).u32(duration as u32); }
    o.u16(0x55C4).u16(0);
    full("mdhd", big as u32, 0, &o.0)
}
fn hdlr(kind: &str, name: &str) -> Vec<u8> {
    let mut o = B::default();
    o.u32(0).bytes(kind.as_bytes()).zeros(12).bytes(name.as_bytes()).u8(0);
    full("hdlr", 0, 0, &o.0)
}
fn dinf() -> Vec<u8> {
    boxed("dinf", &full("dref", 0, 0, &cat(&[&[0, 0, 0, 1], &full("url ", 0, 1, &[])])))
}
fn co64(offsets: &[u64]) -> Vec<u8> {
    let mut o = B::default();
    o.u32(offsets.len() as u32);
    for x in offsets { o.u64(*x); }
    full("co64", 0, 0, &o.0)
}
fn tkhd(track: u32, flags: u32, audio: bool, duration_ms: u32) -> Vec<u8> {
    let mut o = B::default();
    o.u32(0).u32(0).u32(track).u32(0).u32(duration_ms).zeros(8).u16(0).u16(0).u16(if audio { 0x0100 } else { 0 }).u16(0);
    for m in MATRIX { o.u32(m); }
    o.u32(0).u32(0);
    full("tkhd", 0, flags, &o.0)
}

fn item(name: &[u8], kind: u32, data: &[u8]) -> Vec<u8> {
    let mut d = B::default();
    d.u32(kind).u32(0).bytes(data);
    let mut o = B::default();
    o.u32(16 + d.0.len() as u32).bytes(name).u32(d.0.len() as u32 + 8).bytes(b"data").bytes(&d.0);
    o.0
}

/// Combines [chapters] into [out]. Fails on an unsupported sample rate or when no frames exist.
pub fn write(out: &Path, chapters: &[AacChapter], info: &M4bInfo) -> Result<M4bResult> {
    let Some(freq_idx) = FREQS.iter().position(|f| *f == info.sample_rate) else {
        return err(format!("Unsupported sample rate {}", info.sample_rate));
    };
    let (rate, channels) = (info.sample_rate as u64, info.channels as u32);
    let data: Vec<Vec<u8>> = chapters.iter().map(|c| std::fs::read(&c.adts_path)).collect::<std::io::Result<_>>()?;
    let frames: Vec<Frames> = data.iter().map(|d| scan_adts(d)).collect();
    let total_frames: usize = frames.iter().map(|f| f.sizes.len()).sum();
    if total_frames == 0 { return err("No audio frames"); }
    let audio_dur = total_frames as u64 * 1024;
    let duration_ms = audio_dur * 1000 / rate;
    let mut starts = vec![];
    let mut acc = 0u64;
    for f in &frames { starts.push(acc); acc += f.sizes.len() as u64 * 1024; }
    let chapter_start_ms: Vec<u64> = starts.iter().map(|s| s * 1000 / rate).collect();

    let text_samples: Vec<Vec<u8>> = chapters.iter().map(|c| {
        let t = c.title.as_bytes();
        let t = &t[..t.len().min(1000)];
        let mut o = B::default();
        o.u16(t.len() as u32).bytes(t).u32(12).bytes(b"encd").u32(0x100);
        o.0
    }).collect();
    let text_bytes: usize = text_samples.iter().map(Vec::len).sum();
    let ftyp = boxed("ftyp", &cat(&[b"M4B ", &[0, 0, 2, 0], b"M4B M4A mp42isom"]));

    let build_moov = |mdat_data_start: u64| -> Vec<u8> {
        let mut audio_offsets = vec![];
        let mut off = mdat_data_start;
        for f in &frames { audio_offsets.push(off); off += f.bytes() as u64; }
        let text_offset = off;
        let dur32 = duration_ms as u32;

        let mut mv = B::default();
        mv.u32(0).u32(0).u32(1000).u32(dur32).u32(0x00010000).u16(0x0100).zeros(10);
        for m in MATRIX { mv.u32(m); }
        mv.zeros(24).u32(3);
        let mvhd = full("mvhd", 0, 0, &mv.0);

        // audio track
        let asc = [((2 << 3) | (freq_idx >> 1)) as u8, (((freq_idx & 1) << 7) as u32 | (channels << 3)) as u8];
        let mut dsi = vec![0x05, asc.len() as u8];
        dsi.extend(asc);
        let mut dcd = B::default();
        dcd.u8(0x40).u8(0x15).u24(6144).u32(info.bitrate).u32(info.bitrate).bytes(&dsi);
        let mut es = B::default();
        es.u16(1).u8(0).u8(0x04).u8(dcd.0.len() as u32).bytes(&dcd.0).bytes(&[0x06, 0x01, 0x02]);
        let esds = full("esds", 0, 0, &cat(&[&[0x03, es.0.len() as u8], &es.0]));
        let mut mp4a = B::default();
        mp4a.zeros(6).u16(1).zeros(8).u16(channels).u16(16).u16(0).u16(0).u32(info.sample_rate << 16).bytes(&esds);
        let stsd_a = full("stsd", 0, 0, &cat(&[&[0, 0, 0, 1], &boxed("mp4a", &mp4a.0)]));
        let mut stts = B::default();
        stts.u32(1).u32(total_frames as u32).u32(1024);
        let stts_a = full("stts", 0, 0, &stts.0);
        let mut stsc = B::default();
        stsc.u32(frames.len() as u32);
        for (i, f) in frames.iter().enumerate() { stsc.u32(i as u32 + 1).u32(f.sizes.len() as u32).u32(1); }
        let mut stsz = B::default();
        stsz.u32(0).u32(total_frames as u32);
        for f in &frames { for s in &f.sizes { stsz.u32(*s as u32); } }
        let stbl_a = boxed("stbl", &cat(&[&stsd_a, &stts_a, &full("stsc", 0, 0, &stsc.0), &full("stsz", 0, 0, &stsz.0), &co64(&audio_offsets)]));
        let minf_a = boxed("minf", &cat(&[&full("smhd", 0, 0, &[0, 0, 0, 0]), &dinf(), &stbl_a]));
        let mdia_a = boxed("mdia", &cat(&[&mdhd(info.sample_rate, audio_dur), &hdlr("soun", "SoundHandler"), &minf_a]));
        let tref = boxed("tref", &boxed("chap", &[0, 0, 0, 2]));
        let trak_a = boxed("trak", &cat(&[&tkhd(1, 3, true, dur32), &tref, &mdia_a]));

        // chapter text track
        let mut te = B::default();
        te.zeros(6).u16(1).u32(0).u32(1).zeros(6).zeros(8).zeros(8).u16(0).u16(0).u8(0).u16(0).zeros(6).u8(0);
        let stsd_t = full("stsd", 0, 0, &cat(&[&[0, 0, 0, 1], &boxed("text", &te.0)]));
        let mut stts_t = B::default();
        stts_t.u32(chapters.len() as u32);
        for f in &frames { stts_t.u32(1).u32(f.sizes.len() as u32 * 1024); }
        let mut stsz_t = B::default();
        stsz_t.u32(0).u32(text_samples.len() as u32);
        for s in &text_samples { stsz_t.u32(s.len() as u32); }
        let mut stsc_t = B::default();
        stsc_t.u32(1).u32(1).u32(text_samples.len() as u32).u32(1);
        let stbl_t = boxed("stbl", &cat(&[&stsd_t, &full("stts", 0, 0, &stts_t.0), &full("stsc", 0, 0, &stsc_t.0), &full("stsz", 0, 0, &stsz_t.0), &co64(&[text_offset])]));
        let mut gm = B::default();
        gm.u16(0x40).u16(0x8000).u16(0x8000).u16(0x8000).u16(0).u16(0);
        let mut ta = B::default();
        ta.u32(0x2C).bytes(b"text").u16(1).u32(0).u32(0).u32(0).u32(1).u32(0).u32(0).u32(0).u32(0x4000).u16(0);
        let gmhd = boxed("gmhd", &cat(&[&full("gmin", 0, 0, &gm.0), &ta.0]));
        let minf_t = boxed("minf", &cat(&[&gmhd, &dinf(), &stbl_t]));
        let mdia_t = boxed("mdia", &cat(&[&mdhd(info.sample_rate, audio_dur), &hdlr("text", "ChapterHandler"), &minf_t]));
        let trak_t = boxed("trak", &cat(&[&tkhd(2, 2, false, dur32), &mdia_t]));

        // udta: Nero chapters + iTunes tags
        let mut chpl = B::default();
        chpl.u8(1).u24(0).u32(0).u8(chapters.len().min(255) as u32);
        for (i, c) in chapters.iter().enumerate().take(255) {
            let t = c.title.as_bytes();
            let t = &t[..t.len().min(255)];
            chpl.u64(starts[i] * 10_000_000 / rate).u8(t.len() as u32).bytes(t);
        }
        let mut ilst = vec![];
        if !info.title.is_empty() { ilst.extend(item(&[0xA9, b'n', b'a', b'm'], 1, info.title.as_bytes())); }
        if !info.artist.is_empty() { ilst.extend(item(&[0xA9, b'A', b'R', b'T'], 1, info.artist.as_bytes())); }
        if !info.album.is_empty() { ilst.extend(item(&[0xA9, b'a', b'l', b'b'], 1, info.album.as_bytes())); }
        ilst.extend(item(&[0xA9, b'g', b'e', b'n'], 1, b"Audiobook"));
        ilst.extend(item(b"stik", 21, &[2]));
        if let Some(c) = info.cover { ilst.extend(item(b"covr", if c.first() == Some(&0x89) { 14 } else { 13 }, c)); }
        let meta_hdlr = full("hdlr", 0, 0, &cat(&[&[0, 0, 0, 0], b"mdir", b"appl", &[0u8; 8], &[0]]));
        let meta = full("meta", 0, 0, &cat(&[&meta_hdlr, &boxed("ilst", &ilst)]));
        let udta = boxed("udta", &cat(&[&boxed("chpl", &chpl.0), &meta]));
        boxed("moov", &cat(&[&mvhd, &trak_a, &trak_t, &udta]))
    };

    let moov_size = build_moov(0).len() as u64;
    let data_start = ftyp.len() as u64 + moov_size + 16;
    let moov = build_moov(data_start);
    debug_assert_eq!(moov.len() as u64, moov_size);
    let audio_bytes: usize = frames.iter().map(Frames::bytes).sum();

    let mut file = Vec::with_capacity(data_start as usize + audio_bytes + text_bytes);
    file.extend(&ftyp);
    file.extend(&moov);
    let mut mdat = B::default();
    mdat.u32(1).bytes(b"mdat").u64(16 + (audio_bytes + text_bytes) as u64);
    file.extend(&mdat.0);
    for (d, f) in data.iter().zip(&frames) {
        for i in 0..f.sizes.len() {
            let start = f.offsets[i] + f.header_lens[i];
            file.extend(&d[start..start + f.sizes[i]]);
        }
    }
    for s in &text_samples { file.extend(s); }

    if let Some(p) = out.parent() { std::fs::create_dir_all(p)?; }
    let tmp = out.with_extension("m4b.part");
    std::fs::write(&tmp, &file)?;
    if out.exists() { std::fs::remove_file(out)?; }
    std::fs::rename(tmp, out)?;
    Ok(M4bResult { duration_ms, chapter_start_ms })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One ADTS frame of [len] bytes (7-byte header, no CRC).
    fn frame(len: usize) -> Vec<u8> {
        let mut f = vec![0xFF, 0xF1, 0x50, 0x80 | (len >> 11) as u8, (len >> 3) as u8, (((len & 7) << 5) | 0x1F) as u8, 0xFC];
        f.resize(len, 0);
        f
    }

    #[test]
    fn counts_whole_frames_and_skips_junk() {
        let mut b = vec![1, 2];
        for l in [20, 300, 9] { b.extend(frame(l)); }
        assert_eq!(count_adts_frames(&b), 3);
        let f = frame(100);
        let mut cut = frame(50);
        cut.extend(&f[..60]);
        assert_eq!(count_adts_frames(&cut), 1);
    }

    fn find(hay: &[u8], needle: &[u8]) -> Option<usize> { hay.windows(needle.len()).position(|w| w == needle) }

    #[test]
    fn two_chapters_become_one_m4b_with_chapter_marks() {
        let d = tempfile::tempdir().unwrap();
        let mut chapters = vec![];
        for (i, n) in [("One", 10usize), ("Two", 5)] {
            let p = d.path().join(format!("{i}.aac"));
            std::fs::write(&p, (0..n).flat_map(|_| frame(100)).collect::<Vec<u8>>()).unwrap();
            chapters.push(AacChapter { title: i.into(), adts_path: p });
        }
        let out = d.path().join("b.m4b");
        let r = write(&out, &chapters, &M4bInfo { sample_rate: 24000, channels: 1, bitrate: 64000, title: "T", artist: "A", album: "T", cover: None }).unwrap();
        assert_eq!(r.chapter_start_ms, vec![0, 10 * 1024 * 1000 / 24000]);
        assert_eq!(r.duration_ms, 15 * 1024 * 1000 / 24000);
        let b = std::fs::read(&out).unwrap();
        assert_eq!(&b[4..8], b"ftyp");
        let chpl = find(&b, b"chpl").unwrap();
        // version+flags+reserved (8 bytes), count, then 100ns start (8 bytes), name length, name
        assert_eq!(b[chpl + 4 + 8], 2);
        assert!(find(&b, b"One").is_some() && find(&b, b"Two").is_some());
        // every payload byte is there: 15 frames x (100-7)
        let mdat = find(&b, b"mdat").unwrap();
        assert!(b.len() - mdat > 15 * 93);
    }

    #[test]
    fn rejects_bad_input() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("e.aac");
        std::fs::write(&p, b"junk").unwrap();
        let ch = [AacChapter { title: "x".into(), adts_path: p }];
        let i = |rate| M4bInfo { sample_rate: rate, channels: 1, bitrate: 64000, title: "", artist: "", album: "", cover: None };
        assert!(write(&d.path().join("o"), &ch, &i(24001)).unwrap_err().to_string().contains("sample rate"));
        assert!(write(&d.path().join("o"), &ch, &i(24000)).unwrap_err().to_string().contains("No audio"));
    }
}
