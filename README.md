# EZRec

A screen recorder for feature demos that lives in the macOS menu bar. It hides your cursor while you record and draws a bigger, smoothed one in its place, then opens an editor where you cut pauses and stumbles, zoom in, add captions and export an MP4.

<p>
  <img src="screenshots/editor.png" width="800" alt="The editor with a zoomed-in frame, a caption and the timeline with cuts">
</p>
<p>
  <img src="screenshots/toolbar.png" width="658" alt="The record toolbar: Whole Screen, Window, Area, microphone, timer, keystrokes and Record">
</p>

## Install

Needs macOS 26 and Xcode (Swift 6.2).

```sh
./build.sh --install
```

This builds the app, copies it to `/Applications` and starts it. Without `--install` it only builds `build/EZRec.app`. On first use macOS asks for Screen Recording (reopen EZRec after granting it) and Microphone access.

## Recording

Click the menu bar icon and choose **Record…**. A toolbar lets you record the **Whole Screen**, a single app's **Window** (other apps and notifications are hidden), or an **Area** you drag out and adjust. Hold ⇧ while dragging for 16:9. The toolbar also switches the microphone, the 3-second countdown and **Keys**, which records your keystrokes so the video can show them. Keys is on by default; the first time you record, EZRec asks for the Input Monitoring permission (once), and after allowing it you quit and reopen EZRec. While recording, the menu bar icon shows the time; click it to stop and the editor opens.

Turn on **Open at Login** in the menu so EZRec is always there.

## Editing

| Key | |
| --- | --- |
| Space | Play / pause |
| Drag on the waveform | Select a range |
| ⌫ | Cut the selection, or restore a selected cut |
| Z | Zoom into the selection |
| C | Add a caption for the selection |
| K | Hide the keystrokes in the selection (or show a hidden entry again) |
| ← → | Step a frame (⇧ for a second) |
| ⌘Z | Undo |
| ⌘E | Export |

The **Pauses** tab finds silences and removes them in one go. **Captions** transcribes your voice on the Mac and turns it into editable captions; each caption has a ✂︎ to cut a stumble. **Cursor** sets the pointer's shape, colour, size and smoothing, click ripples and the scroll indicator (a badge beside the pointer that shows which way you scroll), and **Zoom** sets zoom level and how closely it follows the pointer. The inspector on the right can be made wider by dragging its edge. **Keys** shows your keystrokes at the bottom or top of the video — all keys or shortcuts only — and lists every entry with an eye to hide it; for a password, drag across that part of the waveform and press K. Password fields that use macOS Secure Input never pass their keystrokes on, so those aren't recorded at all. New recordings start with the settings you used last.

Export burns in the cursor, zooms and captions, at Original, 1080p or 720p, and can also save an `.srt` file.

## Data

Each recording is a folder in `~/Movies/EZRec`. It holds the raw video (`recording.mov`, without the cursor), the mouse path, scrolling and keystrokes (`cursor.json`; hidden keystrokes stay in this file, they're only left out of the video) and your edits (`project.json`). Edits never change the original video.

## Development

```sh
swift build
.build/debug/EZRec --selftest /tmp/ezrec-test
.build/debug/EZRec --snapshot-ui /tmp/ezrec-test/project --out /tmp/ezrec-ui
```

`--selftest` builds a fake recording with spoken audio and checks pause detection, transcription and export. `--snapshot-ui` renders the editor, the record toolbar and the selection overlay to PNGs.
