//! Helper for the Script Regions REAPER action.
//!
//! Reads a screenplay, transcribes each recording with local Whisper, and finds
//! every place a script line is spoken. The action talks to it through files,
//! so REAPER never blocks while it works:
//!
//! - `--job`: one recording per line, `path<TAB>track name<TAB>probes`. The track
//!   name hints at which character is speaking (it may be empty). Probes are
//!   short excerpts of the recording as REAPER decodes it, `at|rate|file` joined
//!   by `;` (raw little-endian f32 mono), used to measure how far REAPER's
//!   decode is shifted from ours; lossy formats disagree on encoder padding.
//! - `--progress`: rewritten as it goes, `fraction<TAB>message`.
//! - `--cancel`: if this file appears, stop.
//! - `--out`: written once at the end (via a temporary file, so it's never seen
//!   half written). See [`write_result`] for the format.
//!
//! Screenplay import, decoding, transcription and take matching are Outtakes'
//! own, so recordings Outtakes has already transcribed come back instantly.
//!
//! Run with no arguments (double-clicked), it installs itself instead; see
//! [`install`].

#![windows_subsystem = "windows"]

use anyhow::{Context, Result, anyhow, bail};
use outtakes_core::align::{self, AlignConfig, Op, TakeMatch};
use outtakes_core::audio::{self, Pcm, snap};
use outtakes_core::script::{self, Script};
use outtakes_core::transcribe::{self, ModelKind, Word, setup};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

mod install;
mod sparse;

struct Args {
    script: PathBuf,
    job: PathBuf,
    out: PathBuf,
    progress: Option<PathBuf>,
    cancel: Option<PathBuf>,
    model: ModelKind,
    /// Peak level in dBFS below which sound is ignored, if set.
    gate: Option<f32>,
}

fn args() -> Result<Args> {
    let mut a = std::env::args().skip(1);
    let (mut script, mut job, mut out, mut progress, mut cancel, mut model, mut gate) = (None, None, None, None, None, ModelKind::Accurate, None);
    while let Some(k) = a.next() {
        let mut v = || a.next().ok_or_else(|| anyhow!("{k} needs a value"));
        match k.as_str() {
            "--script" => script = Some(PathBuf::from(v()?)),
            "--job" => job = Some(PathBuf::from(v()?)),
            "--out" => out = Some(PathBuf::from(v()?)),
            "--progress" => progress = Some(PathBuf::from(v()?)),
            "--cancel" => cancel = Some(PathBuf::from(v()?)),
            "--gate" => {
                let v = v()?;
                let db: f32 = v.parse().map_err(|_| anyhow!("--gate needs a level in dB, not {v}"))?;
                // dBFS never goes above 0, so "45" means -45.
                gate = Some(-db.abs());
            }
            "--model" => {
                model = match v()?.as_str() {
                    "fast" => ModelKind::Fast,
                    "accurate" => ModelKind::Accurate,
                    m => bail!("unknown model {m}: use fast or accurate"),
                }
            }
            _ => bail!("unknown argument {k}"),
        }
    }
    Ok(Args {
        script: script.ok_or_else(|| anyhow!("--script is required"))?,
        job: job.ok_or_else(|| anyhow!("--job is required"))?,
        out: out.ok_or_else(|| anyhow!("--out is required"))?,
        progress,
        cancel,
        model,
        gate,
    })
}

/// Write `text` to `path` through a temporary file, so a reader never sees it
/// half written.
fn write_atomic(path: &Path, text: &str) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, text)?;
    std::fs::rename(&tmp, path)
}

struct Progress {
    path: Option<PathBuf>,
    shown: f32,
    message: String,
}

impl Progress {
    fn set(&mut self, k: f32, message: &str) {
        let k = k.clamp(0.0, 1.0);
        if (k - self.shown).abs() < 0.003 && message == self.message {
            return;
        }
        self.shown = k;
        self.message = message.to_string();
        if let Some(p) = &self.path {
            // A failed write only costs one progress update.
            let _ = write_atomic(p, &format!("{k:.4}\t{message}\n"));
        }
    }
}

/// One recording to look through.
struct Job {
    path: PathBuf,
    hint: String,
    probes: Vec<Probe>,
}

/// A few seconds of the recording as REAPER plays it, starting `at` seconds
/// into the file (as REAPER counts them).
struct Probe {
    at: f64,
    rate: u32,
    file: PathBuf,
}

fn read_job(path: &Path) -> Result<Vec<Job>> {
    let text = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    Ok(text
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| {
            let mut f = l.split('\t');
            let path = PathBuf::from(f.next().unwrap_or("").trim());
            let hint = f.next().unwrap_or("").trim().to_string();
            let probes = f
                .next()
                .unwrap_or("")
                .split(';')
                .filter_map(|p| {
                    let mut x = p.splitn(3, '|');
                    Some(Probe { at: x.next()?.trim().parse().ok()?, rate: x.next()?.trim().parse().ok()?, file: PathBuf::from(x.next()?.trim()) })
                })
                .collect();
            Job { path, hint, probes }
        })
        .collect())
}

fn read_f32(path: &Path) -> Option<Vec<f32>> {
    let b = std::fs::read(path).ok()?;
    Some(b.as_chunks::<4>().0.iter().map(|c| f32::from_le_bytes(*c)).collect())
}

/// Normalised correlation of `a` with `b` shifted by `lag` samples, sampling
/// every `step`th sample.
fn ncc(a: &[f32], b: &[f32], lag: isize, step: usize) -> f32 {
    let (mut ab, mut aa, mut bb) = (0f64, 0f64, 0f64);
    let mut i = 0;
    while i < a.len() {
        let j = i as isize + lag;
        if j >= 0 && (j as usize) < b.len() {
            let (x, y) = (a[i] as f64, b[j as usize] as f64);
            ab += x * y;
            aa += x * x;
            bb += y * y;
        }
        i += step;
    }
    if aa <= 1e-12 || bb <= 1e-12 { 0.0 } else { (ab / (aa * bb).sqrt()) as f32 }
}

fn decimate(x: &[f32], k: usize) -> Vec<f32> {
    x.chunks(k).map(|c| c.iter().sum::<f32>() / c.len() as f32).collect()
}

/// How much later REAPER plays this recording than we decode it, in seconds,
/// measured by lining REAPER's excerpts up against our decode. `None` when no
/// excerpt lines up clearly (silence, say), in which case nothing is shifted.
fn reaper_shift(pcm: &Pcm, probes: &[Probe]) -> Option<f64> {
    const SEARCH: f64 = 0.5;
    const K: usize = 8;
    let mut best: Option<(f32, f64)> = None;
    for p in probes {
        if p.rate != pcm.rate {
            continue;
        }
        let Some(probe) = read_f32(&p.file) else { continue };
        if probe.len() < pcm.rate as usize / 2 {
            continue;
        }
        // Our audio from SEARCH before the excerpt to SEARCH after its end.
        let rate = pcm.rate as f64;
        let s = pcm.samples();
        let from = ((p.at - SEARCH) * rate).max(0.0) as usize;
        let to = (((p.at + SEARCH) * rate) as usize + probe.len()).min(s.len());
        if from >= to {
            continue;
        }
        let ours = &s[from..to];
        let base = (p.at * rate) as isize - from as isize; // where the excerpt sits in `ours` with no shift
        let span = (SEARCH * rate) as isize;
        // Coarse search on decimated audio, then refine at full rate.
        let (pd, od) = (decimate(&probe, K), decimate(ours, K));
        let mut coarse = (f32::MIN, 0isize);
        for lag in (base - span) / K as isize..=(base + span) / K as isize {
            let c = ncc(&pd, &od, lag, 1);
            if c > coarse.0 {
                coarse = (c, lag);
            }
        }
        let mut fine = (f32::MIN, 0isize);
        for lag in coarse.1 * K as isize - 2 * K as isize..=coarse.1 * K as isize + 2 * K as isize {
            let c = ncc(&probe, ours, lag, 1);
            if c > fine.0 {
                fine = (c, lag);
            }
        }
        // REAPER's sample i is our sample `fine.1 + i`, so REAPER is late by base - lag.
        let shift = (base - fine.1) as f64 / rate;
        if best.is_none_or(|b| fine.0 > b.0) {
            best = Some((fine.0, shift));
        }
    }
    best.filter(|b| b.0 >= 0.8).map(|b| b.1)
}

/// Who a recording was matched against.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Voice {
    /// One character, named by the track.
    Track(usize),
    /// One character, picked because their lines fit best.
    Auto(usize),
    /// Several characters (a table read): every line in the script.
    All,
}

/// A line found in a recording, in seconds from the start of the file.
struct Found {
    line: usize,
    start: f64,
    end: f64,
    coverage: f32,
    /// How loud the line is against the loudest speech in the recording, in
    /// dB. A mic's own actor sits near 0, another actor bleeding in far below.
    level: f32,
    /// The line's words that were heard: (word index in the line's text,
    /// start, end), in order.
    words: Vec<(usize, f64, f64)>,
}

struct FileResult {
    voice: Option<Voice>,
    found: Vec<Found>,
    /// Seconds REAPER plays this file later than we decode it (already applied).
    shift: f64,
    /// Lines left out because they stayed under the gate.
    gated: usize,
    error: Option<String>,
}

/// The words of a name, upper-cased: "Penumbra kid" is PENUMBRA, KID.
fn name_words(s: &str) -> Vec<String> {
    s.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(|w| w.to_uppercase()).collect()
}

/// Two name words that mean the same person: equal, or one is the other plus a
/// short ending ("PENUMBRA" and "PENUMBRAS"). Never a word hidden inside another
/// ("UMBRA" is not "PENUMBRA").
fn same_word(a: &str, b: &str) -> bool {
    let (short, long) = if a.len() <= b.len() { (a, b) } else { (b, a) };
    short == long || (short.len() >= 4 && long.len() - short.len() <= 2 && long.starts_with(short))
}

/// The character a track name refers to: the one whose every name word appears
/// in the track name ("Old Man VO" is OLD MAN). `None` unless exactly one fits.
fn speaker_for_track(script: &Script, track: &str) -> Option<usize> {
    let t = name_words(track);
    if t.is_empty() {
        return None;
    }
    let fits: Vec<usize> = (0..script.speakers.len())
        .filter(|i| {
            let s = name_words(&script.speakers[*i]);
            !s.is_empty() && s.iter().all(|w| t.iter().any(|x| same_word(w, x)))
        })
        .collect();
    (fits.len() == 1).then(|| fits[0])
}

/// How much of the script a set of matches accounts for, in words.
fn score(matches: &[TakeMatch], texts: &[String]) -> f32 {
    matches.iter().map(|m| m.coverage * align::normalize(&texts[m.line]).len() as f32).sum()
}

/// Match a transcript against the script: against the character the track is
/// named after, else whichever character fits best, or every line when more
/// than one character clearly speaks in the recording. A track name the words
/// clearly contradict (another character's lines fit at least twice as well)
/// is overruled.
fn match_lines(script: &Script, words: &[Word], hint: Option<usize>, iso: &dyn Fn(f64, f64) -> bool) -> (Voice, Vec<usize>, Vec<TakeMatch>) {
    let cfg = AlignConfig::default();
    let run = |idx: Vec<usize>| {
        let texts: Vec<String> = idx.iter().map(|i| script.lines[*i].spoken_text()).collect();
        let m = align::align(words, &texts, &cfg, iso);
        let s = score(&m, &texts);
        (idx, m, s)
    };
    let of = |sp: usize| script.lines.iter().enumerate().filter(|(_, l)| l.speaker == sp).map(|(i, _)| i).collect::<Vec<_>>();
    let mut per: Vec<(usize, Vec<usize>, Vec<TakeMatch>, f32)> = (0..script.speakers.len())
        .filter(|sp| script.lines.iter().any(|l| l.speaker == *sp))
        .map(|sp| {
            let (idx, m, s) = run(of(sp));
            (sp, idx, m, s)
        })
        .collect();
    per.sort_by(|a, b| b.3.total_cmp(&a.3));
    if let Some(sp) = hint
        && let Some(k) = per.iter().position(|p| p.0 == sp)
        && !(per[0].3 >= 6.0 && per[k].3 * 2.0 <= per[0].3)
    {
        let (_, idx, m, _) = per.swap_remove(k);
        return (Voice::Track(sp), idx, m);
    }
    // A second character with a real share of the lines means several voices
    // are in this recording: match it against the whole script.
    let several = per.len() >= 2 && per[1].3 >= 0.35 * per[0].3 && per[1].3 >= 6.0;
    if several || per.is_empty() {
        let (idx, m, _) = run((0..script.lines.len()).collect());
        return (Voice::All, idx, m);
    }
    let (sp, idx, m, _) = per.swap_remove(0);
    (Voice::Auto(sp), idx, m)
}

/// For each token `align::normalize` makes of `text`, the index of the
/// whitespace-separated word it came from.
fn token_words(text: &str) -> Vec<usize> {
    text.split_whitespace().enumerate().flat_map(|(i, w)| std::iter::repeat_n(i, align::normalize(w).len())).collect()
}

/// Loudness of each 10 ms frame from `from` to `to` seconds, in dB.
fn frame_db(samples: &[f32], rate: u32, from: f64, to: f64) -> Vec<f32> {
    let n = (rate as usize / 100).max(1);
    let frames = samples.len() / n;
    let a = ((from.max(0.0) * rate as f64) as usize / n).min(frames);
    let b = ((to.max(0.0) * rate as f64) as usize / n).min(frames);
    (a..b)
        .map(|f| {
            let s = &samples[f * n..(f + 1) * n];
            10.0 * (s.iter().map(|v| v * v).sum::<f32>() / n as f32).max(1e-12).log10()
        })
        .collect()
}

fn percentile(mut v: Vec<f32>, p: f32) -> Option<f32> {
    if v.is_empty() {
        return None;
    }
    v.sort_by(f32::total_cmp);
    Some(v[((v.len() - 1) as f32 * p) as usize])
}

/// Peak of each 10 ms frame from `from` to `to` seconds, in dBFS, with the
/// time the frame starts.
fn frame_peaks(samples: &[f32], rate: u32, from: f64, to: f64) -> Vec<(f64, f32)> {
    let n = (rate as usize / 100).max(1);
    let frames = samples.len() / n;
    let a = ((from.max(0.0) * rate as f64) as usize / n).min(frames);
    let b = ((to.max(0.0) * rate as f64) as usize / n).min(frames);
    (a..b)
        .map(|f| {
            let peak = samples[f * n..(f + 1) * n].iter().fold(0f32, |m, v| m.max(v.abs()));
            ((f * n) as f64 / rate as f64, 20.0 * peak.max(1e-6).log10())
        })
        .collect()
}

/// Apply a gate at `gate` dBFS to a line at [start, end]: `None` when its
/// peaks stay below it, else the line trimmed to the sound that crosses it
/// (plus a little room, as the cut points get).
fn gated(samples: &[f32], rate: u32, gate: f32, start: f64, end: f64) -> Option<(f64, f64)> {
    let peaks = frame_peaks(samples, rate, start, end);
    // The line's loud part, so one click doesn't hold a quiet line open.
    if percentile(peaks.iter().map(|p| p.1).collect(), 0.95)? < gate {
        return None;
    }
    let first = peaks.iter().find(|p| p.1 >= gate)?.0;
    let last = peaks.iter().rev().find(|p| p.1 >= gate)?.0 + 0.01;
    let cfg = snap::SnapConfig::default();
    Some(((first - cfg.pre_pad).max(start), (last + cfg.post_pad).min(end)))
}

/// What [`look_through`] found in one recording.
struct Looked {
    voice: Voice,
    /// In REAPER's time for the file.
    found: Vec<Found>,
    /// How far REAPER's decode is shifted from ours.
    shift: f64,
    /// Lines left out because they stayed under the gate.
    gated: usize,
}

/// Find the script's lines in one recording.
fn look_through(script: &Script, job: &Job, engine: &transcribe::Engine, model: ModelKind, gate: Option<f32>, cancel: &AtomicBool, progress: &mut dyn FnMut(f32, &str)) -> Result<Looked> {
    let name = job.path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let ing = audio::ingest(&job.path, cancel, |_, p| progress(p * 0.15, &format!("Reading {name}")))?;
    // Mostly-silent recordings (one character's stem from a multitrack session)
    // are listened to with the silences cut out: Whisper's word times drift by
    // seconds across long silences, and it imagines words in them.
    let wav16 = ing.wav16_path();
    let sound = sparse::sound_of(&wav16)?;
    let spans = sparse::sparse_spans(&sound);
    let is_sparse = spans.is_some();
    let (words_path, listen_to, work, pieces) = match spans {
        Some(spans) => {
            let cut = ing.cache.join("script-regions-condensed16k.wav");
            (ing.cache.join(format!("script-regions-words-{model:?}.json")), cut, ing.cache.join("script-regions"), Some(spans))
        }
        // Cached where Outtakes keeps it too, so neither has to listen twice.
        None => (ing.cache.join(format!("words-{model:?}.json")), wav16.clone(), ing.cache.clone(), None),
    };
    let words: Vec<Word> = match std::fs::read(&words_path).ok().and_then(|b| serde_json::from_slice(&b).ok()) {
        Some(w) => w,
        None => {
            let pieces = match &pieces {
                Some(spans) => Some(sparse::condense(&wav16, spans, &listen_to)?),
                None => None,
            };
            let threads = std::thread::available_parallelism().map(|n| (n.get() / 2).max(2)).unwrap_or(4);
            progress(0.15, &format!("Listening to {name}"));
            let mut w = transcribe::transcribe(engine, model, &listen_to, &work, threads, cancel, |p| {
                if let transcribe::Progress::Percent(p) = p {
                    progress(0.15 + p * 0.8, &format!("Listening to {name}"));
                }
            })?;
            if let Some(pieces) = &pieces {
                sparse::restore_times(&mut w, pieces);
                let _ = std::fs::remove_file(&listen_to);
            }
            let _ = std::fs::write(&words_path, serde_json::to_vec(&w)?);
            w
        }
    };
    if cancel.load(Ordering::Relaxed) {
        bail!("cancelled");
    }
    progress(0.96, &format!("Finding lines in {name}"));
    let pcm = Pcm::open(&ing.pcm_path(), ing.rate)?;
    let floor = ing.noise_floor_db;
    let iso = |a: f64, b: f64| snap::is_isolated(pcm.samples(), pcm.rate, floor, a, b);
    let hint = speaker_for_track(script, &job.hint);
    let (voice, idx, matches) = match_lines(script, &words, hint, &iso);
    let shift = reaper_shift(&pcm, &job.probes).unwrap_or(0.0);
    let dur = ing.duration();
    // The recording's loudest speech, to judge each line's level against.
    let loudest = percentile(frame_db(pcm.samples(), pcm.rate, 0.0, dur), 0.99).unwrap_or(0.0);
    let mut under_gate = 0;
    let found = matches
        .iter()
        .filter_map(|m| {
            let raw = (words[m.first_word].start, words[m.last_word].end);
            let lo = if m.first_word > 0 { words[m.first_word - 1].end } else { 0.0 };
            let hi = if m.last_word + 1 < words.len() { words[m.last_word + 1].start } else { dur.max(raw.1 + 1.0) };
            let (mut start, mut end) = snap::refine(pcm.samples(), pcm.rate, floor, raw.0, raw.1, lo, hi, &snap::SnapConfig::default());
            // Between a stem's lines there's nothing but silence, so a region can
            // safely take in all of the sound around its words.
            if is_sparse {
                (start, end) = sparse::widen_to_sound(&sound, start, end, lo, hi);
            }
            if let Some(g) = gate {
                match gated(pcm.samples(), pcm.rate, g, start, end) {
                    Some(span) => (start, end) = span,
                    None => {
                        under_gate += 1;
                        return None;
                    }
                }
            }
            let level = percentile(frame_db(pcm.samples(), pcm.rate, raw.0, raw.1), 0.9).map_or(-120.0, |l| l - loudest);
            let map = token_words(&script.lines[idx[m.line]].spoken_text());
            let mut heard: Vec<(usize, f64, f64)> = Vec::new();
            for op in &m.ops {
                if let Op::Match { s, w, .. } = op
                    && let Some(&i) = map.get(*s)
                {
                    let (a, b) = (words[*w].start + shift, words[*w].end + shift);
                    match heard.last_mut() {
                        Some(last) if last.0 == i => last.2 = last.2.max(b),
                        _ => heard.push((i, a, b)),
                    }
                }
            }
            Some(Found { line: idx[m.line], start: start + shift, end: end + shift, coverage: m.coverage, level, words: heard })
        })
        .collect();
    Ok(Looked { voice, found, shift, gated: under_gate })
}

/// The result file, one record per line, fields split by tabs:
///
/// ```text
/// OK                                   (or ERR <message> and nothing else)
/// S  speaker  name
/// L  line  number  speaker  text
/// F  file  voice  speaker  found  error  shift  gated   voice: track | auto | all | none
/// T  file  line  start  end  coverage  level  words
/// ```
///
/// T times are seconds into the file. `level` is in dB against the
/// recording's loudest speech. `words` lists the line's words heard,
/// `index:start:end` joined by `,` (index into the line's text split on
/// whitespace).
fn write_result(script: &Script, files: &[FileResult]) -> String {
    let clean = |s: &str| s.replace(['\t', '\r', '\n'], " ");
    let mut o = String::from("OK\n");
    for (i, s) in script.speakers.iter().enumerate() {
        let _ = writeln!(o, "S\t{i}\t{}", clean(s));
    }
    for (i, l) in script.lines.iter().enumerate() {
        let _ = writeln!(o, "L\t{i}\t{}\t{}\t{}", l.number, l.speaker, clean(&l.spoken_text()));
    }
    for (fi, f) in files.iter().enumerate() {
        let (voice, sp) = match f.voice {
            Some(Voice::Track(s)) => ("track", s as i64),
            Some(Voice::Auto(s)) => ("auto", s as i64),
            Some(Voice::All) => ("all", -1),
            None => ("none", -1),
        };
        let _ = writeln!(o, "F\t{fi}\t{voice}\t{sp}\t{}\t{}\t{:.5}\t{}", f.found.len(), clean(f.error.as_deref().unwrap_or("")), f.shift, f.gated);
        for t in &f.found {
            let words: Vec<String> = t.words.iter().map(|(i, a, b)| format!("{i}:{a:.3}:{b:.3}")).collect();
            let _ = writeln!(o, "T\t{fi}\t{}\t{:.4}\t{:.4}\t{:.3}\t{:.1}\t{}", t.line, t.start, t.end, t.coverage, t.level, words.join(","));
        }
    }
    o
}

fn run(a: &Args, cancel: &AtomicBool) -> Result<String> {
    let mut prog = Progress { path: a.progress.clone(), shown: -1.0, message: String::new() };
    prog.set(0.0, "Reading the screenplay");
    let script = script::load(&a.script).map_err(|e| anyhow!("{e}"))?;
    let jobs = read_job(&a.job)?;
    if jobs.is_empty() {
        bail!("no recordings to look through");
    }

    // The speech engine is Outtakes' own; fetch it the first time.
    let engine = match transcribe::locate().filter(|e| e.has_model(a.model)) {
        Some(e) => e,
        None => {
            setup::install(a.model, cancel, |step, p| {
                let what = match step {
                    setup::SetupStep::Engine => "Downloading the speech engine",
                    setup::SetupStep::Model => "Downloading the speech model",
                    setup::SetupStep::Unpacking => "Unpacking the speech engine",
                };
                prog.set(p * 0.999, what);
            })?;
            transcribe::locate().filter(|e| e.has_model(a.model)).ok_or_else(|| anyhow!("the speech engine didn't install"))?
        }
    };

    // Share the bar by file size: listening takes time in proportion to length.
    let sizes: Vec<f64> = jobs.iter().map(|j| std::fs::metadata(&j.path).map(|m| m.len() as f64).unwrap_or(0.0).max(1.0)).collect();
    let total: f64 = sizes.iter().sum();
    let mut before = 0.0;
    let mut files = Vec::with_capacity(jobs.len());
    for (j, size) in jobs.iter().zip(&sizes) {
        if cancel.load(Ordering::Relaxed) {
            bail!("cancelled");
        }
        let res = look_through(&script, j, &engine, a.model, a.gate, cancel, &mut |k, msg| prog.set(((before + k as f64 * size) / total) as f32, msg));
        if cancel.load(Ordering::Relaxed) {
            bail!("cancelled");
        }
        files.push(match res {
            Ok(l) => FileResult { voice: Some(l.voice), found: l.found, shift: l.shift, gated: l.gated, error: None },
            Err(e) => FileResult { voice: None, found: Vec::new(), shift: 0.0, gated: 0, error: Some(format!("{e:#}")) },
        });
        before += size;
    }
    prog.set(1.0, "Done");
    Ok(write_result(&script, &files))
}

fn main() {
    let raw: Vec<String> = std::env::args().skip(1).collect();
    if raw.is_empty() || raw[0] == "--install" {
        let reaper_dir = raw.iter().position(|a| a == "--reaper-dir").and_then(|i| raw.get(i + 1)).map(PathBuf::from);
        std::process::exit(install::run(install::Options { reaper_dir, interactive: raw.is_empty() }));
    }
    let a = match args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e:#}");
            std::process::exit(2);
        }
    };
    let cancel = Arc::new(AtomicBool::new(false));
    if let Some(flag) = a.cancel.clone() {
        let c = cancel.clone();
        std::thread::spawn(move || {
            while !c.load(Ordering::Relaxed) {
                if flag.exists() {
                    c.store(true, Ordering::Relaxed);
                }
                std::thread::sleep(Duration::from_millis(200));
            }
        });
    }
    let text = match run(&a, &cancel) {
        Ok(t) => t,
        Err(e) => format!("ERR\t{}\n", format!("{e:#}").replace(['\t', '\r', '\n'], " ")),
    };
    if write_atomic(&a.out, &text).is_err() {
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn script(src: &str) -> Script {
        // Tests run in parallel, so each call needs its own file.
        static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let p = std::env::temp_dir().join(format!("script-regions-test-{}-{n}.fountain", std::process::id()));
        std::fs::write(&p, src).unwrap();
        let s = script::load(&p).unwrap();
        let _ = std::fs::remove_file(&p);
        s
    }

    fn words(text: &str, at: f64) -> Vec<Word> {
        text.split_whitespace().enumerate().map(|(i, w)| Word { text: w.into(), start: at + i as f64 * 0.4, end: at + i as f64 * 0.4 + 0.3, prob: 0.9 }).collect()
    }

    const SRC: &str = "INT. BAR - NIGHT\n\nSLICK\nWe need to talk about the money you owe me.\n\nSHAYD\nI paid you back last Tuesday, every last cent.\n\nSLICK\nThen why is my wallet still so light tonight?\n";

    #[test]
    fn track_names_pick_characters() {
        let s = script(SRC);
        assert_eq!(speaker_for_track(&s, "Slick"), s.speaker_index("SLICK"));
        assert_eq!(speaker_for_track(&s, "shayd vox"), s.speaker_index("SHAYD"));
        assert_eq!(speaker_for_track(&s, "Audio 1"), None);
        assert_eq!(speaker_for_track(&s, ""), None);
    }

    #[test]
    fn track_names_match_words_not_substrings() {
        let s = script("INT. VOID - NIGHT\n\nUMBRA\nSay.\n\nPENUMBRAS\nI wouldn't dare forget.\n\nOLD MAN\nHm.\n");
        let (u, p, o) = (s.speaker_index("UMBRA"), s.speaker_index("PENUMBRAS"), s.speaker_index("OLD MAN"));
        assert_eq!(speaker_for_track(&s, "Penumbra kid"), p);
        assert_eq!(speaker_for_track(&s, "Penumbra demon"), p);
        assert_eq!(speaker_for_track(&s, "Umbra"), u);
        assert_eq!(speaker_for_track(&s, "Old Man VO"), o);
        assert_eq!(speaker_for_track(&s, "Man"), None);
    }

    #[test]
    fn words_overrule_a_wrong_track_name() {
        let s = script(SRC);
        let w = words("i paid you back last tuesday every last cent", 1.0);
        let slick = s.speaker_index("SLICK");
        let (voice, _, _) = match_lines(&s, &w, slick, &|_, _| false);
        assert_eq!(voice, Voice::Auto(s.speaker_index("SHAYD").unwrap()));
    }

    #[test]
    fn one_voice_picks_its_character() {
        let s = script(SRC);
        let mut w = words("we need to talk about the money you owe me", 1.0);
        w.extend(words("then why is my wallet still so light tonight", 20.0));
        let (voice, idx, m) = match_lines(&s, &w, None, &|_, _| false);
        assert_eq!(voice, Voice::Auto(s.speaker_index("SLICK").unwrap()));
        let lines: Vec<usize> = m.iter().map(|m| idx[m.line]).collect();
        assert_eq!(lines, vec![0, 2]);
    }

    #[test]
    fn table_read_matches_every_line() {
        let s = script(SRC);
        let mut w = words("we need to talk about the money you owe me", 1.0);
        w.extend(words("i paid you back last tuesday every last cent", 10.0));
        w.extend(words("then why is my wallet still so light tonight", 20.0));
        let (voice, idx, m) = match_lines(&s, &w, None, &|_, _| false);
        assert_eq!(voice, Voice::All);
        let lines: Vec<usize> = m.iter().map(|m| idx[m.line]).collect();
        assert_eq!(lines, vec![0, 1, 2]);
    }

    #[test]
    fn result_format() {
        let s = script(SRC);
        let files = vec![
            FileResult { voice: Some(Voice::Track(0)), found: vec![Found { line: 0, start: 1.0, end: 4.5, coverage: 1.0, level: -2.5, words: vec![(0, 1.1, 1.4), (2, 2.0, 2.3)] }], shift: 0.077, gated: 2, error: None },
            FileResult { voice: None, found: vec![], shift: 0.0, gated: 0, error: Some("can't\tdecode".into()) },
        ];
        let r = write_result(&s, &files);
        assert!(r.starts_with("OK\n"));
        assert!(r.contains("\nF\t0\ttrack\t0\t1\t\t0.07700\t2\n"));
        assert!(r.contains("\nT\t0\t0\t1.0000\t4.5000\t1.000\t-2.5\t0:1.100:1.400,2:2.000:2.300\n"));
        assert!(r.contains("\nF\t1\tnone\t-1\t0\tcan't decode\t0.00000\t0\n"));
    }

    #[test]
    fn gate_drops_quiet_lines_and_trims_loud_ones() {
        // 1 s of silence, 1 s at -6 dBFS, 1 s at -40 dBFS, at 1 kHz.
        let rate = 1000;
        let mut s = vec![0.0f32; 1000];
        s.extend((0..1000).map(|i| if i % 2 == 0 { 0.5 } else { -0.5 }));
        s.extend((0..1000).map(|i| if i % 2 == 0 { 0.01 } else { -0.01 }));
        // The quiet second is under a -30 dB gate; over a -50 dB one.
        assert!(gated(&s, rate, -30.0, 2.0, 3.0).is_none());
        assert!(gated(&s, rate, -50.0, 2.0, 3.0).is_some());
        // A line spanning silence and the loud second is trimmed to it.
        let (a, b) = gated(&s, rate, -30.0, 0.0, 2.9).unwrap();
        assert!((a - 0.94).abs() < 0.011, "{a}");
        assert!((b - 2.15).abs() < 0.011, "{b}");
    }

    #[test]
    fn tokens_map_back_to_words() {
        // The dash makes no token; "and/or" and "Old-fashioned" make two each.
        assert_eq!(token_words("It's fine — and/or Old-fashioned"), vec![0, 1, 3, 3, 4, 4]);
        let text = "It's fine — and/or Old-fashioned";
        assert_eq!(token_words(text).len(), align::normalize(text).len());
    }
}
