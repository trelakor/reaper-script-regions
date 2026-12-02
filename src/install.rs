//! Self-install: double-clicking the helper (no arguments) copies it and the
//! action script into REAPER's Scripts folder and adds the action to REAPER's
//! action list, so sharing the tool is sharing this one file.
//!
//! `--install [--reaper-dir DIR]` does the same without asking; DIR is a REAPER
//! resource folder (default `%APPDATA%\REAPER`, or a portable install).

use anyhow::{Context, Result, anyhow, bail};
use std::path::{Path, PathBuf};

const LUA: &str = include_str!("../reaper/Script Regions.lua");
const FOLDER: &str = "Script Regions";
const LUA_NAME: &str = "Script Regions.lua";
const EXE_NAME: &str = "script-regions.exe";
/// Fixed so reinstalling never adds a second copy of the action.
const ACTION_ID: &str = "RS7aeb9f28f1b4c0b6b3380788807fea5ac10d1765";

pub struct Options {
    pub reaper_dir: Option<PathBuf>,
    /// Ask before installing and report the outcome in message boxes.
    pub interactive: bool,
}

pub fn run(o: Options) -> i32 {
    match install(&o) {
        Ok(Some(done)) => {
            if o.interactive {
                message(&done, MB_ICONINFORMATION);
            }
            0
        }
        Ok(None) => 1,
        Err(e) => {
            if o.interactive {
                message(&format!("Couldn't install Script Regions:\n\n{e:#}"), MB_ICONERROR);
            }
            1
        }
    }
}

fn default_reaper_dir() -> Option<PathBuf> {
    std::env::var_os("APPDATA").map(|a| PathBuf::from(a).join("REAPER"))
}

/// Returns the success message, or None if the user backed out.
fn install(o: &Options) -> Result<Option<String>> {
    let custom = o.reaper_dir.is_some();
    let dir = o.reaper_dir.clone().or_else(default_reaper_dir).ok_or_else(|| anyhow!("can't find the AppData folder"))?;
    if !dir.join("reaper.ini").exists() {
        bail!(
            "REAPER's settings aren't at {}.\n\nOpen REAPER once and close it, then run this again. For a portable REAPER, put {EXE_NAME} and {LUA_NAME} together in its Scripts folder and load the script from the action list.",
            dir.display()
        );
    }
    if o.interactive
        && ask(
            &format!("Install the Script Regions action for REAPER?\n\nIt goes in {}.", dir.join("Scripts").join(FOLDER).display()),
            MB_ICONQUESTION,
        ) != IDOK
    {
        return Ok(None);
    }
    // REAPER writes its action list back when it closes, which would drop the
    // new action, so it has to be closed while it's added.
    if !custom {
        while reaper_running() {
            if !o.interactive {
                bail!("REAPER is running");
            }
            if ask("Close REAPER first, then press OK.", MB_ICONWARNING) != IDOK {
                return Ok(None);
            }
        }
    }

    let target = dir.join("Scripts").join(FOLDER);
    std::fs::create_dir_all(&target).with_context(|| format!("creating {}", target.display()))?;
    std::fs::write(target.join(LUA_NAME), LUA).context("writing the action script")?;
    let me = std::env::current_exe().context("finding this program")?;
    let exe = target.join(EXE_NAME);
    if !same_file(&me, &exe) {
        std::fs::copy(&me, &exe).with_context(|| format!("copying to {}", exe.display()))?;
    }
    let added = register(&dir.join("reaper-kb.ini"))?;

    let mut text = String::from("Script Regions is installed.\n\nIn REAPER, open Actions > Show action list and search for \"Script Regions\".");
    if !added {
        text.push_str(" (It was already in the list; the files are updated.)");
    }
    text.push_str("\n\nThe first run downloads the speech engine and model (about 600 MB), once.");

    // The Whisper engine is built against Microsoft's C++ runtime, which most
    // PCs have but a fresh Windows doesn't.
    if o.interactive && !has_vc_runtime() {
        let yes = ask(
            "Script Regions also needs the Microsoft Visual C++ runtime, which this PC doesn't have yet.\n\nDownload and install it now? (About 25 MB. Windows will ask for permission.)",
            MB_ICONQUESTION,
        ) == IDOK;
        if let Err(e) = if yes { install_vc_runtime() } else { Err(anyhow!("skipped")) } {
            if yes {
                text.push_str(&format!("\n\nThe Visual C++ runtime didn't install ({e:#})."));
            }
            text.push_str(&format!("\n\nBefore the first run, install the Visual C++ runtime from {VC_URL}"));
        }
    }
    Ok(Some(text))
}

const VC_URL: &str = "https://aka.ms/vs/17/release/vc_redist.x64.exe";

fn has_vc_runtime() -> bool {
    let sys = std::env::var_os("SystemRoot").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("C:\\Windows"));
    ["msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll"].iter().all(|f| sys.join("System32").join(f).exists())
}

fn install_vc_runtime() -> Result<()> {
    let dest = std::env::temp_dir().join(format!("script-regions-vc_redist-{}.exe", std::process::id()));
    let cancel = std::sync::atomic::AtomicBool::new(false);
    outtakes_core::transcribe::setup::download(VC_URL, &dest, &cancel, |_, _| {})?;
    let status = std::process::Command::new(&dest).args(["/install", "/passive", "/norestart"]).status();
    let _ = std::fs::remove_file(&dest);
    // 1638: a newer version is already there. 3010: installed, restart pending.
    match status.context("starting the installer")?.code() {
        Some(0 | 1638 | 3010) => Ok(()),
        Some(1602) => bail!("cancelled"),
        c => bail!("installer exit code {c:?}"),
    }
}

/// Add the action to REAPER's action list unless it's there. Returns whether it
/// was added.
fn register(kb: &Path) -> Result<bool> {
    let text = match std::fs::read(kb) {
        Ok(b) => String::from_utf8_lossy(&b).into_owned(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => return Err(e).context("reading reaper-kb.ini"),
    };
    let rel = format!("{FOLDER}/{LUA_NAME}");
    let rel_back = format!("{FOLDER}\\{LUA_NAME}");
    if text.lines().any(|l| l.starts_with("SCR ") && (l.contains(&rel) || l.contains(&rel_back))) {
        return Ok(false);
    }
    let nl = if text.contains("\r\n") { "\r\n" } else { "\n" };
    let mut out = text.clone();
    if !out.is_empty() && !out.ends_with('\n') {
        out.push_str(nl);
    }
    out.push_str(&format!("SCR 4 0 {ACTION_ID} \"Custom: {LUA_NAME}\" \"{rel}\"{nl}"));
    std::fs::write(kb, out).context("writing reaper-kb.ini")?;
    Ok(true)
}

fn same_file(a: &Path, b: &Path) -> bool {
    match (a.canonicalize(), b.canonicalize()) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    }
}

#[cfg(windows)]
fn reaper_running() -> bool {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    std::process::Command::new("tasklist")
        .args(["/FI", "IMAGENAME eq reaper.exe", "/NH", "/FO", "CSV"])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).to_lowercase().contains("\"reaper.exe\""))
        .unwrap_or(false)
}

#[cfg(not(windows))]
fn reaper_running() -> bool {
    false
}

const MB_OKCANCEL: u32 = 0x1;
const MB_ICONERROR: u32 = 0x10;
const MB_ICONQUESTION: u32 = 0x20;
const MB_ICONWARNING: u32 = 0x30;
const MB_ICONINFORMATION: u32 = 0x40;
const MB_SETFOREGROUND: u32 = 0x1_0000;
const IDOK: i32 = 1;

fn message(text: &str, icon: u32) -> i32 {
    message_box(text, icon)
}

fn ask(text: &str, icon: u32) -> i32 {
    message_box(text, icon | MB_OKCANCEL)
}

#[cfg(windows)]
fn message_box(text: &str, flags: u32) -> i32 {
    #[link(name = "user32")]
    unsafe extern "system" {
        fn MessageBoxW(hwnd: *mut core::ffi::c_void, text: *const u16, caption: *const u16, flags: u32) -> i32;
    }
    let wide = |s: &str| s.encode_utf16().chain(Some(0)).collect::<Vec<u16>>();
    let (t, c) = (wide(text), wide("Script Regions"));
    // SAFETY: both strings are NUL-terminated UTF-16 that outlive the call.
    unsafe { MessageBoxW(core::ptr::null_mut(), t.as_ptr(), c.as_ptr(), flags | MB_SETFOREGROUND) }
}

#[cfg(not(windows))]
fn message_box(text: &str, _flags: u32) -> i32 {
    eprintln!("{text}");
    IDOK
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registers_once_and_keeps_the_file() {
        let dir = std::env::temp_dir().join(format!("script-regions-kb-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let kb = dir.join("reaper-kb.ini");
        std::fs::write(&kb, "KEY 1 65 40001 0\r\nSCR 4 0 RSabc \"Custom: other.lua\" other.lua\r\n").unwrap();
        assert!(register(&kb).unwrap());
        assert!(!register(&kb).unwrap());
        let text = std::fs::read_to_string(&kb).unwrap();
        assert!(text.starts_with("KEY 1 65 40001 0\r\nSCR 4 0 RSabc"));
        assert_eq!(text.matches("Script Regions/Script Regions.lua").count(), 1);
        assert!(text.ends_with("\"Script Regions/Script Regions.lua\"\r\n"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
