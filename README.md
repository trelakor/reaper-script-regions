# Script Regions

A REAPER action that reads a screenplay, listens to every recording the
project's items use, and makes a region for each place a line is spoken:
`Bartender: What can I get for you?`, coloured by character.

## Download

**[Install-Script-Regions.exe](https://github.com/trelakor/reaper-script-regions/releases/latest/download/Install-Script-Regions.exe)**
(Windows, REAPER 6 or newer). All versions are on the
[releases page](https://github.com/trelakor/reaper-script-regions/releases).

## Install

Double-click `Install-Script-Regions.exe`, close REAPER when
it asks, and the action shows up in REAPER's action list as "Script Regions".
It puts `Script Regions.lua` and `script-regions.exe` in
`%APPDATA%\REAPER\Scripts\Script Regions`, adds the action to
`reaper-kb.ini`, and offers to install the Microsoft Visual C++ runtime if
the PC doesn't have it (the Whisper engine needs it). Running it again
updates the files.

The first run downloads the Whisper engine and model (about 600 MB, once).

The exe isn't code-signed, so Windows may say "Windows protected your PC" the
first time: More info > Run anyway.

### Sharing it

```powershell
./package.ps1
```

Builds `dist\Install-Script-Regions.exe`. That one file is all anyone needs.
Attach it to a GitHub release to update the download link above.

### Installing your own build

```powershell
./install.ps1
```

Builds the helper and copies both files to the Scripts folder without
touching the action list, so it works with REAPER open. The first time, add
the action from the installer or with Actions > Show action list > New
action > Load ReaScript.

The helper builds against Outtakes' core (`../outtakes/crates/core`, a
private repo), so the Outtakes checkout has to sit next to this one.

## Use

Run the action, pick the screenplay, then set the options in the window that
opens:

| Option | |
|---|---|
| Timing | Seconds: regions sit on the speech, plus optional padding before and after. Beats: region edges snap outward to the beat, the grid or the bar. |
| Snap to | Beat, Grid (the arrange view's grid, counted from each bar line) or Bar. Beats timing only. |
| Pad before / after | Seconds of room around the speech (Other... takes any value). Seconds timing only. |
| Speech model | Accurate (large-v3-turbo) or Fast (base.en). |
| Items | All items, or only the selected ones. |
| Tracks | Tick the tracks to read; all are on at first, and the choice is kept per project. Tracks selected in REAPER (when the window opens, or selected while it's open) tick just those; a selected folder counts for the tracks in it. |
| Earlier regions | Replace them: removes the regions this action made last time first. Other regions are never touched. |
| Line numbers | On puts the line's number in front of each region name (`12 Bartender: ...`). Off by default. |
| Long lines | Full text (default), or cut to the first 8 words. |
| Spliced lines | A line cut into pieces across items: join the pieces into one region (default), or a region per piece named with the words it plays (`Umbra: What if I went...`, `Umbra: ...and forgot about all of this?`). |
| Overlapping lines | Stack in separate lanes (default): regions that overlap go one above another in their own ruler lanes ("Script Regions 2", "Script Regions 3"...) under the regions lane, instead of on top of each other. Or keep them all in one lane. Needs REAPER 7.62 or newer; older versions put everything in one lane and grey this out. |
| Gate | Type a peak level in dB (like `-45`); leave empty for off. A line whose peaks stay below it is ignored, and the rest are trimmed to where the sound crosses it. Handy for bleed and room noise. It's applied after listening, so changing it doesn't transcribe again. |

The screenplay can be a PDF, Final Draft (.fdx), Fountain, or a text file
written either as a screenplay or as `NAME: line` paragraphs.

REAPER stays usable while it works; a small window shows progress and can
cancel. Transcripts are cached (shared with Outtakes), so a second run on the
same recordings takes seconds.

### How lines are found

- Only the recordings are read, so effects, volume and envelopes don't matter.
- The character speaking comes from the track name when every word of a
  character's name is in it ("Penumbra kid" is PENUMBRAS, "Old Man VO" is OLD
  MAN), unless the words clearly say otherwise. Without a match it's worked
  out from the words, and a recording with several voices (a table read) is
  matched against every line.
- Stems that are mostly silence (one character's track from a multitrack
  session) are transcribed with the silences cut out, since Whisper's word
  times drift by seconds across long silences. Their regions also take in
  all the sound around the words, up to the neighbouring words.
- One-word lines run straight into the next line ("Say... What if") can't be
  told apart from it and get no region of their own.
- An item counts the lines whose words it plays: most of a reading, or a few
  of its words when it's been cut. Pieces of one line in a row (a razor cut,
  a comp from several readings) join up or stay apart as the Spliced lines
  option says. A line read more than once gets a region every time.
- Tracks stacked on top of each other (one mic per actor, recorded together)
  hear each other. A line found on two tracks at once keeps the track where
  it's loudest, and a line much quieter than another line at the same moment
  on another track is taken as bleed and dropped. Regions never run into the
  next line's words.
- Timing follows what REAPER plays. Lossy files (MP3 and the like) start with
  encoder padding that REAPER skips differently from other decoders (77 ms on
  a LAME MP3), so the action measures the offset on a few of the file's items
  and allows for it.

### Following the tempo

With beats timing the regions start and end on the grid. They also move with
later tempo changes only if Project Settings > "Timebase for
items/envelopes/markers" is Beats; scripts can't change that setting, so the
action offers to open Project Settings when it's set to Time.

## Develop

```powershell
cmd /c "start /b /belownormal /wait cargo test --profile quick -j 8"
cmd /c "start /b /belownormal /wait cargo build --profile quick -j 8"
python tests/smoke.py <project.rpp> <screenplay> [--tempo 97]
```

`tests/smoke.py` runs the action in a separate REAPER instance on a copy of a
project, first in seconds and then snapped to bars, and checks the saved
result. For projects exported by Outtakes (items named after their line) it
checks every item got a region for its own line.

The helper (`src/main.rs`) talks to the action through files: a job list in,
a progress file and a result file out, and a cancel flag. See the comments at
the top of each file for the formats.
