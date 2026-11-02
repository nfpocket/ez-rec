import AppKit

/// What the user wants to record.
enum CaptureMode: String, CaseIterable, Identifiable {
    case screen, window, area
    var id: String { rawValue }

    var label: String {
        switch self {
        case .screen: return "Whole Screen"
        case .window: return "Window"
        case .area: return "Area"
        }
    }

    var symbol: String {
        switch self {
        case .screen: return "display"
        case .area: return "rectangle.dashed"
        case .window: return "macwindow"
        }
    }

}

/// A concrete recording target picked by the user.
struct CaptureTarget: Equatable {
    enum Kind: Equatable {
        case display
        case area
        /// Records every window of the app with this pid, framed around `rect`.
        case window(pid: pid_t, appName: String)
    }

    var kind: Kind
    var displayID: CGDirectDisplayID

    var mode: CaptureMode {
        switch kind {
        case .display: return .screen
        case .area: return .area
        case .window: return .window
        }
    }
    /// Region in global CoreGraphics coordinates (points, origin at the top-left of the main display).
    var rect: CGRect

    /// Breathing room around a recorded app window (shows its shadow on a calm background).
    static let windowPadding: CGFloat = 28
    /// Background behind a recorded app window — everything that isn't the app.
    static let windowBackground = CGColor(srgbRed: 0.87, green: 0.89, blue: 0.93, alpha: 1)

    static func display(_ id: CGDirectDisplayID) -> CaptureTarget {
        CaptureTarget(kind: .display, displayID: id, rect: CGDisplayBounds(id))
    }

    struct Geometry: Equatable {
        /// Sub-rectangle of the display to capture, display-local points (nil = whole display).
        var sourceRect: CGRect?
        /// Captured region in global points — the cursor is normalised against this.
        var region: CGRect
        /// Output video size in pixels.
        var outputSize: CGSize
    }

    /// Pure geometry so it can be tested without ScreenCaptureKit.
    func geometry(displayBounds: CGRect, scale: Double) -> Geometry {
        let fullLocal = CGRect(origin: .zero, size: displayBounds.size)
        var local: CGRect?
        switch kind {
        case .display:
            local = nil
        case .area:
            local = rect.offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY)
        case .window:
            local = rect.insetBy(dx: -Self.windowPadding, dy: -Self.windowPadding)
                .offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY)
        }
        if let l = local {
            let clipped = l.intersection(fullLocal).integral.intersection(fullLocal)
            local = clipped.width >= 2 && clipped.height >= 2 ? clipped : nil
        }
        let regionLocal = local ?? fullLocal
        let size = CompositionBuilder.fittedSize(
            CGSize(width: regionLocal.width * scale, height: regionLocal.height * scale),
            maxWidth: 3840, maxHeight: 2400)
        return Geometry(sourceRect: local,
                        region: regionLocal.offsetBy(dx: displayBounds.minX, dy: displayBounds.minY),
                        outputSize: size)
    }

    // MARK: Persistence (to offer "record the same area again")

    var dictionary: [String: Any] {
        ["display": Int(displayID), "rect": NSStringFromRect(rect)]
    }

    init(kind: Kind, displayID: CGDirectDisplayID, rect: CGRect) {
        self.kind = kind
        self.displayID = displayID
        self.rect = rect
    }

    init?(areaDictionary d: [String: Any]) {
        guard let id = d["display"] as? Int, let r = d["rect"] as? String else { return nil }
        let rect = NSRectFromString(r)
        guard rect.width > 10, rect.height > 10 else { return nil }
        self.init(kind: .area, displayID: CGDirectDisplayID(id), rect: rect)
    }
}

/// Conversions between CoreGraphics global coordinates (top-left origin, used by
/// CGEvent / CGWindowList / ScreenCaptureKit) and Cocoa's (bottom-left origin).
enum ScreenSpace {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    static func cocoaRect(fromCG r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func cgRect(fromCocoa r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static var mouseLocation: CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// The display that shows most of `rect` (CG coordinates).
    static func displayID(containing rect: CGRect) -> CGDirectDisplayID {
        var best = CGMainDisplayID()
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let i = CGDisplayBounds(id).intersection(rect)
            let area = i.isNull ? 0 : i.width * i.height
            if area > bestArea { bestArea = area; best = id }
        }
        return best
    }
}
