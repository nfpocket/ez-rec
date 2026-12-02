import AppKit
import SwiftUI

/// A window on screen that can be picked for "Window" recording.
struct PickableWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    /// Global CoreGraphics coordinates (points, top-left origin).
    let frame: CGRect

    var label: String { title.isEmpty || title == appName ? appName : "\(appName) — \(title)" }

    /// Normal app windows currently on screen, front to back.
    static func onScreen(excludingPID excluded: pid_t = getpid()) -> [PickableWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return info.compactMap { d in
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != excluded,
                  let boundsDict = d[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  frame.width >= 80, frame.height >= 60,
                  (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let number = d[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return PickableWindow(id: number, pid: pid,
                                  appName: d[kCGWindowOwnerName as String] as? String ?? "App",
                                  title: d[kCGWindowName as String] as? String ?? "",
                                  frame: frame)
        }
    }

    static func topmost(at point: CGPoint, in windows: [PickableWindow]) -> PickableWindow? {
        windows.first { $0.frame.contains(point) }
    }
}

/// The "what do you want to record?" step, modelled on macOS' own screen
/// recording toolbar: a floating toolbar with Whole Screen / Window / Area, and a
/// full-screen overlay on every display to click a screen, click a window, or
/// drag and adjust an area.
@MainActor
final class RegionPicker {
    struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1)
        static let right = Edges(rawValue: 2)
        static let top = Edges(rawValue: 4)
        static let bottom = Edges(rawValue: 8)
    }

    enum DragOp {
        case new(start: CGPoint, bounds: CGRect, previous: CGRect?)
        case move(grab: CGPoint, original: CGRect, bounds: CGRect)
        case resize(Edges, original: CGRect, bounds: CGRect)
    }

    final class State: ObservableObject {
        @Published var mode: CaptureMode
        /// Area selection in global CG coordinates; it stays after the drag so it can be adjusted.
        @Published var area: CGRect?
        var areaDisplay: CGDirectDisplayID = CGMainDisplayID()
        var windows: [PickableWindow] = []
        var hovered: PickableWindow?
        var hoveredDisplay: CGDirectDisplayID?
        var drag: DragOp?
        var constrain169 = false

        init(mode: CaptureMode) { self.mode = mode }

        var isDrawingNew: Bool {
            if case .new = drag { return true }
            return false
        }

        var canRecord: Bool {
            switch mode {
            case .screen: return true
            case .area: return area != nil
            case .window: return false            // click a window instead
            }
        }
    }

    static let minSize: CGFloat = 40
    private(set) static var active: RegionPicker?

    let state: State
    private let recorder: Recorder?
    private var overlays: [NSWindow] = []
    private var views: [PickerView] = []
    private var toolbar: NSPanel?
    private var keyMonitor: Any?
    private var timer: Timer?
    private var continuation: CheckedContinuation<CaptureTarget?, Never>?
    /// What was picked (also kept for tests that drive the picker without showing it).
    private(set) var result: CaptureTarget?
    private(set) var finished = false

    init(mode: CaptureMode, lastArea: CaptureTarget?, recorder: Recorder? = nil) {
        state = State(mode: mode)
        self.recorder = recorder
        if let last = lastArea, NSScreen.screen(for: last.displayID) != nil,
           CGDisplayBounds(last.displayID).contains(last.rect) {
            state.area = last.rect
            state.areaDisplay = last.displayID
        } else {
            // Start with a centred 16:9 area on the display under the mouse.
            let id = ScreenSpace.displayID(containing: CGRect(origin: ScreenSpace.mouseLocation, size: CGSize(width: 1, height: 1)))
            let b = CGDisplayBounds(id)
            let w = (b.width * 0.6).rounded(), h = (w * 9 / 16).rounded()
            state.area = CGRect(x: (b.midX - w / 2).rounded(), y: (b.midY - h / 2).rounded(), width: w, height: h)
            state.areaDisplay = id
        }
        if mode == .window { state.windows = PickableWindow.onScreen() }
    }

    /// Shows the toolbar + overlay and returns the chosen target, or nil if cancelled.
    static func pick(initialMode: CaptureMode, lastArea: CaptureTarget?, recorder: Recorder) async -> CaptureTarget? {
        active?.finish(nil)
        let picker = RegionPicker(mode: initialMode, lastArea: lastArea, recorder: recorder)
        active = picker
        return await withCheckedContinuation { cont in
            picker.continuation = cont
            picker.present()
        }
    }

    // MARK: Presentation

    private static let overlayLevel = NSWindow.Level.screenSaver
    private static let toolbarLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)

    private func present() {
        let mouse = ScreenSpace.mouseLocation
        var keyWindow: NSWindow?
        var mouseScreen: NSScreen?
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let window = OverlayWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = Self.overlayLevel
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = PickerView(picker: self, displayID: id, screenCG: CGDisplayBounds(id))
            window.contentView = view
            overlays.append(window)
            views.append(view)
            if CGDisplayBounds(id).contains(mouse) { keyWindow = window; mouseScreen = screen }
        }
        NSApp.activate(ignoringOtherApps: true)
        overlays.forEach { $0.orderFrontRegardless() }
        if let key = keyWindow ?? overlays.first {
            key.makeKeyAndOrderFront(nil)
            key.makeFirstResponder(key.contentView)
        }
        showToolbar(on: mouseScreen ?? NSScreen.main)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            switch event.keyCode {
            case 53: self.finish(nil); return nil                           // Esc
            case 36, 76: self.record(); return nil                          // Return / Enter
            default: return event
            }
        }
        // Polling the mouse works across all displays, unlike mouse-moved events
        // which only go to the key window.
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func showToolbar(on screen: NSScreen?) {
        guard let recorder else { return }
        let host = FirstMouseHostingView(rootView: CaptureToolbarView(
            state: state, recorder: recorder,
            setMode: { [weak self] in self?.setMode($0) },
            record: { [weak self] in self?.record() },
            cancel: { [weak self] in self?.finish(nil) }))
        let size = host.fittingSize
        let frame = screen?.frame ?? .zero
        let panel = NSPanel(contentRect: CGRect(x: frame.midX - size.width / 2, y: frame.minY + 90,
                                                width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = Self.toolbarLevel
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = host
        panel.orderFrontRegardless()
        toolbar = panel
    }

    private var mouseOverToolbar: Bool {
        toolbar?.frame.contains(NSEvent.mouseLocation) ?? false
    }

    private func tick() {
        let p = ScreenSpace.mouseLocation
        if mouseOverToolbar {
            NSCursor.arrow.set()
            if state.mode == .window, state.hovered != nil { state.hovered = nil; redraw() }
            return
        }
        switch state.mode {
        case .screen:
            NSCursor.pointingHand.set()
            let id = ScreenSpace.displayID(containing: CGRect(origin: p, size: CGSize(width: 1, height: 1)))
            if id != state.hoveredDisplay { state.hoveredDisplay = id; redraw() }
        case .window:
            NSCursor.pointingHand.set()
            let hovered = PickableWindow.topmost(at: p, in: state.windows)
            if hovered != state.hovered { state.hovered = hovered; redraw() }
        case .area:
            cursorForArea(at: p).set()
        }
    }

    private func cursorForArea(at p: CGPoint) -> NSCursor {
        if case .move = state.drag { return .closedHand }
        guard let area = state.area else { return .crosshair }
        let edges = Self.hitEdges(p, area)
        switch edges {
        case [.top, .left]: return .frameResize(position: .topLeft, directions: .all)
        case [.top, .right]: return .frameResize(position: .topRight, directions: .all)
        case [.bottom, .left]: return .frameResize(position: .bottomLeft, directions: .all)
        case [.bottom, .right]: return .frameResize(position: .bottomRight, directions: .all)
        case [.top]: return .frameResize(position: .top, directions: .all)
        case [.bottom]: return .frameResize(position: .bottom, directions: .all)
        case [.left]: return .frameResize(position: .left, directions: .all)
        case [.right]: return .frameResize(position: .right, directions: .all)
        default: return area.contains(p) ? .openHand : .crosshair
        }
    }

    func redraw() { views.forEach { $0.needsDisplay = true } }

    // MARK: Actions

    func setMode(_ mode: CaptureMode) {
        state.mode = mode
        state.drag = nil
        state.hovered = nil
        if mode == .window { state.windows = PickableWindow.onScreen() }
        redraw()
    }

    /// The toolbar's Record button / Return key.
    func record() {
        switch state.mode {
        case .screen:
            let id = state.hoveredDisplay
                ?? toolbar.flatMap { ScreenSpace.displayID(containing: ScreenSpace.cgRect(fromCocoa: $0.frame)) }
                ?? CGMainDisplayID()
            finish(.display(id))
        case .area:
            guard let area = state.area else { return }
            finish(CaptureTarget(kind: .area, displayID: state.areaDisplay, rect: area.integral))
        case .window:
            NSSound.beep()
        }
    }

    func finish(_ target: CaptureTarget?) {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        overlays.forEach { $0.orderOut(nil) }
        overlays.removeAll()
        views.removeAll()
        toolbar?.orderOut(nil)
        toolbar = nil
        NSCursor.arrow.set()
        if Self.active === self { Self.active = nil }
        result = target
        continuation?.resume(returning: target)
        continuation = nil
    }

    // MARK: Mouse (called by the overlay views)

    func mouseDown(at p: CGPoint, on view: PickerView, shift: Bool, clickCount: Int = 1) {
        switch state.mode {
        case .screen:
            finish(.display(view.displayID))
        case .window:
            guard let w = PickableWindow.topmost(at: p, in: state.windows) else { return }
            finish(CaptureTarget(kind: .window(pid: w.pid, appName: w.appName),
                                 displayID: ScreenSpace.displayID(containing: w.frame), rect: w.frame))
        case .area:
            if let area = state.area, clickCount >= 2, area.contains(p) { record(); return }
            let bounds = view.screenCG
            if let area = state.area, state.areaDisplay == view.displayID {
                let edges = Self.hitEdges(p, area)
                if !edges.isEmpty {
                    state.drag = .resize(edges, original: area, bounds: bounds)
                    return
                }
                if area.contains(p) {
                    state.drag = .move(grab: p, original: area, bounds: bounds)
                    return
                }
            }
            state.drag = .new(start: p, bounds: bounds, previous: state.area)
            state.constrain169 = shift
            state.area = nil
            state.areaDisplay = view.displayID
            redraw()
        }
    }

    func mouseDragged(to point: CGPoint, shift: Bool) {
        guard let drag = state.drag else { return }
        switch drag {
        case .new(let start, let bounds, _):
            state.constrain169 = shift
            state.area = Self.rect(from: start, to: Self.clamp(point, bounds), constrain169: shift, bounds: bounds)
        case .move(let grab, let original, let bounds):
            var r = original.offsetBy(dx: point.x - grab.x, dy: point.y - grab.y)
            r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
            r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
            state.area = r
        case .resize(let edges, let o, let bounds):
            let p = Self.clamp(point, bounds)
            var minX = o.minX, maxX = o.maxX, minY = o.minY, maxY = o.maxY
            if edges.contains(.left) { minX = min(p.x, o.maxX - Self.minSize) }
            if edges.contains(.right) { maxX = max(p.x, o.minX + Self.minSize) }
            if edges.contains(.top) { minY = min(p.y, o.maxY - Self.minSize) }
            if edges.contains(.bottom) { maxY = max(p.y, o.minY + Self.minSize) }
            state.area = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        redraw()
    }

    func mouseUp() {
        guard let drag = state.drag else { return }
        state.drag = nil
        if case .new(_, _, let previous) = drag {
            if let a = state.area, a.width >= Self.minSize, a.height >= Self.minSize {
                state.area = a.integral
            } else {
                state.area = previous          // a stray click keeps the old selection
            }
        }
        redraw()
    }

    func modifiersChanged(shift: Bool) {
        guard case .new = state.drag, state.constrain169 != shift else { return }
        state.constrain169 = shift
        redraw()
    }

    // MARK: Geometry helpers

    static func clamp(_ p: CGPoint, _ b: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, b.minX), b.maxX), y: min(max(p.y, b.minY), b.maxY))
    }

    static func rect(from a: CGPoint, to b: CGPoint, constrain169: Bool, bounds: CGRect) -> CGRect {
        var b = b
        if constrain169 {
            let dirX: CGFloat = b.x >= a.x ? 1 : -1
            let dirY: CGFloat = b.y >= a.y ? 1 : -1
            var w = abs(b.x - a.x)
            var h = w * 9 / 16
            let maxH = dirY > 0 ? bounds.maxY - a.y : a.y - bounds.minY
            if h > maxH { h = maxH; w = h * 16 / 9 }
            b = CGPoint(x: a.x + dirX * w, y: a.y + dirY * h)
        }
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// Which edges of `r` the point is grabbing (corners = two edges). CG coordinates: top = minY.
    static func hitEdges(_ p: CGPoint, _ r: CGRect, tolerance t: CGFloat = 8) -> Edges {
        var e: Edges = []
        let withinX = p.x >= r.minX - t && p.x <= r.maxX + t
        let withinY = p.y >= r.minY - t && p.y <= r.maxY + t
        if withinY && abs(p.x - r.minX) <= t { e.insert(.left) }
        if withinY && abs(p.x - r.maxX) <= t { e.insert(.right) }
        if withinX && abs(p.y - r.minY) <= t { e.insert(.top) }
        if withinX && abs(p.y - r.maxY) <= t { e.insert(.bottom) }
        return e
    }
}

private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Overlay drawing

/// Draws the overlay for one display. Flipped, so local coordinates are simply
/// global CG coordinates minus the display origin.
final class PickerView: NSView {
    private unowned let picker: RegionPicker
    let displayID: CGDirectDisplayID
    let screenCG: CGRect

    init(picker: RegionPicker, displayID: CGDirectDisplayID, screenCG: CGRect) {
        self.picker = picker
        self.displayID = displayID
        self.screenCG = screenCG
        super.init(frame: CGRect(origin: .zero, size: screenCG.size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func global(_ event: NSEvent) -> CGPoint {
        let l = convert(event.locationInWindow, from: nil)
        return CGPoint(x: screenCG.minX + l.x, y: screenCG.minY + l.y)
    }

    private func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -screenCG.minX, dy: -screenCG.minY) }

    override func mouseDown(with event: NSEvent) {
        picker.mouseDown(at: global(event), on: self, shift: event.modifierFlags.contains(.shift),
                         clickCount: event.clickCount)
    }
    override func mouseDragged(with event: NSEvent) {
        picker.mouseDragged(to: global(event), shift: event.modifierFlags.contains(.shift))
    }
    override func mouseUp(with event: NSEvent) { picker.mouseUp() }
    override func flagsChanged(with event: NSEvent) { picker.modifiersChanged(shift: event.modifierFlags.contains(.shift)) }
    override func rightMouseDown(with event: NSEvent) { picker.finish(nil) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let state = picker.state
        let accent = NSColor.systemRed.cgColor

        func dim(except hole: CGRect?, alpha: CGFloat) {
            let path = CGMutablePath()
            path.addRect(bounds)
            if let hole { path.addRect(hole) }
            ctx.addPath(path)
            ctx.setFillColor(CGColor(gray: 0, alpha: alpha))
            ctx.fillPath(using: .evenOdd)
        }

        switch state.mode {
        case .screen:
            let hovered = state.hoveredDisplay == displayID
            dim(except: nil, alpha: hovered ? 0.12 : 0.45)
            if hovered {
                ctx.setStrokeColor(accent)
                ctx.setLineWidth(6)
                ctx.stroke(bounds.insetBy(dx: 3, dy: 3))
                let name = NSScreen.screens.count > 1 ? (NSScreen.screen(for: displayID)?.localizedName ?? "this screen") : "this screen"
                pill("Click to record \(name)", at: CGPoint(x: bounds.midX, y: bounds.midY), size: 18)
            }

        case .window:
            let hole = state.hovered.map { local($0.frame) }
            dim(except: hole, alpha: 0.4)
            if let hole, let w = state.hovered {
                ctx.setStrokeColor(accent)
                ctx.setLineWidth(4)
                ctx.stroke(hole.insetBy(dx: 2, dy: 2))
                pill("Click to record \(w.label)", at: CGPoint(x: hole.midX, y: hole.midY), size: 16)
            } else if state.hovered == nil {
                pill("Click the window of the app you want to record", at: CGPoint(x: bounds.midX, y: bounds.midY), size: 16)
            }

        case .area:
            let onThisScreen = state.area.map { $0.intersects(screenCG) && state.areaDisplay == displayID } ?? false
            let hole = onThisScreen ? state.area.map(local) : nil
            dim(except: hole, alpha: 0.4)
            if let hole {
                ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
                ctx.setLineWidth(1.5)
                ctx.setLineDash(phase: 0, lengths: [6, 4])
                ctx.stroke(hole.insetBy(dx: -0.75, dy: -0.75))
                ctx.setLineDash(phase: 0, lengths: [])
                if !state.isDrawingNew { drawHandles(ctx, hole) }
                let label = "\(Int(hole.width.rounded())) × \(Int(hole.height.rounded()))" + (state.constrain169 ? "  ·  16:9" : "")
                let below = hole.maxY + 24
                pill(label, at: CGPoint(x: hole.midX, y: below + 16 < bounds.maxY ? below : hole.maxY - 24), size: 12)
            } else if state.area == nil {
                pill("Drag to select an area  ·  hold ⇧ for 16:9", at: CGPoint(x: bounds.midX, y: bounds.midY), size: 16)
            }
        }
    }

    private func drawHandles(_ ctx: CGContext, _ r: CGRect) {
        let points = [
            CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
            CGPoint(x: r.minX, y: r.midY), CGPoint(x: r.maxX, y: r.midY),
            CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY),
        ]
        for p in points {
            let h = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fillEllipse(in: h)
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.5))
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: h)
        }
    }

    private func pill(_ text: String, at center: CGPoint, size: CGFloat) {
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
        let s = attributed.size()
        let r = CGRect(x: center.x - s.width / 2 - 14, y: center.y - s.height / 2 - 7,
                       width: s.width + 28, height: s.height + 14)
        NSColor(white: 0.05, alpha: 0.8).setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        attributed.draw(at: CGPoint(x: r.minX + 14, y: r.minY + 7))
    }
}

// MARK: - Toolbar

struct CaptureToolbarView: View {
    @ObservedObject var state: RegionPicker.State
    @ObservedObject var recorder: Recorder
    let setMode: (CaptureMode) -> Void
    let record: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: cancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.white.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 6)

            ForEach(CaptureMode.allCases) { m in
                ToolbarButton(symbol: m.symbol, label: m.label, selected: state.mode == m) { setMode(m) }
            }

            Divider().frame(height: 40).padding(.horizontal, 6)

            ToolbarButton(symbol: recorder.micEnabled ? "mic.fill" : "mic.slash",
                          label: recorder.micEnabled ? "Mic on" : "Mic off",
                          selected: false, dimmed: !recorder.micEnabled) { recorder.micEnabled.toggle() }
            ToolbarButton(symbol: "timer", label: recorder.countdownEnabled ? "3s timer" : "No timer",
                          selected: false, dimmed: !recorder.countdownEnabled) { recorder.countdownEnabled.toggle() }
            ToolbarButton(symbol: "keyboard",
                          label: recorder.keysNeedPermission ? "Allow keys" : recorder.recordsKeys ? "Keys on" : "Keys off",
                          selected: false, dimmed: !recorder.recordsKeys && !recorder.keysNeedPermission,
                          warning: recorder.keysNeedPermission) { recorder.toggleKeys() }
                .help(recorder.keysNeedPermission
                      ? "EZRec needs the Input Monitoring permission to record keystrokes — click to allow it"
                      : "Record keystrokes so the video can show them (you choose what to show when editing)")

            Divider().frame(height: 40).padding(.horizontal, 6)

            if state.mode == .window {
                Text("Click a window")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 104)
            } else {
                Button(action: record) {
                    Text("Record")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 88, height: 30)
                        .background(Capsule().fill(state.canRecord ? Color.red : Color.gray.opacity(0.5)))
                }
                .buttonStyle(.plain)
                .disabled(!state.canRecord)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .foregroundStyle(.white)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.11).opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }
}

private struct ToolbarButton: View {
    let symbol: String
    let label: String
    let selected: Bool
    var dimmed = false
    /// Shows a small orange badge (something needs attention).
    var warning = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 18))
                    .frame(height: 22)
                    .overlay(alignment: .topTrailing) {
                        if warning {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.white, .orange)
                                .offset(x: 7, y: -4)
                        }
                    }
                Text(label).font(.system(size: 10.5, weight: .medium))
            }
            .frame(width: 76, height: 48)
            .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Color.white.opacity(0.22) : .clear))
            .opacity(dimmed ? 0.5 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
