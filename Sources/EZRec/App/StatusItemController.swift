import AppKit
import Combine
import ServiceManagement

/// "Open at Login" via the system login items.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = enabled ? "Couldn't add EZRec to your login items" : "Couldn't remove EZRec from your login items"
            alert.runModal()
        }
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

/// The menu bar icon. Idle: click opens a menu to start recording, open past
/// recordings, etc. While recording: shows the elapsed time and one click stops.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let recorder: Recorder
    private let menu = NSMenu()
    private var cancellables = Set<AnyCancellable>()
    private var timer: Timer?

    var onStartRecording: () -> Void = {}
    var onShowWindow: () -> Void = {}
    var onOpenProject: (URL) -> Void = { _ in }
    var onOpenOther: () -> Void = {}

    init(recorder: Recorder) {
        self.recorder = recorder
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.button?.target = self
        item.button?.action = #selector(buttonClicked)
        item.button?.imagePosition = .imageLeading
        recorder.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in self?.update(phase) }
            .store(in: &cancellables)
        update(recorder.phase)
    }

    // MARK: Button

    private func update(_ phase: Recorder.Phase) {
        guard let button = item.button else { return }
        timer?.invalidate()
        timer = nil
        switch phase {
        case .idle:
            button.image = Self.symbol("record.circle", template: true)
            button.title = ""
            button.toolTip = "EZRec — click to record"
            item.menu = menu                       // click opens the menu
        case .selecting:
            button.image = Self.symbol(recorder.mode.symbol, template: true)
            button.title = " Select…"
            button.toolTip = "Click to cancel"
            item.menu = nil                        // click cancels
        case .countdown(let n):
            button.image = Self.symbol("record.circle.fill", template: false)
            button.title = " \(n)"
            button.toolTip = "Click to cancel"
            item.menu = nil                        // click cancels
        case .recording:
            button.image = Self.symbol("stop.circle.fill", template: false)
            button.toolTip = "Click to stop recording"
            item.menu = nil                        // click stops
            updateElapsed()
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateElapsed() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        case .finishing:
            button.image = Self.symbol("record.circle", template: true)
            button.title = " Saving…"
            button.toolTip = nil
            item.menu = nil
        }
    }

    private func updateElapsed() {
        let elapsed = recorder.startDate.map { Date().timeIntervalSince($0) } ?? 0
        item.button?.title = " " + formatTime(elapsed)
    }

    @objc private func buttonClicked() {
        switch recorder.phase {
        case .recording: recorder.stop()
        case .countdown, .selecting: recorder.cancelCountdown()
        default: break
        }
    }

    private static func symbol(_ name: String, template: Bool) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        var image = NSImage(systemSymbolName: name, accessibilityDescription: "EZRec")?.withSymbolConfiguration(config)
        if !template {
            image = image?.withSymbolConfiguration(.init(paletteColors: [.white, .systemRed]))
                ?? image?.withSymbolConfiguration(.init(hierarchicalColor: .systemRed))
        }
        image?.isTemplate = template
        return image
    }

    func remove() {
        timer?.invalidate()
        NSStatusBar.system.removeStatusItem(item)
    }

    /// Writes the idle/recording icons as PNGs (used by the UI self-test).
    func debugRenderIcons(to folder: URL) {
        for (name, image) in [("status-idle", Self.symbol("record.circle", template: true)),
                              ("status-recording", Self.symbol("stop.circle.fill", template: false))] {
            guard let image else { continue }
            let size = CGSize(width: 64, height: 64)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor(white: 0.25, alpha: 1).setFill()
            CGRect(origin: .zero, size: size).fill()
            image.draw(in: CGRect(x: 8, y: 8, width: 48, height: 48))
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        recorder.refreshRecents()
        menu.removeAllItems()

        add(menu, "Record…", #selector(startRecording), symbol: "record.circle")
            .toolTip = "Choose Whole Screen, Window or Area"
        add(menu, "Record Microphone", #selector(toggleMic)).state = recorder.micEnabled ? .on : .off
        add(menu, "3-Second Countdown", #selector(toggleCountdown)).state = recorder.countdownEnabled ? .on : .off
        add(menu, "Record Keystrokes", #selector(toggleKeys)).state = recorder.keysEnabled ? .on : .off
        if recorder.keysNeedPermission {
            add(menu, "Allow Keystroke Recording…", #selector(allowKeys), symbol: "exclamationmark.circle")
        }

        menu.addItem(.separator())

        let recentMenu = NSMenu()
        for entry in recorder.recents.prefix(10) {
            let row = add(recentMenu, "\(entry.project.title)  ·  \(formatTime(entry.project.duration))", #selector(openRecent(_:)))
            row.representedObject = entry.folder
        }
        if recorder.recents.isEmpty {
            add(recentMenu, "No recordings yet", nil).isEnabled = false
        }
        recentMenu.addItem(.separator())
        add(recentMenu, "Open Other…", #selector(openOther))
        add(recentMenu, "Show in Finder", #selector(revealFolder))
        let recentItem = NSMenuItem(title: "Recent Recordings", action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        recentItem.image = NSImage(systemSymbolName: "film.stack", accessibilityDescription: nil)
        menu.addItem(recentItem)

        add(menu, "Open EZRec Window", #selector(showWindow), symbol: "macwindow")

        menu.addItem(.separator())
        add(menu, "Open at Login", #selector(toggleLogin)).state = LoginItem.isEnabled ? .on : .off
        add(menu, "Quit EZRec", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp)
    }

    func menuDidClose(_ menu: NSMenu) {
        Task { await recorder.refreshDisplays() }
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector?, symbol: String? = nil,
                     key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target ?? self
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        menu.addItem(item)
        return item
    }

    // MARK: Actions

    @objc private func startRecording() { onStartRecording() }
    @objc private func showWindow() { onShowWindow() }
    @objc private func openOther() { onOpenOther() }
    @objc private func revealFolder() { NSWorkspace.shared.open(ProjectStore.root) }
    @objc private func toggleMic() { recorder.micEnabled.toggle() }
    @objc private func toggleCountdown() { recorder.countdownEnabled.toggle() }
    @objc private func toggleKeys() { recorder.keysEnabled.toggle() }
    @objc private func allowKeys() {
        recorder.askForKeyPermission()
        onShowWindow()
    }
    @objc private func toggleLogin() { LoginItem.set(!LoginItem.isEnabled) }

    @objc private func openRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onOpenProject(url) }
    }
}
