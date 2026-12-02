//! Mostly-silent recordings, such as one character's stem from a multitrack
//! session, are transcribed with their silences cut out, and the word times
//! are mapped back afterwards. Over long silences Whisper's word times drift
//! by seconds (a word after a gap tends to land on the edge of its 30 s
//! window), and it imagines words ("Thank you.") in the quiet.

use anyhow::{Context, Result};
use outtakes_core::transcribe::Word;
use std::path::Path;

/// How far above the recording's noise floor counts as sound.
const ABOVE_FLOOR_DB: f32 = 12.0;
/// Pauses shorter than this stay inside a stretch of sound.
const BRIDGE: f64 = 0.5;
/// Room kept around each stretch, so soft word edges survive.
const PAD: f64 = 0.2;
/// A silence at least this long counts towards the recording being sparse.
const LONG_GAP: f64 = 2.0;
/// Share of the recording in long silences that makes it sparse. Session
/// recordings with pauses between takes sit well under this (up to about a
/// third); single-character stems sit well over it.
const SPARSE: f64 = 0.5;
/// Silence put between stretches in the condensed audio, so Whisper still
/// hears them as separate.
const JOIN: f64 = 0.6;

/// A stretch of the condensed audio: it starts at `cond` seconds and is the
/// recording's audio from `orig` seconds on, `len` seconds long.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Piece {
    pub cond: f64,
    pub orig: f64,
    pub len: f64,
}

fn read(path: &Path) -> Result<(Vec<f32>, hound::WavSpec)> {
    let mut r = hound::WavReader::open(path).with_context(|| format!("reading {}", path.display()))?;
    let spec = r.spec();
    let ch = spec.channels.max(1) as usize;
    let raw: Vec<f32> = match spec.sample_format {
        hound::SampleFormat::Float => r.samples::<f32>().collect::<Result<_, _>>()?,
        hound::SampleFormat::Int => {
            let scale = 1.0 / (1u64 << (spec.bits_per_sample - 1)) as f32;
            r.samples::<i32>().map(|s| s.map(|v| v as f32 * scale)).collect::<Result<_, _>>()?
        }
    };
    let mono = if ch == 1 { raw } else { raw.chunks(ch).map(|c| c.iter().sum::<f32>() / ch as f32).collect() };
    Ok((mono, spec))
}

/// A recording's sound: where it is, and how long the whole thing is.
pub struct Sound {
    /// Unbroken runs of sound (seconds), unpadded.
    pub runs: Vec<(f64, f64)>,
    pub dur: f64,
}

/// Where a recording has sound: 10 ms frames well above its noise floor.
pub fn sound_of(path: &Path) -> Result<Sound> {
    let (x, spec) = read(path)?;
    Ok(sound(&x, spec.sample_rate))
}

fn sound(x: &[f32], rate: u32) -> Sound {
    let frame = (rate as usize / 100).max(1);
    let db: Vec<f32> = x.chunks(frame).map(|c| 10.0 * (c.iter().map(|v| v * v).sum::<f32>() / c.len() as f32 + 1e-12).log10()).collect();
    let secs = frame as f64 / rate as f64;
    let dur = db.len() as f64 * secs;
    if db.is_empty() {
        return Sound { runs: Vec::new(), dur };
    }
    let mut sorted = db.clone();
    sorted.sort_by(|a, b| a.total_cmp(b));
    let threshold = sorted[sorted.len() / 10] + ABOVE_FLOOR_DB;
    let mut runs = Vec::new();
    let mut start = None;
    for (i, d) in db.iter().enumerate() {
        match (*d > threshold, start) {
            (true, None) => start = Some(i),
            (false, Some(s)) => {
                runs.push((s as f64 * secs, i as f64 * secs));
                start = None;
            }
            _ => {}
        }
    }
    if let Some(s) = start {
        runs.push((s as f64 * secs, dur));
    }
    Sound { runs, dur }
}

/// The stretches to keep when condensing, when the recording is sparse enough
/// to be worth it; `None` otherwise.
pub fn sparse_spans(s: &Sound) -> Option<Vec<(f64, f64)>> {
    let (runs, dur) = (&s.runs, s.dur);
    if runs.is_empty() {
        return None;
    }
    let mut long = 0.0;
    let mut prev = 0.0;
    for (a, b) in runs {
        if a - prev >= LONG_GAP {
            long += a - prev;
        }
        prev = *b;
    }
    if dur - prev >= LONG_GAP {
        long += dur - prev;
    }
    if long < SPARSE * dur {
        return None;
    }

    let mut out: Vec<(f64, f64)> = Vec::new();
    for &(a, b) in runs {
        let (a, b) = ((a - PAD).max(0.0), (b + PAD).min(dur));
        match out.last_mut() {
            Some(last) if a - last.1 < BRIDGE => last.1 = last.1.max(b),
            _ => out.push((a, b)),
        }
    }
    Some(out)
}

/// Write the stretches of `src` back to back, a short silence apart, to `dst`.
pub fn condense(src: &Path, spans: &[(f64, f64)], dst: &Path) -> Result<Vec<Piece>> {
    let (x, spec) = read(src)?;
    let rate = spec.sample_rate as f64;
    let out_spec = hound::WavSpec { channels: 1, sample_rate: spec.sample_rate, bits_per_sample: 16, sample_format: hound::SampleFormat::Int };
    let mut w = hound::WavWriter::create(dst, out_spec).with_context(|| format!("writing {}", dst.display()))?;
    let join = (JOIN * rate) as usize;
    let mut pieces = Vec::with_capacity(spans.len());
    let mut written = 0usize;
    for &(a, b) in spans {
        let (i, j) = (((a * rate) as usize).min(x.len()), ((b * rate) as usize).min(x.len()));
        if j <= i {
            continue;
        }
        pieces.push(Piece { cond: written as f64 / rate, orig: i as f64 / rate, len: (j - i) as f64 / rate });
        for v in &x[i..j] {
            w.write_sample((v.clamp(-1.0, 1.0) * 32767.0) as i16)?;
        }
        for _ in 0..join {
            w.write_sample(0i16)?;
        }
        written += j - i + join;
    }
    w.finalize()?;
    Ok(pieces)
}

/// The piece a condensed time belongs to. Times in the silence between pieces
/// go to the next piece for a start and the previous one for an end.
fn piece_at(pieces: &[Piece], t: f64, is_start: bool) -> usize {
    let k = pieces.partition_point(|p| p.cond <= t).saturating_sub(1);
    if is_start && t > pieces[k].cond + pieces[k].len && k + 1 < pieces.len() { k + 1 } else { k }
}

/// A condensed time as a time in the recording, kept inside piece `k`.
fn in_piece(p: Piece, t: f64) -> f64 {
    p.orig + (t - p.cond).clamp(0.0, p.len)
}

fn to_orig(pieces: &[Piece], t: f64, is_start: bool) -> f64 {
    if pieces.is_empty() {
        return t;
    }
    in_piece(pieces[piece_at(pieces, t, is_start)], t)
}

/// Put each word back on the recording's clock. A word Whisper stretched
/// across a joining silence stays whole on whichever side holds more of it.
pub fn restore_times(words: &mut [Word], pieces: &[Piece]) {
    if pieces.is_empty() {
        return;
    }
    for w in words {
        let (ks, ke) = (piece_at(pieces, w.start, true), piece_at(pieces, w.end, false));
        let (s, e) = if ks < ke {
            let (ps, pe) = (pieces[ks], pieces[ke]);
            let before = (ps.cond + ps.len - w.start).max(0.0);
            let after = (w.end - pe.cond).max(0.0);
            if after >= before { (pe.orig, in_piece(pe, w.end)) } else { (in_piece(ps, w.start), ps.orig + ps.len) }
        } else {
            (to_orig(pieces, w.start, true), to_orig(pieces, w.end, false))
        };
        w.start = s;
        w.end = e.max(s);
    }
}

/// Widen a line's [start, end] to cover the runs of sound its edges sit in
/// (a quiet "Hmm?" the transcript missed, a soft first word), without
/// crossing the neighbouring words at `lo` / `hi` or moving more than a
/// second and a half.
pub fn widen_to_sound(s: &Sound, start: f64, end: f64, lo: f64, hi: f64) -> (f64, f64) {
    const NEAR: f64 = 0.12;
    const MAX: f64 = 1.5;
    // Runs a short breath apart count as one.
    let mut runs: Vec<(f64, f64)> = Vec::new();
    for &(a, b) in &s.runs {
        match runs.last_mut() {
            Some(l) if a - l.1 <= 0.25 => l.1 = b,
            _ => runs.push((a, b)),
        }
    }
    let mut a = start;
    if let Some(r) = runs.iter().find(|r| r.0 - NEAR <= start && start <= r.1 + NEAR) {
        a = a.min((r.0 - 0.05).max(lo + 0.02).max(start - MAX));
    }
    let mut b = end;
    if let Some(r) = runs.iter().find(|r| r.0 - NEAR <= end && end <= r.1 + NEAR) {
        b = b.max((r.1 + 0.1).min(hi - 0.02).min(end + MAX));
    }
    (a.max(0.0), b.min(s.dur))
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: u32 = 16_000;

    /// Silence with tones where the speech would be.
    fn stem(len: f64, sound: &[(f64, f64)]) -> Vec<f32> {
        let mut x = vec![0f32; (len * RATE as f64) as usize];
        for &(a, b) in sound {
            for i in (a * RATE as f64) as usize..(b * RATE as f64) as usize {
                x[i] = (i as f32 * 0.3).sin() * 0.3;
            }
        }
        x
    }

    #[test]
    fn stems_are_sparse_and_sessions_are_not() {
        let spans = sparse_spans(&sound(&stem(60.0, &[(9.6, 13.7), (18.3, 20.4), (20.9, 22.1)]), RATE)).expect("sparse");
        // Padded, and the 0.5 s pause bridged.
        assert_eq!(spans.len(), 2);
        assert!((spans[0].0 - 9.4).abs() < 0.02 && (spans[0].1 - 13.9).abs() < 0.02);
        assert!((spans[1].0 - 18.1).abs() < 0.02 && (spans[1].1 - 22.3).abs() < 0.02);
        // Talking most of the time with short pauses: left alone.
        let busy: Vec<(f64, f64)> = (0..20).map(|k| (k as f64 * 3.0, k as f64 * 3.0 + 2.2)).collect();
        assert!(sparse_spans(&sound(&stem(60.0, &busy), RATE)).is_none());
    }

    #[test]
    fn times_map_back() {
        let pieces = [Piece { cond: 0.0, orig: 9.4, len: 4.5 }, Piece { cond: 5.1, orig: 18.1, len: 4.2 }];
        assert!((to_orig(&pieces, 1.0, true) - 10.4).abs() < 1e-9);
        assert!((to_orig(&pieces, 5.6, true) - 18.6).abs() < 1e-9);
        // In the joining silence: a start goes forward, an end goes back.
        assert!((to_orig(&pieces, 4.8, true) - 18.1).abs() < 1e-9);
        assert!((to_orig(&pieces, 4.8, false) - 13.9).abs() < 1e-9);
        let mut w = vec![Word { text: "hm".into(), start: 4.7, end: 4.9, prob: 1.0 }];
        restore_times(&mut w, &pieces);
        assert!(w[0].end >= w[0].start);
    }

    #[test]
    fn a_word_across_a_join_stays_on_its_side() {
        let pieces = [Piece { cond: 0.0, orig: 9.4, len: 4.5 }, Piece { cond: 5.1, orig: 18.1, len: 4.2 }];
        // Mostly after the join: all of it in the second piece.
        let mut w = vec![Word { text: "and".into(), start: 4.45, end: 5.4, prob: 1.0 }];
        restore_times(&mut w, &pieces);
        assert!((w[0].start - 18.1).abs() < 1e-9 && (w[0].end - 18.4).abs() < 1e-9);
        // Mostly before it: all of it in the first.
        let mut w = vec![Word { text: "this".into(), start: 4.0, end: 5.2, prob: 1.0 }];
        restore_times(&mut w, &pieces);
        assert!((w[0].start - 13.4).abs() < 1e-9 && (w[0].end - 13.9).abs() < 1e-9);
    }

    #[test]
    fn regions_widen_to_the_sound_they_sit_in() {
        let s = sound(&stem(30.0, &[(18.26, 20.44), (20.98, 22.13)]), RATE);
        // The transcript stopped at 19.8; the sound runs on to 20.44.
        let (a, b) = widen_to_sound(&s, 18.3, 19.8, 13.9, 20.89);
        assert!((a - 18.21).abs() < 0.02 && (b - 20.54).abs() < 0.02, "{a} {b}");
        // Never into the next word.
        let (_, b) = widen_to_sound(&s, 18.3, 19.8, 13.9, 20.0);
        assert!((b - 19.98).abs() < 1e-9);
    }

    #[test]
    fn condensed_audio_round_trips() {
        let dir = std::env::temp_dir().join(format!("script-regions-sparse-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let src = dir.join("in.wav");
        let x = stem(30.0, &[(5.0, 6.0), (20.0, 21.0)]);
        let spec = hound::WavSpec { channels: 1, sample_rate: RATE, bits_per_sample: 16, sample_format: hound::SampleFormat::Int };
        let mut w = hound::WavWriter::create(&src, spec).unwrap();
        for v in &x {
            w.write_sample((v * 32767.0) as i16).unwrap();
        }
        w.finalize().unwrap();
        let spans = sparse_spans(&sound_of(&src).unwrap()).expect("sparse");
        let dst = dir.join("out.wav");
        let pieces = condense(&src, &spans, &dst).unwrap();
        assert_eq!(pieces.len(), 2);
        let (y, _) = read(&dst).unwrap();
        // 2 × 1.4 s of padded sound plus two joins.
        assert!((y.len() as f64 / RATE as f64 - (2.8 + 2.0 * JOIN)).abs() < 0.02);
        // The second tone starts 0.2 s into the second piece.
        assert!((to_orig(&pieces, pieces[1].cond + 0.2, true) - 20.0).abs() < 0.01);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
