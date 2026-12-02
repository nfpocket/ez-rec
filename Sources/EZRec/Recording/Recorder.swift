import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        screens.first { $0.displayID == id }
    }
}

/// Owns the recording session: permissions, countdown, ScreenCaptureKit
/// stream, cursor tracking and the floating stop button.
@MainActor
final class Recorder: ObservableObject {
    struct DisplayOption: Identifiable, Hashable {
        let id: CGDirectDisplayID
        let name: String
        let size: CGSize
    }

    enum Phase: Equatable {
        case idle
        case selecting          // area / window picker is open
        case countdown(Int)
        case recording
        case finishing
    }

    @Published var phase: Phase = .idle
    @Published var displays: [DisplayOption] = []
    @Published var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    @Published var micEnabled: Bool = UserDefaults.standard.object(forKey: "micEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(micEnabled, forKey: "micEnabled") }
    }
    @Published var countdownEnabled: Bool = UserDefaults.standard.object(forKey: "countdownEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(countdownEnabled, forKey: "countdownEnabled") }
    }
    /// Capture key presses so the editor can show them (needs Input Monitoring).
    var keysEnabled: Bool {
        get { KeyCapture.isEnabled }
        set { objectWillChange.send(); KeyCapture.isEnabled = newValue }
    }
    @Published var mode: CaptureMode = CaptureMode(rawValue: UserDefaults.standard.string(forKey: "captureMode") ?? "") ?? .screen {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "captureMode") }
    }
    @Published var errorMessage: String?
    @Published var hasScreenPermission = CGPreflightScreenCaptureAccess()
    @Published var startDate: Date?
    @Published var recents: [ProjectStore.Entry] = []

    /// Called with the project folder once a recording has been saved.
    var onFinished: ((URL) -> Void)?
    /// Called synchronously when Stop is clicked, before the movie is finalised.
    var onStopping: (() -> Void)?
    /// Called right before the countdown starts (hide windows) / when back to idle.
    var onWillStart: (() -> Void)?
    var onIdle: (() -> Void)?

    private var stream: SCStream?
    private var writer: CaptureWriter?
    private var tracker: CursorTracker?
    private var folder: URL?
    private var title = ""
    private var videoSize = CGSize.zero
    private var hud: NSPanel?
    private var countdownWindow: NSWindow?
    private var regionFrame: NSWindow?
    private var target: CaptureTarget?
    /// The app the user was in before touching EZRec — it gets focus back when recording starts.
    private var lastActiveApp: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?

    /// The most recent recorded area, offered again in the area picker.
    private var lastArea: CaptureTarget? {
        get { (UserDefaults.standard.dictionary(forKey: "lastArea")).flatMap(CaptureTarget.init(areaDictionary:)) }
        set { UserDefaults.standard.set(newValue?.dictionary, forKey: "lastArea") }
    }

    init() {
        refreshRecents()
        if let front = NSWorkspace.shared.frontmostApplication, front != .current { lastActiveApp = front }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app != .current else { return }
            MainActor.assumeIsolated { self?.lastActiveApp = app }
        }
    }

    func refreshRecents() {
        recents = ProjectStore.list()
    }

    func refreshDisplays() async {
        hasScreenPermission = CGPreflightScreenCaptureAccess()
        guard hasScreenPermission else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            displays = content.displays.map { d in
                DisplayOption(id: d.displayID,
                              name: NSScreen.screen(for: d.displayID)?.localizedName ?? "Display \(d.displayID)",
                              size: CGSize(width: d.width, height: d.height))
            }
            if !displays.contains(where: { $0.id == selectedDisplayID }) {
                selectedDisplayID = displays.first?.id ?? CGMainDisplayID()
            }
        } catch {
            hasScreenPermission = false
        }
    }

    func requestScreenPermission() {
        if !CGRequestScreenCaptureAccess() {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
        Task { await refreshDisplays() }
    }

    /// Keystrokes are recorded only when switched on and allowed.
    var recordsKeys: Bool { KeyCapture.isActive }
    /// Switched on, but macOS doesn't allow it (yet).
    var keysNeedPermission: Bool { KeyCapture.isEnabled && !KeyCapture.isAllowed }

    /// The toolbar's Keys button: on ⇄ off, or asks for the permission while it's missing.
    func toggleKeys() {
        if recordsKeys { keysEnabled = false; return }
        keysEnabled = true
        if !KeyCapture.isAllowed { askForKeyPermission() }
    }

    func askForKeyPermission() {
        objectWillChange.send()
        KeyCapture.requestAccess()
        errorMessage = "To show your keystrokes in videos, allow EZRec under System Settings › Privacy & Security › Input Monitoring, then quit and reopen EZRec. (Don't want that? Turn off Record keystrokes.)"
        // The picker covers the whole screen and would hide the permission prompt.
        if phase == .selecting { RegionPicker.active?.finish(nil) }
    }

    // MARK: Start

    /// Opens the Whole Screen / Window / Area toolbar, then records what was picked.
    func start() {
        guard phase == .idle else { return }
        errorMessage = nil
        guard CGPreflightScreenCaptureAccess() else {
            hasScreenPermission = false
            errorMessage = "EZRec needs the Screen Recording permission. Enable it in System Settings › Privacy & Security › Screen & System Audio Recording, then restart EZRec."
            requestScreenPermission()
            return
        }
        if keysNeedPermission && !KeyCapture.wasAsked {
            // Ask once, before anything covers the screen (and before it's too
            // late for this recording: the permission needs a relaunch).
            askForKeyPermission()
            onIdle?()
            return
        }
        Task {
            onWillStart?()
            phase = .selecting
            guard let target = await RegionPicker.pick(initialMode: mode, lastArea: lastArea, recorder: self) else {
                phase = .idle                           // cancelled
                onIdle?()
                return
            }
            mode = target.mode                          // the toolbar opens on this choice next time
            if target.kind == .area { lastArea = target }
            if micEnabled {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if !granted {
                    errorMessage = "Microphone access was denied, so this recording has no voice. You can allow it in System Settings › Privacy & Security › Microphone."
                    micEnabled = false
                }
            }
            if case .window(let pid, _) = target.kind {
                focus(NSRunningApplication(processIdentifier: pid))
            } else {
                focus(lastActiveApp)
            }
            self.target = target
            if countdownEnabled {
                for n in [3, 2, 1] {
                    phase = .countdown(n)
                    showCountdown(around: target.rect)
                    try? await Task.sleep(for: .milliseconds(900))
                    if phase == .idle { return }        // cancelled
                }
                closeCountdown()
            }
            do {
                try await beginCapture(target: target)
            } catch {
                closeCountdown()
                errorMessage = "Could not start recording: \(error.localizedDescription)"
                cleanup()
                phase = .idle
                onIdle?()
            }
        }
    }

    /// Cancels the countdown, or the area/window picker.
    func cancelCountdown() {
        if phase == .selecting { RegionPicker.active?.finish(nil); return }
        guard case .countdown = phase else { return }
        phase = .idle
        closeCountdown()
        onIdle?()
    }

    /// Hands keyboard focus back to the app being demoed.
    private func focus(_ app: NSRunningApplication?) {
        guard let app, app != .current, !app.isTerminated else { return }
        app.activate(from: .current, options: [])
    }

    private func beginCapture(target: CaptureTarget) async throws {
        // Put the stop button (and the frame) on screen *before* asking
        // ScreenCaptureKit what there is, so the filter can name them and leave
        // them out. Opened afterwards, the stop button ended up in recordings.
        showHUD(displayID: target.displayID)
        if target.kind != .display {
            showRegionFrame(target.geometry(displayBounds: CGDisplayBounds(target.displayID), scale: 1).region)
        }
        let ownWindows = Set([hud, regionFrame].compactMap { $0 }.map { CGWindowID($0.windowNumber) })
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let (folder, title) = ProjectStore.newProjectFolder()
        let setup = try Self.makeStream(content: content, target: target, microphone: micEnabled,
                                        videoURL: folder.appendingPathComponent(ProjectStore.videoFile),
                                        excluding: ownWindows)
        setup.writer.onStreamError = { [weak self] error in
            self?.handleStreamFailure(error)
        }
        let tracker = CursorTracker(region: setup.region, recordKeys: recordsKeys)

        self.folder = folder
        self.title = title
        self.writer = setup.writer
        self.stream = setup.stream
        self.tracker = tracker
        self.videoSize = setup.size

        try await setup.stream.startCapture()
        tracker.start()
        phase = .recording
        startDate = Date()
    }

    struct StreamSetup {
        let stream: SCStream
        let writer: CaptureWriter
        let size: CGSize
        /// Recorded region in global points (what the cursor is normalised against).
        let region: CGRect
    }

    /// Configures a ScreenCaptureKit stream for `target` that writes into `videoURL`.
    /// EZRec's own windows (and `ownWindows`) are left out of the picture.
    static func makeStream(content: SCShareableContent, target: CaptureTarget, microphone: Bool,
                           videoURL: URL, excluding ownWindows: Set<CGWindowID> = []) throws -> StreamSetup {
        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) ?? content.displays.first else {
            throw EZRecError.message("No display found.")
        }
        let filter: SCContentFilter
        if case .window(let pid, let appName) = target.kind {
            // Only this app's windows (incl. its menus, sheets and popovers); everything else is hidden.
            guard let app = content.applications.first(where: { $0.processID == pid }) else {
                throw EZRecError.message("\(appName) is no longer running.")
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        } else {
            // Leave EZRec's own windows (stop button, frame) out of the recording. They
            // are excluded window by window: excluding the app didn't hide them reliably.
            let pid = ProcessInfo.processInfo.processIdentifier
            let mine = content.windows.filter {
                $0.owningApplication?.processID == pid || ownWindows.contains($0.windowID)
            }
            filter = SCContentFilter(display: display, excludingWindows: mine)
        }
        let geometry = target.geometry(displayBounds: display.frame, scale: Double(filter.pointPixelScale))

        let config = SCStreamConfiguration()
        config.width = Int(geometry.outputSize.width)
        config.height = Int(geometry.outputSize.height)
        if let source = geometry.sourceRect { config.sourceRect = source }
        if case .window = target.kind { config.backgroundColor = CaptureTarget.windowBackground }
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false          // we draw our own, nicer cursor later
        config.queueDepth = 6
        config.capturesAudio = false
        config.captureMicrophone = microphone

        let writer = try CaptureWriter(url: videoURL, width: config.width, height: config.height, withAudio: microphone)
        let stream = SCStream(filter: filter, configuration: config, delegate: writer)
        try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.queue)
        if microphone {
            try stream.addStreamOutput(writer, type: .microphone, sampleHandlerQueue: writer.queue)
        }
        return StreamSetup(stream: stream, writer: writer, size: geometry.outputSize, region: geometry.region)
    }

    // MARK: Stop

    func stop() {
        guard phase == .recording, let writer, let tracker, let folder else { return }
        phase = .finishing
        let stopTime = CMClockGetTime(CMClockGetHostTimeClock())
        tracker.stop()
        closeHUD()
        closeRegionFrame()
        onStopping?()
        let stream = self.stream
        let title = self.title
        let size = self.videoSize
        Task {
            try? await stream?.stopCapture()
            do {
                let result = try await writer.finish(stopHostTime: stopTime)
                let cursor = tracker.makeRecording(firstFrameHostTime: result.firstFrameHostTime)
                try ProjectStore.saveCursor(cursor, folder: folder)
                var project = Project(title: title, createdAt: Date(), duration: result.duration,
                                      videoWidth: Int(size.width), videoHeight: Int(size.height))
                EditorDefaults.current.apply(to: &project)     // your last cursor/caption look
                try ProjectStore.save(project, folder: folder)
                cleanup()
                phase = .idle
                refreshRecents()
                onFinished?(folder)
            } catch {
                errorMessage = error.localizedDescription
                try? FileManager.default.removeItem(at: folder)
                cleanup()
                phase = .idle
                onIdle?()
            }
        }
    }

    func discard() {
        guard phase == .recording else { return }
        phase = .finishing
        tracker?.stop()
        closeHUD()
        closeRegionFrame()
        let stream = self.stream
        let writer = self.writer
        let folder = self.folder
        Task {
            try? await stream?.stopCapture()
            writer?.cancel()
            if let folder { try? FileManager.default.removeItem(at: folder) }
            cleanup()
            phase = .idle
            onIdle?()
        }
    }

    private func handleStreamFailure(_ error: Error) {
        guard phase == .recording else { return }
        errorMessage = "Recording stopped unexpectedly: \(error.localizedDescription)"
        stop()
    }

    private func cleanup() {
        closeHUD()
        closeRegionFrame()
        stream = nil
        writer = nil
        tracker = nil
        folder = nil
        target = nil
        startDate = nil
    }

    // MARK: Floating windows

    private func showCountdown(around regionCG: CGRect) {
        if countdownWindow == nil {
            let region = ScreenSpace.cocoaRect(fromCG: regionCG)
            let size = CGSize(width: 220, height: 220)
            let frame = CGRect(x: region.midX - size.width / 2, y: region.midY - size.height / 2,
                               width: size.width, height: size.height)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .screenSaver
            window.ignoresMouseEvents = true
            window.hasShadow = false
            window.sharingType = .none
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.contentView = NSHostingView(rootView: CountdownView(recorder: self))
            countdownWindow = window
        }
        countdownWindow?.orderFrontRegardless()
    }

    private func closeCountdown() {
        countdownWindow?.orderOut(nil)
        countdownWindow = nil
    }

    private func showHUD(displayID: CGDirectDisplayID) {
        closeHUD()
        let screen = NSScreen.screen(for: displayID) ?? NSScreen.main
        let size = CGSize(width: 248, height: 52)
        let visible = screen?.visibleFrame ?? .zero
        let frame = CGRect(x: visible.midX - size.width / 2, y: visible.minY + 24, width: size.width, height: size.height)
        let panel = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none                  // also keep it out of other apps' captures
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = FirstMouseHostingView(rootView: RecordingHUDView(recorder: self))
        panel.orderFrontRegardless()
        hud = panel
    }

    private func closeHUD() {
        hud?.orderOut(nil)
        hud = nil
    }

    /// A thin red frame around the recorded area/window (not captured itself).
    private func showRegionFrame(_ regionCG: CGRect) {
        closeRegionFrame()
        let inset: CGFloat = -4
        let frame = ScreenSpace.cocoaRect(fromCG: regionCG).insetBy(dx: inset, dy: inset)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.contentView = NSHostingView(rootView:
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(Color.red.opacity(0.85), style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                .allowsHitTesting(false))
        window.orderFrontRegardless()
        regionFrame = window
    }

    private func closeRegionFrame() {
        regionFrame?.orderOut(nil)
        regionFrame = nil
    }
}

/// Lets the stop button react to the very first click even though the panel
/// never becomes key.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
