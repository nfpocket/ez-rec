import AppKit
import AVFoundation
import SwiftUI

/// Playback position, kept separate from the model so that only the playhead
/// and time label redraw while playing.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var sourceTime: Double = 0
}

enum EditorSelection: Equatable {
    case none
    case range(TimeRange)
    case cut(TimeRange)
    case zoom(UUID)
    case caption(UUID)
    /// An entry of `EditorModel.keyGroups`.
    case keyGroup(Int)
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case cursor, zoom, captions, keys, cleanup
    var id: String { rawValue }
    var label: String {
        switch self {
        case .cursor: return "Cursor"
        case .zoom: return "Zoom"
        case .captions: return "Captions"
        case .keys: return "Keys"
        case .cleanup: return "Pauses"
        }
    }
    var symbol: String {
        switch self {
        case .cursor: return "cursorarrow"
        case .zoom: return "plus.magnifyingglass"
        case .captions: return "captions.bubble"
        case .keys: return "keyboard"
        case .cleanup: return "scissors"
        }
    }
}

enum KeyVisibility { case shown, partlyHidden, hidden }

@MainActor
final class EditorModel: ObservableObject {
    let folder: URL
    let videoURL: URL
    let asset: AVURLAsset
    let cursorRecording: CursorRecording?
    let player = AVPlayer()
    let clock = PlaybackClock()
    let undoManager = UndoManager()

    @Published var project: Project {
        didSet { projectDidChange(from: oldValue) }
    }
    @Published var selection: EditorSelection = .none
    @Published var tab: InspectorTab = .cursor
    @Published private(set) var isPlaying = false
    @Published private(set) var analysis: AudioAnalysis?
    @Published private(set) var analyzing = true
    /// Pauses found by the analyser that aren't cut yet.
    @Published private(set) var pendingSilences: [TimeRange] = []
    @Published var transcriptionStatus: String?
    @Published var transcriptionError: String?
    @Published private(set) var languages: [Transcriber.LanguageOption] = []
    @Published var exportProgress: Double?
    @Published var exportError: String?
    @Published var lastExportURL: URL?
    @Published var timelineZoom: Double = 1
    /// Still of the source used by the fixed-focus zoom picker.
    @Published private(set) var focusFrame: CGImage?
    private var focusFrameZoomID: UUID?

    /// Every recorded key press grouped as the video shows it, hidden ones
    /// included (for the timeline and the Keys tab).
    let keyGroups: [KeyGroup]

    private(set) var map: EditMap
    private var playerMap: EditMap
    private var cursorPath: CursorPath
    private var keyTrack: KeystrokeTrack
    private let previewState: RenderState
    private let previewRenderer: FrameRenderer
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var saveTask: Task<Void, Never>?
    private var pathTask: Task<Void, Never>?
    private var itemGeneration = 0

    var wavURL: URL { folder.appendingPathComponent("audio-16k.wav") }
    var displayPointWidth: Double { cursorRecording?.displayPointWidth ?? Double(project.videoWidth) / 2 }
    var duration: Double { project.duration }

    init(folder: URL) throws {
        self.folder = folder
        let project = try ProjectStore.load(folder: folder)
        self.project = project
        videoURL = folder.appendingPathComponent(ProjectStore.videoFile)
        asset = AVURLAsset(url: videoURL)
        cursorRecording = ProjectStore.loadCursor(folder: folder)
        map = EditMap(duration: project.duration, cuts: project.cuts)
        playerMap = map
        cursorPath = CursorPath(recording: cursorRecording, smoothing: project.cursor.smoothing, duration: project.duration)
        let keys = cursorRecording?.keys ?? []
        keyGroups = KeystrokeTrack(keys: keys).groups
        keyTrack = KeystrokeTrack(keys: keys, hidden: project.hiddenKeys, mode: project.keys.mode)
        previewState = RenderState(RenderSnapshot(project: project, path: cursorPath, map: map,
                                                  displayPointWidth: cursorRecording?.displayPointWidth ?? Double(project.videoWidth) / 2,
                                                  keys: keyTrack))
        previewRenderer = FrameRenderer(state: previewState, highQuality: false)

        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let t = time.seconds
                if t.isFinite { self.clock.sourceTime = self.playerMap.sourceTime(output: t) }
            }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor in self?.isPlaying = playing }
        }

        Task {
            if let d = try? await asset.load(.duration).seconds, d.isFinite, d > 0, abs(d - self.project.duration) > 0.05 {
                self.project.duration = d
            }
            await rebuildPlayerItem()
            await analyzeAudio()
        }
        Task {
            languages = await Transcriber.supportedLanguages()
            if !languages.contains(where: { $0.id == self.project.captionLanguage }),
               let best = await Transcriber.bestMatch(for: self.project.captionLanguage, in: languages) {
                self.project.captionLanguage = best
            }
        }
    }

    func close() {
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation = nil
        saveNow()
    }

    // MARK: - Change handling

    private func projectDidChange(from old: Project) {
        EditorDefaults.remember(changesFrom: old, to: project)
        var rebuildItem = false
        if old.cuts != project.cuts || old.duration != project.duration {
            map = EditMap(duration: project.duration, cuts: project.cuts)
            rebuildItem = true
        }
        if old.cursor.smoothing != project.cursor.smoothing {
            rebuildCursorPath()
        }
        if old.hiddenKeys != project.hiddenKeys || old.keys.mode != project.keys.mode {
            keyTrack = KeystrokeTrack(keys: cursorRecording?.keys ?? [], hidden: project.hiddenKeys, mode: project.keys.mode)
        }
        if old.cuts != project.cuts || old.silence != project.silence {
            updatePendingSilences()
        }
        pushSnapshot()
        if rebuildItem {
            Task { await rebuildPlayerItem() }
        } else {
            refreshPreview()
        }
        scheduleSave()
    }

    private func pushSnapshot() {
        let project = self.project
        let path = cursorPath
        let map = playerMap
        let width = displayPointWidth
        let keys = keyTrack
        previewState.update {
            $0.project = project
            $0.path = path
            $0.map = map
            $0.displayPointWidth = width
            $0.keys = keys
        }
    }

    private func rebuildCursorPath() {
        pathTask?.cancel()
        let recording = cursorRecording
        let smoothing = project.cursor.smoothing
        let duration = project.duration
        pathTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let path = await Task.detached {
                CursorPath(recording: recording, smoothing: smoothing, duration: duration)
            }.value
            guard !Task.isCancelled else { return }
            cursorPath = path
            pushSnapshot()
            refreshPreview()
        }
    }

    private func rebuildPlayerItem() async {
        itemGeneration += 1
        let generation = itemGeneration
        let map = self.map
        let sourceNow = clock.sourceTime
        do {
            let (composition, audioMix) = try await CompositionBuilder.buildTimeline(asset: asset, map: map)
            let previewSize = CompositionBuilder.fittedSize(project.videoSize, maxWidth: 1920, maxHeight: 1200)
            let videoComposition = try await CompositionBuilder.videoComposition(
                for: composition, renderer: previewRenderer, renderSize: previewSize)
            guard generation == itemGeneration else { return }
            let item = AVPlayerItem(asset: composition)
            item.videoComposition = videoComposition
            item.audioMix = audioMix
            let wasPlaying = isPlaying
            playerMap = map
            pushSnapshot()
            player.replaceCurrentItem(with: item)
            let target = map.outputTime(source: sourceNow)
            await player.seek(to: CompositionBuilder.cmTime(target), toleranceBefore: .zero, toleranceAfter: .zero)
            clock.sourceTime = map.sourceTime(output: target)
            if wasPlaying { player.play() }
        } catch {
            NSLog("EZRec: could not build preview: \(error)")
        }
    }

    /// Re-renders the current frame after a style change while paused.
    func refreshPreview() {
        guard !isPlaying, let item = player.currentItem else { return }
        // A same-time seek is ignored by AVPlayer while paused, but assigning a
        // fresh copy of the video composition makes it re-run the compositor.
        item.videoComposition = item.videoComposition?.mutableCopy() as? AVVideoComposition
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    func saveNow() {
        do { try ProjectStore.save(project, folder: folder) } catch { NSLog("EZRec: save failed: \(error)") }
    }

    // MARK: - Undo

    /// Applies an undoable edit.
    func perform(_ name: String, _ change: (inout Project) -> Void) {
        let before = project
        change(&project)
        registerUndo(before: before, name: name)
    }

    /// Registers an undo step for a change that was already applied (e.g. after a drag).
    func registerUndo(before: Project, name: String) {
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                let redo = model.project
                model.project = before
                model.registerUndo(before: redo, name: name)
            }
        }
        undoManager.setActionName(name)
    }

    // MARK: - Playback

    func togglePlay() {
        if isPlaying {
            player.pause()
        } else {
            let out = playerMap.outputTime(source: clock.sourceTime)
            if out >= playerMap.outputDuration - 0.05 {
                seek(source: 0)
            }
            player.play()
        }
    }

    func seek(source s: Double) {
        let s = min(max(0, s), duration)
        let out = playerMap.outputTime(source: s)
        clock.sourceTime = playerMap.sourceTime(output: out)
        player.seek(to: CompositionBuilder.cmTime(out), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func step(_ delta: Double) {
        player.pause()
        seek(source: clock.sourceTime + delta)
    }

    // MARK: - Editing actions

    /// The range new zooms/captions should cover: the selection or a few seconds from the playhead.
    private func targetRange(defaultLength: Double) -> TimeRange {
        if case .range(let r) = selection, r.duration > 0.2 { return r }
        let start = min(clock.sourceTime, max(0, duration - defaultLength))
        return TimeRange(start: start, end: min(duration, start + defaultLength))
    }

    var canCut: Bool {
        if case .range(let r) = selection { return r.duration > 0.05 }
        return false
    }

    func cutSelection() {
        guard case .range(let r) = selection, r.duration > 0.05 else { NSSound.beep(); return }
        let newMap = EditMap(duration: duration, cuts: project.cuts + [r])
        guard newMap.outputDuration > 0.3 else { NSSound.beep(); return }
        perform("Cut") {
            $0.cuts.append(r)
            $0.normalizeCuts()
        }
        selection = .none
        seek(source: r.end)
    }

    func addZoom() {
        let r = targetRange(defaultLength: 3)
        // New zooms reuse the look of the most recent one.
        let last = project.zooms.last
        let defaults = EditorDefaults.current
        let zoom = ZoomSegment(start: r.start, end: r.end, scale: last?.scale ?? defaults.zoomScale,
                               followCursor: last?.followCursor ?? true,
                               followSpeed: last?.followSpeed ?? defaults.zoomFollowSpeed)
        perform("Add Zoom") { $0.zooms.append(zoom) }
        select(.zoom(zoom.id))
    }

    func addCaption() {
        let r = targetRange(defaultLength: 2)
        let caption = Caption(start: r.start, end: r.end, text: "")
        perform("Add Caption") {
            $0.captions.append(caption)
            $0.captions.sort { $0.start < $1.start }
        }
        selection = .caption(caption.id)
        tab = .captions
    }

    func deleteSelection() {
        switch selection {
        case .range:
            cutSelection()
        case .cut(let r):
            restoreCut(r)
        case .zoom(let id):
            perform("Delete Zoom") { $0.zooms.removeAll { $0.id == id } }
            selection = .none
        case .caption(let id):
            perform("Delete Caption") { $0.captions.removeAll { $0.id == id } }
            selection = .none
        case .keyGroup(let id):
            toggleKeys(keyGroups[id])
        case .none:
            NSSound.beep()
        }
    }

    func restoreCut(_ r: TimeRange) {
        perform("Restore Cut") { $0.cuts.removeAll { $0 == r } }
        if selection == .cut(r) { selection = .none }
    }

    func restoreAllCuts() {
        perform("Restore All Cuts") { $0.cuts.removeAll() }
        selection = .none
    }

    func removePauses() {
        let pauses = pendingSilences
        guard !pauses.isEmpty else { return }
        let newMap = EditMap(duration: duration, cuts: project.cuts + pauses)
        guard newMap.outputDuration > 0.3 else { NSSound.beep(); return }
        perform("Remove Pauses") {
            $0.cuts.append(contentsOf: pauses)
            $0.normalizeCuts()
        }
    }

    func cutCaption(_ id: UUID) {
        guard let c = project.captions.first(where: { $0.id == id }) else { return }
        selection = .range(c.range)
        cutSelection()
    }

    /// Updates a segment while dragging (undo is registered when the drag ends).
    func setZoomRange(_ id: UUID, _ range: TimeRange) {
        guard let i = project.zooms.firstIndex(where: { $0.id == id }) else { return }
        project.zooms[i].range = range
    }

    func setCaptionRange(_ id: UUID, _ range: TimeRange) {
        guard let i = project.captions.firstIndex(where: { $0.id == id }) else { return }
        project.captions[i].range = range
    }

    /// Bindings that look items up by id, so deleting one never leaves a stale index behind.
    func zoomBinding(_ id: UUID) -> Binding<ZoomSegment>? {
        guard let current = project.zooms.first(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { self.project.zooms.first { $0.id == id } ?? current },
            set: { new in
                if let i = self.project.zooms.firstIndex(where: { $0.id == id }) { self.project.zooms[i] = new }
            })
    }

    func captionBinding(_ caption: Caption) -> Binding<Caption> {
        let id = caption.id
        return Binding(
            get: { self.project.captions.first { $0.id == id } ?? caption },
            set: { new in
                if let i = self.project.captions.firstIndex(where: { $0.id == id }) { self.project.captions[i] = new }
            })
    }

    func select(_ newSelection: EditorSelection) {
        selection = newSelection
        switch newSelection {
        case .zoom(let id): tab = .zoom; ensureFocusFrame(for: id)
        case .caption: tab = .captions
        case .cut: tab = .cleanup
        case .keyGroup: tab = .keys
        default: break
        }
    }

    // MARK: - Keystrokes

    func visibility(of group: KeyGroup) -> KeyVisibility {
        let hidden = group.keyTimes.filter { t in project.hiddenKeys.contains { $0.contains(t) } }.count
        return hidden == 0 ? .shown : hidden == group.keyTimes.count ? .hidden : .partlyHidden
    }

    /// Hides a group's keystrokes, or shows them again if they are all hidden.
    func toggleKeys(_ group: KeyGroup) {
        if visibility(of: group) == .hidden {
            perform("Show Keystrokes") { $0.hiddenKeys = TimeRange.subtracting(group.range, from: $0.hiddenKeys) }
        } else {
            hideKeys(in: group.range)
        }
    }

    func hideKeys(in range: TimeRange) {
        let duration = self.duration
        perform("Hide Keystrokes") { $0.hiddenKeys = TimeRange.merged($0.hiddenKeys + [range], within: duration) }
    }

    func showAllKeys() {
        perform("Show All Keystrokes") { $0.hiddenKeys = [] }
    }

    /// K: hides the keystrokes in the selected range, or toggles the selected entry.
    func toggleKeysForSelection() {
        switch selection {
        case .range(let r) where keyGroups.contains(where: { g in g.keyTimes.contains { r.contains($0) } }):
            hideKeys(in: r)
        case .keyGroup(let id):
            toggleKeys(keyGroups[id])
        default:
            NSSound.beep()
        }
    }

    /// Whether the K button would show (rather than hide) keystrokes right now.
    var selectionKeysHidden: Bool {
        if case .keyGroup(let id) = selection { return visibility(of: keyGroups[id]) == .hidden }
        return false
    }

    // MARK: - Audio analysis / pauses

    private func analyzeAudio() async {
        analyzing = true
        do {
            analysis = try await AudioAnalyzer.analyze(asset: asset, writeWAVTo: wavURL)
        } catch {
            NSLog("EZRec: audio analysis failed: \(error)")
        }
        analyzing = false
        updatePendingSilences()
    }

    var effectiveThreshold: Double {
        project.silence.thresholdDB ?? analysis?.autoThresholdDB ?? -45
    }

    private func updatePendingSilences() {
        guard let analysis else { pendingSilences = []; return }
        let silences = AudioAnalyzer.silences(in: analysis, thresholdDB: effectiveThreshold,
                                              minDuration: project.silence.minDuration,
                                              padding: project.silence.padding, duration: duration)
        // Only the parts that aren't already cut.
        let cuts = TimeRange.merged(project.cuts, within: duration)
        var pending: [TimeRange] = []
        for s in silences {
            var pieces = [s]
            for c in cuts {
                pieces = pieces.flatMap { p -> [TimeRange] in
                    if c.end <= p.start || c.start >= p.end { return [p] }
                    var out: [TimeRange] = []
                    if c.start > p.start { out.append(TimeRange(start: p.start, end: c.start)) }
                    if c.end < p.end { out.append(TimeRange(start: c.end, end: p.end)) }
                    return out
                }
            }
            pending.append(contentsOf: pieces.filter { $0.duration > 0.1 })
        }
        pendingSilences = pending
    }

    // MARK: - Captions

    func generateCaptions() {
        guard transcriptionStatus == nil else { return }
        transcriptionError = nil
        transcriptionStatus = "Preparing audio…"
        let localeID = project.captionLanguage
        Task {
            do {
                if !FileManager.default.fileExists(atPath: wavURL.path) {
                    _ = try await AudioAnalyzer.analyze(asset: asset, writeWAVTo: wavURL)
                }
                let words = try await Transcriber.transcribe(wavURL: wavURL, localeID: localeID) { status in
                    Task { @MainActor in self.transcriptionStatus = status }
                }
                let captions = Transcriber.captions(from: words)
                if captions.isEmpty {
                    transcriptionError = "No speech was recognised. Check the language setting."
                } else {
                    perform("Generate Captions") {
                        $0.captions = captions
                        $0.captionStyle.enabled = true
                    }
                }
            } catch {
                transcriptionError = error.localizedDescription
            }
            transcriptionStatus = nil
        }
    }

    // MARK: - Frames for the zoom focus picker

    func ensureFocusFrame(for zoomID: UUID) {
        guard focusFrameZoomID != zoomID, let zoom = project.zooms.first(where: { $0.id == zoomID }) else { return }
        focusFrameZoomID = zoomID
        focusFrame = nil
        Task {
            let image = await sourceFrame(at: (zoom.start + zoom.end) / 2)
            if focusFrameZoomID == zoomID { focusFrame = image }
        }
    }

    func sourceFrame(at s: Double) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        return try? await generator.image(at: CompositionBuilder.cmTime(s)).image
    }

    // MARK: - Export

    func export(resolution: ExportResolution, saveSRT: Bool, to url: URL) {
        guard exportProgress == nil else { return }
        exportProgress = 0
        exportError = nil
        lastExportURL = nil
        player.pause()
        let snapshot = RenderSnapshot(project: project, path: cursorPath, map: map, displayPointWidth: displayPointWidth,
                                      keys: keyTrack)
        let videoURL = self.videoURL
        Task {
            do {
                try await Exporter.export(videoURL: videoURL, snapshot: snapshot, resolution: resolution, to: url) { p in
                    Task { @MainActor in
                        if self.exportProgress != nil { self.exportProgress = p }
                    }
                }
                if saveSRT, !snapshot.project.captions.isEmpty {
                    let srt = Exporter.srt(captions: snapshot.project.captions, map: snapshot.map)
                    try srt.write(to: url.deletingPathExtension().appendingPathExtension("srt"), atomically: true, encoding: .utf8)
                }
                lastExportURL = url
            } catch {
                exportError = error.localizedDescription
            }
            exportProgress = nil
        }
    }
}
