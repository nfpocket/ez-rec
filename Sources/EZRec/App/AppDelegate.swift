import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let recorder = Recorder()
    private var mainWindow: NSWindow?
    private var editors: [URL: EditorWindowController] = [:]
    /// Editor window opened the moment Stop is clicked, filled in once the file is saved.
    private var pendingEditor: EditorWindowController?
    private var statusItem: StatusItemController?
    private var mainWindowWasVisible = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.applicationIconImage = AppIcon.make(size: 512)
        NSApp.mainMenu = buildMenu()

        let status = StatusItemController(recorder: recorder)
        status.onStartRecording = { [weak self] in self?.startRecording() }
        status.onShowWindow = { [weak self] in self?.showMainWindow() }
        status.onOpenProject = { [weak self] url in self?.openEditor(folder: url) }
        status.onOpenOther = { [weak self] in self?.openProject() }
        statusItem = status

        recorder.onWillStart = { [weak self] in
            guard let self else { return }
            self.mainWindowWasVisible = self.mainWindow?.isVisible ?? false
            self.mainWindow?.orderOut(nil)
            self.updateActivationPolicy()
        }
        recorder.onStopping = { [weak self] in
            self?.showPendingEditor()
        }
        recorder.onIdle = { [weak self] in
            // Countdown cancelled, recording discarded or saving failed.
            guard let self else { return }
            self.discardPendingEditor()
            if self.mainWindowWasVisible || self.recorder.errorMessage != nil { self.showMainWindow() }
            self.updateActivationPolicy()
        }
        recorder.onFinished = { [weak self] folder in
            self?.finishPendingEditor(folder: folder)
        }
        Task { await recorder.refreshDisplays() }

        if let i = CommandLine.arguments.firstIndex(of: "--open"), i + 1 < CommandLine.arguments.count {
            openEditor(folder: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        } else if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            // First launch: show the window once so it's clear where EZRec lives.
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            showMainWindow()
        }
        // Otherwise EZRec just sits in the menu bar.
    }

    /// Dock icon + main menu only while a window is open; otherwise a pure menu bar app.
    private func updateActivationPolicy() {
        let hasWindows = (mainWindow?.isVisible ?? false) || !editors.isEmpty || pendingEditor != nil
        let policy: NSApplication.ActivationPolicy = hasWindows ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === mainWindow else { return }
        DispatchQueue.main.async { self.updateActivationPolicy() }
    }

    /// Starts a recording from the menu bar (or ⌘N). Shows the window only if a
    /// permission problem needs explaining.
    func startRecording() {
        if !CGPreflightScreenCaptureAccess() { showMainWindow() }
        recorder.start()
    }

    /// Plain `NSApp.activate()` is cooperative and gets refused while another app
    /// is frontmost — which is always the case right after recording a demo.
    private func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
    }

    // Launching EZRec again (Finder, Spotlight) while it's running opens its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        editors.values.forEach { $0.model?.close() }
    }

    // MARK: Windows

    @objc func showMainWindow() {
        if mainWindow == nil {
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 640),
                                  styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "EZRec"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: RecorderView(recorder: recorder) { [weak self] url in
                self?.openEditor(folder: url)
            })
            window.center()
            window.setFrameAutosaveName("EZRecMain")
            mainWindow = window
        }
        recorder.refreshRecents()
        Task { await recorder.refreshDisplays() }
        NSApp.setActivationPolicy(.regular)
        mainWindow?.makeKeyAndOrderFront(nil)
        bringToFront()
    }

    func openEditor(folder: URL) {
        if let existing = editors[folder] {
            existing.window?.makeKeyAndOrderFront(nil)
            bringToFront()
            return
        }
        do {
            let controller = try EditorWindowController(folder: folder)
            register(controller, folder: folder)
            updateActivationPolicy()
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            bringToFront()
        } catch {
            showOpenError(error)
        }
    }

    private func register(_ controller: EditorWindowController, folder: URL) {
        controller.onClose = { [weak self] in
            guard let self else { return }
            self.editors[folder] = nil
            self.recorder.refreshRecents()
            self.updateActivationPolicy()
        }
        editors[folder] = controller
    }

    private func showOpenError(_ error: Error) {
        let alert = NSAlert(error: error)
        alert.messageText = "Couldn't open this recording"
        alert.runModal()
    }

    // Stop clicked → editor window appears right away (while the click still
    // counts as user interaction) and is filled in once the movie is finalised.
    private func showPendingEditor() {
        let controller = EditorWindowController()
        controller.onClose = { [weak self, weak controller] in
            if self?.pendingEditor === controller { self?.pendingEditor = nil }
            self?.updateActivationPolicy()
        }
        pendingEditor = controller
        updateActivationPolicy()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        bringToFront()
    }

    private func finishPendingEditor(folder: URL) {
        guard let controller = pendingEditor else {
            openEditor(folder: folder)        // placeholder was closed in the meantime
            return
        }
        pendingEditor = nil
        do {
            try controller.load(folder: folder)
            register(controller, folder: folder)
            controller.window?.makeKeyAndOrderFront(nil)
            bringToFront()
        } catch {
            controller.onClose = nil
            controller.close()
            showOpenError(error)
            showMainWindow()
        }
    }

    private func discardPendingEditor() {
        guard let controller = pendingEditor else { return }
        pendingEditor = nil
        controller.onClose = nil
        controller.close()
    }

    @objc func newRecording() {
        if recorder.phase == .recording { recorder.stop(); return }
        startRecording()
    }

    @objc func openProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = ProjectStore.root
        panel.prompt = "Open Recording"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openEditor(folder: url)
    }

    @objc func revealRecordings() {
        NSWorkspace.shared.open(ProjectStore.root)
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About EZRec", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide EZRec", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit EZRec", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Recording…", action: #selector(newRecording), keyEquivalent: "n").target = self
        fileMenu.addItem(withTitle: "Open Recording…", action: #selector(openProject), keyEquivalent: "o").target = self
        fileMenu.addItem(withTitle: "Show Recordings Folder", action: #selector(revealRecordings), keyEquivalent: "").target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Recorder", action: #selector(showMainWindow), keyEquivalent: "0").target = self
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        return main
    }
}

// MARK: - Editor window

@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    private(set) var model: EditorModel?
    var onClose: (() -> Void)?
    private var keyMonitor: Any?

    /// Opens immediately with a "Saving recording…" placeholder; call `load(folder:)` once the file is ready.
    init() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Saving recording…"
        window.isReleasedWhenClosed = false
        window.contentMinSize = CGSize(width: 1000, height: 680)
        window.contentView = NSHostingView(rootView: EditorLoadingView())
        window.setFrameAutosaveName("EZRecEditor")
        if window.frame.width < 1000 { window.setContentSize(CGSize(width: 1280, height: 820)) }
        window.center()
        super.init(window: window)
        window.delegate = self
        installKeyMonitor()
    }

    convenience init(folder: URL) throws {
        self.init()
        try load(folder: folder)
    }

    required init?(coder: NSCoder) { fatalError() }

    func load(folder: URL) throws {
        let model = try EditorModel(folder: folder)
        self.model = model
        window?.title = model.project.title
        window?.representedURL = folder
        window?.contentView = NSHostingView(rootView: EditorView(model: model))
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { model?.undoManager }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        model?.close()
        onClose?()
    }

    /// Single-key shortcuts (Space, ⌫, Z, C, arrows) that stay out of the way
    /// while a text field is being edited.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let model = self.model, let window = self.window, event.window === window,
                  window.attachedSheet == nil else { return event }
            if window.firstResponder is NSText { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return event }
            switch event.keyCode {
            case 49: model.togglePlay(); return nil                       // space
            case 51, 117: model.deleteSelection(); return nil              // delete, fwd-delete
            case 123: model.step(event.modifierFlags.contains(.shift) ? -1 : -1.0 / 30); return nil
            case 124: model.step(event.modifierFlags.contains(.shift) ? 1 : 1.0 / 30); return nil
            case 53: model.selection = .none; return nil                   // escape
            default: break
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z": model.addZoom(); return nil
            case "c": model.addCaption(); return nil
            case "x": model.cutSelection(); return nil
            case "k": model.toggleKeysForSelection(); return nil
            default: return event
            }
        }
    }
}

private struct EditorLoadingView: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text("Saving your recording…").font(.title3)
            Text("The editor opens in a moment.").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
