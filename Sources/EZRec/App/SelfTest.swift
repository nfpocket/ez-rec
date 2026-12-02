import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

/// Headless end-to-end checks of the editing pipeline (no screen capture
/// needed): builds a synthetic recording with real speech, then runs pause
/// detection, transcription, rendering and export, and writes stills to look at.
enum SelfTest {
    static func log(_ s: String) { print("[selftest] " + s); fflush(stdout) }

    static func run(directory: URL) async -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let folder = directory.appendingPathComponent("project", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            // 1. Audio: two spoken sentences separated by a long pause.
            let phrases = ["Hi! In this video I will show you the new export button.",
                           "Just click it, pick a format, and you are done."]
            var speech: [[Float]] = []
            for (i, phrase) in phrases.enumerated() {
                let url = directory.appendingPathComponent("say\(i).wav")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                p.arguments = ["-o", url.path, "--file-format=WAVE", "--data-format=LEF32@48000", phrase]
                try p.run(); p.waitUntilExit()
                speech.append(try readMono(url))
            }
            let sr = 48000.0
            var audio = [Float](repeating: 0, count: Int(0.8 * sr))
            audio += speech[0]
            let pauseStart = Double(audio.count) / sr
            audio += [Float](repeating: 0, count: Int(2.6 * sr))
            let pauseEnd = Double(audio.count) / sr
            audio += speech[1]
            audio += [Float](repeating: 0, count: Int(1.2 * sr))
            // A little room tone so it isn't digital silence
            for i in audio.indices { audio[i] += Float.random(in: -0.0006...0.0006) }
            let duration = Double(audio.count) / sr
            let audioURL = directory.appendingPathComponent("speech.wav")
            try writeMono(audio, sampleRate: sr, to: audioURL)
            log(String(format: "audio: %.2fs, expected pause %.2f–%.2f", duration, pauseStart, pauseEnd))

            // 2. Video: a fake app UI with a progress bar, 1440x900 @ 30 fps.
            let size = CGSize(width: 1440, height: 900)
            let videoOnly = directory.appendingPathComponent("video-only.mov")
            try await writeSyntheticVideo(to: videoOnly, size: size, duration: duration)

            // 3. Mux into the project's recording.mov
            let recordingURL = folder.appendingPathComponent(ProjectStore.videoFile)
            try await mux(video: videoOnly, audio: audioURL, to: recordingURL)
            let recAsset = AVURLAsset(url: recordingURL)
            let recDuration = try await recAsset.load(.duration).seconds
            log(String(format: "recording.mov: %.2fs", recDuration))

            // 4. Cursor path with jitter and two clicks.
            let cursor = syntheticCursor(duration: duration)
            try ProjectStore.saveCursor(cursor, folder: folder)
            var project = Project(title: "Self Test", createdAt: Date(), duration: recDuration,
                                  videoWidth: Int(size.width), videoHeight: Int(size.height))
            try ProjectStore.save(project, folder: folder)

            // 5. Pause detection
            guard let analysis = try await AudioAnalyzer.analyze(asset: recAsset,
                                                                  writeWAVTo: folder.appendingPathComponent("audio-16k.wav")) else {
                log("FAIL: no audio analysis"); return false
            }
            let silences = AudioAnalyzer.silences(in: analysis, thresholdDB: analysis.autoThresholdDB,
                                                  minDuration: project.silence.minDuration,
                                                  padding: project.silence.padding, duration: recDuration)
            log(String(format: "auto threshold %.1f dB, %d frames", analysis.autoThresholdDB, analysis.levelsDB.count))
            for s in silences { log(String(format: "  pause %.2f–%.2f", s.start, s.end)) }
            let foundMiddle = silences.contains { $0.start < pauseStart + 0.4 && $0.end > pauseEnd - 0.4 }
            log(foundMiddle ? "PASS: middle pause detected" : "FAIL: middle pause not detected")

            // 6. Transcription
            var captions: [Caption] = []
            do {
                let words = try await Transcriber.transcribe(wavURL: folder.appendingPathComponent("audio-16k.wav"),
                                                             localeID: "en-US") { log("status: \($0)") }
                captions = Transcriber.captions(from: words)
                log("transcribed \(words.count) words → \(captions.count) captions")
                for c in captions { log(String(format: "  [%.2f–%.2f] %@", c.start, c.end, c.text)) }
            } catch {
                log("WARN: transcription failed: \(error.localizedDescription)")
            }
            if captions.isEmpty {
                captions = [Caption(start: 1.0, end: 3.5, text: "Fallback caption (transcription unavailable)")]
            }

            // 7. Edits: cut pauses, zoom on the second click, captions
            project.cuts = silences
            project.normalizeCuts()
            project.captions = captions
            let clickT = cursor.clicks[1].t
            project.zooms = [ZoomSegment(start: max(0, clickT - 1.6), end: min(recDuration, clickT + 1.8), scale: 2.2)]
            project.hiddenKeys = [TimeRange(start: 8.95, end: 9.5)]      // the typed "password"
            try ProjectStore.save(project, folder: folder)
            let map = EditMap(duration: recDuration, cuts: project.cuts)
            let keyTrack = KeystrokeTrack(keys: cursor.keys, hidden: project.hiddenKeys, mode: project.keys.mode)
            if !keyChecks(cursor: cursor, track: keyTrack, recDuration: recDuration) { return false }
            do {
                // Faster follow speed → camera stays closer to the pointer.
                let p = CursorPath(recording: cursor, smoothing: project.cursor.smoothing, duration: recDuration)
                var lags: [Double] = []
                for follow in [0.0, 0.4, 1.0] {
                    var total = 0.0, n = 0
                    for t in stride(from: 1.0, to: 6.0, by: 0.02) {
                        let a = p.position(at: t), b = p.camera(at: t, follow: follow)
                        total += hypot(a.x - b.x, a.y - b.y); n += 1
                    }
                    lags.append(total / Double(n))
                }
                log(String(format: "camera distance to pointer: calm %.4f, default %.4f, snappy %.4f", lags[0], lags[1], lags[2]))
                log(lags[0] > lags[1] && lags[1] > lags[2] && lags[2] < 0.01
                    ? "PASS: follow speed tightens camera tracking" : "FAIL: follow speed has no effect")
            }
            log(String(format: "edited length %.2fs (from %.2fs)", map.outputDuration, recDuration))

            // 8. Export
            let path = CursorPath(recording: cursor, smoothing: project.cursor.smoothing, duration: recDuration)
            let snapshot = RenderSnapshot(project: project, path: path, map: map, displayPointWidth: cursor.displayPointWidth,
                                          keys: keyTrack)
            let out = directory.appendingPathComponent("export.mp4")
            let start = Date()
            try await Exporter.export(videoURL: recordingURL, snapshot: snapshot, resolution: .original, to: out) { _ in }
            let exported = AVURLAsset(url: out)
            let exportedDuration = try await exported.load(.duration).seconds
            let vtrack = try await exported.loadTracks(withMediaType: .video).first
            let natural = try await vtrack?.load(.naturalSize) ?? .zero
            log(String(format: "export: %.2fs (expected %.2fs), %dx%d, took %.1fs", exportedDuration, map.outputDuration,
                       Int(natural.width), Int(natural.height), Date().timeIntervalSince(start)))
            let durationOK = abs(exportedDuration - map.outputDuration) < 0.15
            log(durationOK ? "PASS: export duration matches edits" : "FAIL: export duration mismatch")
            let small = directory.appendingPathComponent("export-720p.mp4")
            try await Exporter.export(videoURL: recordingURL, snapshot: snapshot, resolution: .p720, to: small) { _ in }
            let smallSize = try await AVURLAsset(url: small).loadTracks(withMediaType: .video).first?.load(.naturalSize) ?? .zero
            let sizeOK = Int(smallSize.width) == 1280 && Int(smallSize.height) == 800
            log(sizeOK ? "PASS: 720p export is 1280x800" : "FAIL: 720p export is \(smallSize)")
            let srt = Exporter.srt(captions: project.captions, map: map)
            try srt.write(to: directory.appendingPathComponent("export.srt"), atomically: true, encoding: .utf8)

            // 9. Stills from the exported video
            let generator = AVAssetImageGenerator(asset: exported)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let stills: [(String, Double)] = [
                ("click1", map.outputTime(source: cursor.clicks[0].t + 0.08)),
                ("zoom-in", map.outputTime(source: clickT - 1.2)),
                ("zoom", map.outputTime(source: clickT + 0.1)),
                ("caption", map.outputTime(source: (captions.first?.start ?? 1) + 0.5)),
                ("scroll", map.outputTime(source: 2.75)),
                ("keys-typing", map.outputTime(source: 7.62)),
                ("keys-shortcut", map.outputTime(source: 8.7)),
                ("keys-hidden", map.outputTime(source: 9.4)),
                ("end", map.outputDuration - 0.05),
            ]
            for (name, t) in stills {
                let img = try await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
                try writePNG(img, to: directory.appendingPathComponent("still-\(name).png"))
            }

            // 10. Does a seek while paused re-run the compositor? (used for live style updates)
            let rerender = await previewRerenderCheck(asset: recAsset, snapshot: snapshot)
            log(rerender ? "PASS: paused seek re-renders preview" : "WARN: paused seek did not re-render preview")

            log("artifacts in \(directory.path)")
            return foundMiddle && durationOK && sizeOK
        } catch {
            log("FAIL: \(error)")
            return false
        }
    }

    /// Scroll badge, keystroke grouping and hiding, and opening files from older versions.
    private static func keyChecks(cursor: CursorRecording, track: KeystrokeTrack, recDuration: Double) -> Bool {
        var ok = true
        func check(_ pass: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            log((pass ? "PASS: " : "FAIL: ") + name + (pass ? "" : " — " + detail()))
            ok = ok && pass
        }
        let path = CursorPath(recording: cursor, smoothing: 0.5, duration: recDuration)
        let during = path.scroll(at: 2.75)
        check(during?.direction == .down && (during?.strength ?? 0) > 0.9, "scroll badge points down while scrolling down",
              "\(String(describing: during))")
        check(path.scroll(at: 1.5) == nil && path.scroll(at: 4.0) == nil, "no scroll badge before or well after scrolling")

        let typing = track.label(at: 7.62)?.label
        check(typing == .text("Hell"), "typing shows the text typed so far", "\(String(describing: typing))")
        let corrected = track.label(at: 8.0)?.label
        check(corrected == .text("Hello"), "⌫ removes the last typed character", "\(String(describing: corrected))")
        let shortcut = track.label(at: 8.7)?.label
        check(shortcut == .combo(["⌘", "S"], count: 2), "repeated shortcut is counted", "\(String(describing: shortcut))")
        let leaked = stride(from: 8.9, through: 11, by: 0.05).contains { t in
            if case .text(let s)? = track.label(at: t)?.label { return s.contains("hunter") }
            return false
        }
        check(!leaked, "hidden keystrokes never show")
        let unfiltered = KeystrokeTrack(keys: cursor.keys)
        check(unfiltered.groups.contains { $0.label == .text("hunter2") }, "without hiding, the same keys do show")
        let shortcutsOnly = KeystrokeTrack(keys: cursor.keys, mode: .shortcuts)
        check(shortcutsOnly.groups.allSatisfy { if case .combo = $0.label { return true } else { return false } }
              && shortcutsOnly.groups.count == 1, "shortcuts-only leaves out typing and plain keys",
              shortcutsOnly.groups.map(\.label.plain).joined(separator: ", "))

        // Projects and cursor files written before these settings existed still open.
        do {
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
                Project(title: "Old", createdAt: Date(), duration: 3, videoWidth: 10, videoHeight: 10))) as! [String: Any]
            json["keys"] = nil
            json["hiddenKeys"] = nil
            var style = json["cursor"] as! [String: Any]
            style["scrollEffect"] = nil
            json["cursor"] = style
            let old = try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: json))
            check(old.keys == KeystrokeStyle() && old.cursor.scrollEffect && old.hiddenKeys.isEmpty, "older project files still open")
            var cursorJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cursor)) as! [String: Any]
            cursorJSON["scrolls"] = nil
            cursorJSON["keys"] = nil
            let oldCursor = try JSONDecoder().decode(CursorRecording.self, from: JSONSerialization.data(withJSONObject: cursorJSON))
            check(oldCursor.keys.isEmpty && oldCursor.clicks.count == cursor.clicks.count, "older cursor files still open")
        } catch {
            check(false, "older files still open", "\(error)")
        }
        return ok
    }

    // MARK: UI snapshot (renders windows off-screen to PNG for a layout check)

    @MainActor
    static func snapshotUI(folder: URL, outDir: URL) async -> Bool {
        NSApplication.shared.setActivationPolicy(.accessory)
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let model = try EditorModel(folder: folder)
            try await Task.sleep(for: .seconds(2.5))      // let audio analysis + preview finish

            // Cursor settings: saved with the recording and remembered for new ones.
            let realDefaults = EditorDefaults.current
            defer { EditorDefaults.current = realDefaults }
            model.project.cursor.color = RGBA.presets[3]
            model.project.cursor.size = 2.6
            model.project.cursor.smoothing = 0.9
            model.project.cursor.shape = .ring
            model.saveNow()
            let reloaded = try ProjectStore.load(folder: folder)
            log(reloaded.cursor == model.project.cursor ? "PASS: cursor style is saved with the recording"
                                                        : "FAIL: cursor style not saved")
            var fresh = Project(title: "New", createdAt: Date(), duration: 1, videoWidth: 10, videoHeight: 10)
            EditorDefaults.current.apply(to: &fresh)
            log(fresh.cursor == model.project.cursor ? "PASS: new recordings start with the last-used cursor style"
                                                     : "FAIL: cursor style not carried over to new recordings")
            model.project.cursor = CursorStyle()
            if let g = model.keyGroups.first(where: { model.visibility(of: $0) == .shown }) {
                let before = model.project.hiddenKeys
                model.toggleKeys(g)
                let hidden = model.visibility(of: g) == .hidden
                model.toggleKeys(g)
                log(hidden && model.visibility(of: g) == .shown && model.project.hiddenKeys == before
                    ? "PASS: an entry's keystrokes can be hidden and shown again" : "FAIL: hiding/showing an entry")
            }
            let frame = await model.sourceFrame(at: 2)
            log("source frame for focus picker: \(frame.map { "\($0.width)x\($0.height)" } ?? "nil"), language: \(model.project.captionLanguage)")

            var shots: [(String, () -> Void)] = [
                ("editor-cursor", { model.tab = .cursor; model.selection = .range(TimeRange(start: 7.0, end: 7.8)) }),
                ("editor-pauses", { model.tab = .cleanup; model.selection = .none }),
                ("editor-keys", {
                    model.tab = .keys
                    model.select(.keyGroup(min(1, max(0, model.keyGroups.count - 1))))
                    model.seek(source: 8.7)
                }),
                ("editor-captions", {
                    model.tab = .captions
                    let caption = model.project.captions.count > 1 ? model.project.captions[1] : model.project.captions.first
                    model.selection = .caption(caption?.id ?? UUID())
                    model.seek(source: 3.6)
                }),
            ]
            if let z = model.project.zooms.first {
                shots.append(("editor-zoom-follow", {
                    model.project.zooms[0].followCursor = true
                    model.select(.zoom(z.id))
                }))
                shots.append(("editor-zoom", {
                    model.project.zooms[0].followCursor = false
                    model.select(.zoom(z.id))
                }))
            }
            for (name, setup) in shots {
                setup()
                try await Task.sleep(for: .seconds(0.8))
                try snapshot(EditorView(model: model), size: CGSize(width: 1280, height: 820),
                             to: outDir.appendingPathComponent("\(name).png"))
            }
            // Smallest window with a wide inspector: tabs and transport buttons must still fit.
            let savedWidth = UserDefaults.standard.object(forKey: "inspectorWidth")
            UserDefaults.standard.set(520.0, forKey: "inspectorWidth")
            model.tab = .keys
            try snapshot(EditorView(model: model), size: CGSize(width: 1000, height: 680),
                         to: outDir.appendingPathComponent("editor-narrow.png"))
            UserDefaults.standard.set(290.0, forKey: "inspectorWidth")
            try snapshot(EditorView(model: model), size: CGSize(width: 1000, height: 680),
                         to: outDir.appendingPathComponent("editor-narrow-inspector.png"))
            UserDefaults.standard.set(savedWidth, forKey: "inspectorWidth")
            let pending = EditorWindowController()
            let wasEmpty = pending.model == nil && pending.window?.title == "Saving recording…"
            try pending.load(folder: folder)
            log(wasEmpty && pending.model != nil && pending.window?.title == model.project.title
                ? "PASS: placeholder editor window loads the recording in place" : "FAIL: placeholder editor swap")
            pending.model?.close()
            try regionTests(outDir: outDir)
            let recorder = Recorder()
            do {
                // Menu bar item: build its menu and render the button icons.
                let status = StatusItemController(recorder: recorder)
                let menu = NSMenu()
                status.menuNeedsUpdate(menu)
                log("status menu: " + menu.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.state == .on ? " ✓" : "") }.joined(separator: " | "))
                status.debugRenderIcons(to: outDir)
                status.remove()
            }
            try snapshot(RecorderView(recorder: recorder) { _ in }, size: CGSize(width: 440, height: 640),
                         to: outDir.appendingPathComponent("recorder.png"))
            try snapshot(RecordingHUDView(recorder: recorder), size: CGSize(width: 248, height: 52),
                         to: outDir.appendingPathComponent("hud.png"))
            model.close()
            log("UI snapshots in \(outDir.path)")
            return true
        } catch {
            log("FAIL: \(error)")
            return false
        }
    }

    @MainActor
    private static func snapshot<V: View>(_ view: V, size: CGSize, to url: URL) throws {
        let window = NSWindow(contentRect: CGRect(x: -20000, y: -20000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
        window.orderOut(nil)
    }

    // MARK: Area / window recording

    @MainActor
    static func regionTests(outDir: URL) throws {
        func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            log((ok ? "PASS: " : "FAIL: ") + name + (ok ? "" : " — " + detail()))
        }
        // Geometry
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let g1 = CaptureTarget(kind: .display, displayID: 1, rect: main).geometry(displayBounds: main, scale: 2)
        check(g1.sourceRect == nil && g1.region == main && g1.outputSize == CGSize(width: 3024, height: 1964),
              "full screen geometry", "\(g1)")
        let second = CGRect(x: 1512, y: -200, width: 2560, height: 1440)
        let area = CGRect(x: 1600, y: 0, width: 800, height: 450)
        let g2 = CaptureTarget(kind: .area, displayID: 2, rect: area).geometry(displayBounds: second, scale: 1)
        check(g2.sourceRect == CGRect(x: 88, y: 200, width: 800, height: 450) && g2.region == area
              && g2.outputSize == CGSize(width: 800, height: 450), "area on a secondary display", "\(g2)")
        let win = CGRect(x: -10, y: 30, width: 600, height: 400)
        let g3 = CaptureTarget(kind: .window(pid: 1, appName: "X"), displayID: 1, rect: win).geometry(displayBounds: main, scale: 2)
        check(g3.sourceRect == CGRect(x: 0, y: 2, width: 618, height: 456) && g3.outputSize == CGSize(width: 1236, height: 912),
              "window padding clipped at the screen edge", "\(g3)")

        // Area picker, driven without showing it
        let picker = RegionPicker(mode: .area, lastArea: nil)
        picker.state.area = nil
        let view = PickerView(picker: picker, displayID: 1, screenCG: main)
        picker.mouseDown(at: CGPoint(x: 100, y: 100), on: view, shift: true)
        picker.mouseDragged(to: CGPoint(x: 900, y: 150), shift: true)
        check(picker.state.area == CGRect(x: 100, y: 100, width: 800, height: 450), "⇧ constrains to 16:9",
              "\(String(describing: picker.state.area))")
        picker.mouseDragged(to: CGPoint(x: 5000, y: 5000), shift: false)
        check(picker.state.area == CGRect(x: 100, y: 100, width: 1412, height: 882), "drag is clamped to its display",
              "\(String(describing: picker.state.area))")
        picker.mouseUp()
        check(picker.result == nil && picker.state.area != nil, "area stays adjustable after the drag (no auto-start)")

        picker.state.area = CGRect(x: 200, y: 200, width: 400, height: 300)
        picker.mouseDown(at: CGPoint(x: 400, y: 350), on: view, shift: false)
        picker.mouseDragged(to: CGPoint(x: 450, y: 370), shift: false)
        picker.mouseUp()
        check(picker.state.area == CGRect(x: 250, y: 220, width: 400, height: 300), "dragging inside moves the area",
              "\(String(describing: picker.state.area))")
        picker.mouseDown(at: CGPoint(x: 650, y: 370), on: view, shift: false)
        picker.mouseDragged(to: CGPoint(x: 700, y: 370), shift: false)
        picker.mouseUp()
        check(picker.state.area == CGRect(x: 250, y: 220, width: 450, height: 300), "dragging an edge resizes",
              "\(String(describing: picker.state.area))")
        picker.mouseDown(at: CGPoint(x: 251, y: 221), on: view, shift: false)
        picker.mouseDragged(to: CGPoint(x: 230, y: 200), shift: false)
        picker.mouseUp()
        check(picker.state.area == CGRect(x: 230, y: 200, width: 470, height: 320), "dragging a corner resizes both ways",
              "\(String(describing: picker.state.area))")
        picker.mouseDown(at: CGPoint(x: 1000, y: 800), on: view, shift: false)
        picker.mouseDragged(to: CGPoint(x: 1004, y: 804), shift: false)
        picker.mouseUp()
        check(picker.state.area == CGRect(x: 230, y: 200, width: 470, height: 320), "a stray click keeps the selection")
        try snapshotView(view, to: outDir.appendingPathComponent("picker-area.png"))
        picker.record()
        check(picker.result?.kind == .area && picker.result?.rect == CGRect(x: 230, y: 200, width: 470, height: 320),
              "Record returns the area", "\(String(describing: picker.result))")

        // Whole screen
        let sp = RegionPicker(mode: .screen, lastArea: nil)
        let sv = PickerView(picker: sp, displayID: 7, screenCG: main)
        sp.state.hoveredDisplay = 7
        try snapshotView(sv, to: outDir.appendingPathComponent("picker-screen.png"))
        sp.mouseDown(at: CGPoint(x: 10, y: 10), on: sv, shift: false)
        check(sp.result?.kind == .display && sp.result?.displayID == 7, "clicking a screen picks it")

        // Toolbar
        let tp = RegionPicker(mode: .area, lastArea: nil)
        try snapshot(CaptureToolbarView(state: tp.state, recorder: Recorder(), setMode: { _ in }, record: {}, cancel: {}),
                     size: CGSize(width: 640, height: 72), to: outDir.appendingPathComponent("toolbar.png"))

        // Window picking with the real window list
        let windows = PickableWindow.onScreen()
        log("on-screen windows: \(windows.count) — " + windows.prefix(4).map { "\($0.appName) \(Int($0.frame.width))×\(Int($0.frame.height))" }.joined(separator: ", "))
        if let w = windows.first {
            let wp = RegionPicker(mode: .window, lastArea: nil)
            wp.state.windows = windows
            wp.state.hovered = w
            let screen = CGDisplayBounds(ScreenSpace.displayID(containing: w.frame))
            let wv = PickerView(picker: wp, displayID: ScreenSpace.displayID(containing: w.frame), screenCG: screen)
            try snapshotView(wv, to: outDir.appendingPathComponent("picker-window.png"))
            wp.mouseDown(at: CGPoint(x: w.frame.midX, y: w.frame.midY), on: wv, shift: false)
            if case .window(let pid, _)? = wp.result?.kind {
                check(pid == w.pid && wp.result?.rect == w.frame, "clicking a window picks its app")
            } else {
                check(false, "clicking a window picks its app", "\(String(describing: wp.result))")
            }
        }
    }

    @MainActor
    private static func snapshotView(_ view: NSView, to url: URL) throws {
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -30000, y: -30000), size: view.frame.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.backgroundColor = NSColor(srgbRed: 0.35, green: 0.45, blue: 0.6, alpha: 1)   // stand-in for the desktop
        window.contentView = view
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(srgbRed: 0.35, green: 0.45, blue: 0.6, alpha: 1).setFill()
        view.bounds.fill()
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: Screen capture smoke test

    @MainActor
    static func recordTest(seconds: Double, directory: URL) async -> Bool {
        guard CGPreflightScreenCaptureAccess() else {
            log("SKIP: no screen recording permission for this process")
            return false
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                log("FAIL: no display"); return false
            }
            let url = directory.appendingPathComponent("capture.mov")
            let setup = try Recorder.makeStream(content: content, target: .display(display.displayID),
                                                microphone: false, videoURL: url)
            let (stream, writer, size) = (setup.stream, setup.writer, setup.size)
            let tracker = CursorTracker(region: setup.region)
            try await stream.startCapture()
            tracker.start()
            try await Task.sleep(for: .seconds(seconds))
            let stop = CMClockGetTime(CMClockGetHostTimeClock())
            tracker.stop()
            try await stream.stopCapture()
            let result = try await writer.finish(stopHostTime: stop)
            let cursor = tracker.makeRecording(firstFrameHostTime: result.firstFrameHostTime)
            let asset = AVURLAsset(url: url)
            let d = try await asset.load(.duration).seconds
            log(String(format: "captured %d frames at %dx%d, file %.2fs (writer says %.2fs), %d cursor samples",
                       writer.frameCount, Int(size.width), Int(size.height), d, result.duration, cursor.samples.count))
            return writer.frameCount > 0 && abs(d - seconds) < 0.5
        } catch {
            log("FAIL: \(error)")
            return false
        }
    }

    // MARK: Helpers

    private static func readMono(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    private static func writeMono(_ samples: [Float], sampleRate: Double, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }

    private static func writeSyntheticVideo(to url: URL, size: CGSize, duration: Double) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let fps = 30
        let frames = Int(duration * Double(fps))
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pixelBuffer = pb else { continue }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixelBuffer), width: Int(size.width), height: Int(size.height),
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            drawFakeUI(ctx, size: size, t: Double(i) / Double(fps), duration: duration)
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? EZRecError.message("synthetic video failed") }
    }

    private static func drawFakeUI(_ ctx: CGContext, size: CGSize, t: Double, duration: Double) {
        let W = size.width, H = size.height
        // CG is y-up; draw with a flipped mental model by using H - y.
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.setFillColor(CGColor(srgbRed: 0.88, green: 0.89, blue: 0.92, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 260, height: H))                       // sidebar
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: H - 60, width: W, height: 60))                   // header
        for i in 0..<8 {
            ctx.setFillColor(CGColor(srgbRed: 0.7, green: 0.72, blue: 0.78, alpha: 1))
            ctx.fill(CGRect(x: 24, y: H - 120 - Double(i) * 44, width: 180, height: 14))
        }
        // Cards
        for r in 0..<2 {
            for c in 0..<3 {
                let rect = CGRect(x: 300 + Double(c) * 370, y: H - 380 - Double(r) * 300, width: 340, height: 260)
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 14, cornerHeight: 14, transform: nil))
                ctx.fillPath()
                ctx.setFillColor(CGColor(srgbRed: 0.8, green: 0.82, blue: 0.86, alpha: 1))
                ctx.fill(CGRect(x: rect.minX + 20, y: rect.maxY - 40, width: 200, height: 14))
                ctx.fill(CGRect(x: rect.minX + 20, y: rect.maxY - 66, width: 260, height: 10))
            }
        }
        // "Export" button (target of the second click)
        let button = CGRect(x: W * 0.75 - 80, y: H * 0.75 - 22, width: 160, height: 44)
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.45, blue: 0.95, alpha: 1))
        ctx.addPath(CGPath(roundedRect: button, cornerWidth: 10, cornerHeight: 10, transform: nil))
        ctx.fillPath()
        // Progress bar showing time
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.7, blue: 0.4, alpha: 1))
        ctx.fill(CGRect(x: 0, y: H - 64, width: W * t / duration, height: 4))
    }

    private static func mux(video: URL, audio: URL, to out: URL) async throws {
        let comp = AVMutableComposition()
        let v = AVURLAsset(url: video), a = AVURLAsset(url: audio)
        let vt = try await v.loadTracks(withMediaType: .video)[0]
        let at = try await a.loadTracks(withMediaType: .audio)[0]
        let vr = try await vt.load(.timeRange), ar = try await at.load(.timeRange)
        try comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
            .insertTimeRange(vr, of: vt, at: .zero)
        try comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            .insertTimeRange(CMTimeRange(start: .zero, duration: min(ar.duration, vr.duration)), of: at, at: .zero)
        let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality)!
        try? FileManager.default.removeItem(at: out)
        try await session.export(to: out, as: .mov)
    }

    private static func syntheticCursor(duration: Double) -> CursorRecording {
        // (time, x, y) waypoints, normalised top-left coordinates
        let waypoints: [(Double, Double, Double)] = [
            (0.0, 0.50, 0.50), (0.6, 0.50, 0.50), (1.6, 0.09, 0.24), (2.2, 0.09, 0.24),
            (3.1, 0.75, 0.25), (3.9, 0.75, 0.25), (6.6, 0.40, 0.70),
            (duration, 0.42, 0.72),
        ]
        var samples: [CursorRecording.Sample] = []
        var t = 0.0
        while t <= duration {
            var k = 0
            while k + 1 < waypoints.count && waypoints[k + 1].0 < t { k += 1 }
            let a = waypoints[k], b = waypoints[min(k + 1, waypoints.count - 1)]
            let f = b.0 > a.0 ? min(max((t - a.0) / (b.0 - a.0), 0), 1) : 1
            let e = f * f * (3 - 2 * f)
            let jitter = 0.0025
            samples.append(.init(t: t, x: a.1 + (b.1 - a.1) * e + Double.random(in: -jitter...jitter),
                                 y: a.2 + (b.2 - a.2) * e + Double.random(in: -jitter...jitter)))
            t += 1.0 / 120
        }
        let clicks = [CursorRecording.Click(t: 1.9, x: 0.09, y: 0.24),
                      CursorRecording.Click(t: 3.5, x: 0.75, y: 0.25)]
        // Scrolling down between the clicks.
        let scrolls = stride(from: 2.4, through: 3.0, by: 1.0 / 60).map { CursorRecording.Scroll(t: $0, dx: 0, dy: -4) }
        // "Hellp⌫o", ⌘S twice, then a "password" that gets hidden.
        func key(_ t: Double, _ c: String, code: Int = 0, mods: KeyMods = []) -> CursorRecording.Key {
            .init(t: t, code: code, mods: mods.rawValue, chars: c, base: c.lowercased())
        }
        var keys = [key(7.2, "H", mods: .shift), key(7.32, "e"), key(7.44, "l"), key(7.56, "l"), key(7.68, "p"),
                    key(7.8, "\u{7F}", code: 51), key(7.92, "o"),
                    key(8.3, "s", code: 1, mods: .command), key(8.6, "s", code: 1, mods: .command)]
        for (i, c) in "hunter2".enumerated() { keys.append(key(9.0 + Double(i) * 0.06, String(c))) }
        keys.append(key(9.5, "\r", code: 36))
        return CursorRecording(displayPointWidth: 720, displayPointHeight: 450, samples: samples, clicks: clicks,
                               scrolls: scrolls, keys: keys)
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func increment() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    @MainActor
    private static func previewRerenderCheck(asset: AVAsset, snapshot: RenderSnapshot) async -> Bool {
        do {
            let (comp, _) = try await CompositionBuilder.buildTimeline(asset: asset, map: snapshot.map)
            let counter = Counter()
            let renderer = FrameRenderer(state: RenderState(snapshot), highQuality: false)
            let vc = try await AVMutableVideoComposition.videoComposition(with: comp) { request in
                counter.increment()
                let image = renderer.render(source: request.sourceImage, outputTime: request.compositionTime.seconds,
                                            outputSize: CGSize(width: 720, height: 450))
                request.finish(with: image, context: renderer.ciContext)
            }
            vc.renderSize = CGSize(width: 720, height: 450)
            vc.frameDuration = CMTime(value: 1, timescale: 60)
            let item = AVPlayerItem(asset: comp)
            item.videoComposition = vc
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            let player = AVPlayer(playerItem: item)
            let layer = AVPlayerLayer(player: player)
            layer.frame = CGRect(x: 0, y: 0, width: 360, height: 225)
            for _ in 0..<50 where item.status != .readyToPlay { try await Task.sleep(for: .milliseconds(50)) }
            await player.seek(to: CMTime(seconds: 1.0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            try await Task.sleep(for: .milliseconds(400))
            let before = counter.value
            await player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
            try await Task.sleep(for: .milliseconds(400))
            let afterSame = counter.value
            item.videoComposition = item.videoComposition?.mutableCopy() as? AVVideoComposition
            try await Task.sleep(for: .milliseconds(400))
            let afterCopy = counter.value
            log("compositor calls: first seek \(before), same-time re-seek \(afterSame), videoComposition copy \(afterCopy)")
            return afterCopy > afterSame
        } catch {
            log("rerender check error: \(error)")
            return false
        }
    }
}
