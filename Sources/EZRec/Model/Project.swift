import AppKit
import Foundation

// MARK: - Basic value types

struct TimeRange: Codable, Hashable {
    var start: Double
    var end: Double

    var duration: Double { max(0, end - start) }

    func contains(_ t: Double) -> Bool { t >= start && t < end }

    func clamped(to duration: Double) -> TimeRange {
        TimeRange(start: min(max(0, start), duration), end: min(max(0, end), duration))
    }

    /// Sorts and merges overlapping / touching ranges, dropping empty ones.
    static func merged(_ ranges: [TimeRange], within duration: Double) -> [TimeRange] {
        let sorted = ranges.map { $0.clamped(to: duration) }
            .filter { $0.duration > 0.01 }
            .sorted { $0.start < $1.start }
        var result: [TimeRange] = []
        for r in sorted {
            if let last = result.last, r.start <= last.end + 0.005 {
                result[result.count - 1].end = max(last.end, r.end)
            } else {
                result.append(r)
            }
        }
        return result
    }

    /// `ranges` with `r` taken out of them (ranges it splits become two).
    static func subtracting(_ r: TimeRange, from ranges: [TimeRange]) -> [TimeRange] {
        ranges.flatMap { p -> [TimeRange] in
            if r.end <= p.start || r.start >= p.end { return [p] }
            var out: [TimeRange] = []
            if r.start > p.start { out.append(TimeRange(start: p.start, end: r.start)) }
            if r.end < p.end { out.append(TimeRange(start: r.end, end: p.end)) }
            return out
        }
    }
}

extension KeyedDecodingContainer {
    /// The stored value, or `fallback` when the key is missing — files written by
    /// older versions of EZRec keep opening after new settings are added.
    func value<T: Decodable>(_ key: Key, or fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

struct RGBA: Codable, Hashable {
    var r: Double, g: Double, b: Double, a: Double = 1

    var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    init(_ color: NSColor) {
        let c = color.usingColorSpace(.sRGB) ?? .systemBlue
        self.init(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: c.alphaComponent)
    }

    func withAlpha(_ alpha: Double) -> RGBA { RGBA(r: r, g: g, b: b, a: alpha) }

    static let presets: [RGBA] = [
        RGBA(r: 0.15, g: 0.39, b: 0.92),   // blue
        RGBA(r: 0.49, g: 0.30, b: 0.95),   // violet
        RGBA(r: 0.93, g: 0.20, b: 0.42),   // pink
        RGBA(r: 0.96, g: 0.45, b: 0.10),   // orange
        RGBA(r: 0.98, g: 0.80, b: 0.10),   // yellow
        RGBA(r: 0.10, g: 0.70, b: 0.42),   // green
        RGBA(r: 0.08, g: 0.08, b: 0.10),   // black
        RGBA(r: 1.00, g: 1.00, b: 1.00),   // white
    ]
}

// MARK: - Styles

enum CursorShape: String, Codable, CaseIterable, Identifiable {
    case arrow, dot, ring
    var id: String { rawValue }
    var label: String {
        switch self {
        case .arrow: return "Arrow"
        case .dot: return "Dot"
        case .ring: return "Ring"
        }
    }
}

struct CursorStyle: Codable, Hashable {
    var visible = true
    var shape: CursorShape = .arrow
    var color = RGBA.presets[0]
    /// Multiple of the regular system cursor size.
    var size: Double = 1.8
    /// 0 = follow the raw mouse exactly, 1 = very floaty.
    var smoothing: Double = 0.55
    /// Soft translucent halo around the pointer tip.
    var highlight = true
    /// Ripple + small "press" animation on clicks.
    var clickEffect = true
    /// A small badge next to the pointer while scrolling, pointing the way you scroll.
    var scrollEffect = true
}

extension CursorStyle {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        visible = c.value(.visible, or: visible)
        shape = c.value(.shape, or: shape)
        color = c.value(.color, or: color)
        size = c.value(.size, or: size)
        smoothing = c.value(.smoothing, or: smoothing)
        highlight = c.value(.highlight, or: highlight)
        clickEffect = c.value(.clickEffect, or: clickEffect)
        scrollEffect = c.value(.scrollEffect, or: scrollEffect)
    }
}

enum CaptionPosition: String, Codable, CaseIterable, Identifiable {
    case bottom, top
    var id: String { rawValue }
}

struct CaptionStyle: Codable, Hashable {
    /// Burn captions into the video.
    var enabled = true
    var fontScale: Double = 1.0
    var position: CaptionPosition = .bottom
}

struct SilenceSettings: Codable, Hashable {
    /// nil = automatic (derived from the recording's noise floor).
    var thresholdDB: Double?
    var minDuration: Double = 0.6
    var padding: Double = 0.15
}

// MARK: - Segments

struct ZoomSegment: Codable, Hashable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    var scale: Double = 2.0
    var followCursor = true
    /// How tightly a cursor-following zoom tracks the pointer: 0 = calm, 1 = snappy.
    var followSpeed: Double = ZoomSegment.defaultFollowSpeed
    /// Normalised focus point (top-left origin) used when `followCursor` is false.
    var focusX: Double = 0.5
    var focusY: Double = 0.5

    static let defaultFollowSpeed = 0.4

    var range: TimeRange {
        get { TimeRange(start: start, end: end) }
        set { start = newValue.start; end = newValue.end }
    }

    init(start: Double, end: Double, scale: Double = 2.0, followCursor: Bool = true,
         followSpeed: Double = ZoomSegment.defaultFollowSpeed) {
        self.start = start
        self.end = end
        self.scale = scale
        self.followCursor = followCursor
        self.followSpeed = followSpeed
    }

    // Tolerant decoding so projects saved by older versions keep opening.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 2.0
        followCursor = try c.decodeIfPresent(Bool.self, forKey: .followCursor) ?? true
        followSpeed = try c.decodeIfPresent(Double.self, forKey: .followSpeed) ?? ZoomSegment.defaultFollowSpeed
        focusX = try c.decodeIfPresent(Double.self, forKey: .focusX) ?? 0.5
        focusY = try c.decodeIfPresent(Double.self, forKey: .focusY) ?? 0.5
    }
}

struct Caption: Codable, Hashable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String

    var range: TimeRange {
        get { TimeRange(start: start, end: end) }
        set { start = newValue.start; end = newValue.end }
    }
}

// MARK: - Project

struct Project: Codable {
    var version = 1
    var title: String
    var createdAt: Date
    /// Duration of the source recording in seconds.
    var duration: Double
    var videoWidth: Int
    var videoHeight: Int

    /// All edit data is stored in *source* time (time in the original recording).
    var cuts: [TimeRange] = []
    var zooms: [ZoomSegment] = []
    var captions: [Caption] = []

    var cursor = CursorStyle()
    var captionStyle = CaptionStyle()
    var silence = SilenceSettings()
    var captionLanguage: String = Locale.current.identifier

    var keys = KeystrokeStyle()
    /// Source-time ranges whose keystrokes are left out of the video (passwords…).
    var hiddenKeys: [TimeRange] = []

    var videoSize: CGSize { CGSize(width: videoWidth, height: videoHeight) }

    mutating func normalizeCuts() {
        cuts = TimeRange.merged(cuts, within: duration)
    }
}

extension Project {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(title: try c.decode(String.self, forKey: .title),
                  createdAt: try c.decode(Date.self, forKey: .createdAt),
                  duration: try c.decode(Double.self, forKey: .duration),
                  videoWidth: try c.decode(Int.self, forKey: .videoWidth),
                  videoHeight: try c.decode(Int.self, forKey: .videoHeight))
        version = c.value(.version, or: version)
        cuts = c.value(.cuts, or: cuts)
        zooms = c.value(.zooms, or: zooms)
        captions = c.value(.captions, or: captions)
        cursor = c.value(.cursor, or: cursor)
        captionStyle = c.value(.captionStyle, or: captionStyle)
        silence = c.value(.silence, or: silence)
        captionLanguage = c.value(.captionLanguage, or: captionLanguage)
        keys = c.value(.keys, or: keys)
        hiddenKeys = c.value(.hiddenKeys, or: hiddenKeys)
    }
}

// MARK: - Mapping between source time and edited (output) time

struct EditMap: Sendable {
    let kept: [TimeRange]
    let outputDuration: Double

    init(duration: Double, cuts: [TimeRange]) {
        let merged = TimeRange.merged(cuts, within: duration)
        var kept: [TimeRange] = []
        var cursor = 0.0
        for c in merged {
            if c.start > cursor + 0.01 { kept.append(TimeRange(start: cursor, end: c.start)) }
            cursor = max(cursor, c.end)
        }
        if duration > cursor + 0.01 { kept.append(TimeRange(start: cursor, end: duration)) }
        if kept.isEmpty { kept = [TimeRange(start: 0, end: max(0.1, min(duration, 0.1)))] }
        self.kept = kept
        self.outputDuration = kept.reduce(0) { $0 + $1.duration }
    }

    func sourceTime(output t: Double) -> Double {
        var acc = 0.0
        for k in kept {
            if t < acc + k.duration { return k.start + max(0, t - acc) }
            acc += k.duration
        }
        return kept.last?.end ?? 0
    }

    /// Times inside a cut snap to the start of the following kept segment.
    func outputTime(source s: Double) -> Double {
        var acc = 0.0
        for k in kept {
            if s < k.start { return acc }
            if s < k.end { return acc + (s - k.start) }
            acc += k.duration
        }
        return acc
    }

    /// Output times where one kept segment ends and the next begins.
    var joinPoints: [Double] {
        var acc = 0.0
        var points: [Double] = []
        for k in kept.dropLast() {
            acc += k.duration
            points.append(acc)
        }
        return points
    }
}

// MARK: - On-disk storage

enum ProjectStore {
    static let videoFile = "recording.mov"
    static let cursorFile = "cursor.json"
    static let projectFile = "project.json"

    static var root: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        let url = movies.appendingPathComponent("EZRec", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func newProjectFolder(date: Date = Date()) -> (URL, String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let title = "Recording \(f.string(from: date))"
        var url = root.appendingPathComponent(title, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = root.appendingPathComponent("\(title) (\(n))", isDirectory: true)
            n += 1
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return (url, title)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func load(folder: URL) throws -> Project {
        let data = try Data(contentsOf: folder.appendingPathComponent(projectFile))
        return try decoder.decode(Project.self, from: data)
    }

    static func save(_ project: Project, folder: URL) throws {
        let data = try encoder.encode(project)
        try data.write(to: folder.appendingPathComponent(projectFile), options: .atomic)
    }

    static func loadCursor(folder: URL) -> CursorRecording? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(cursorFile)) else { return nil }
        return try? JSONDecoder().decode(CursorRecording.self, from: data)
    }

    static func saveCursor(_ cursor: CursorRecording, folder: URL) throws {
        let data = try JSONEncoder().encode(cursor)
        try data.write(to: folder.appendingPathComponent(cursorFile), options: .atomic)
    }

    struct Entry: Identifiable {
        var id: URL { folder }
        let folder: URL
        let project: Project
    }

    static func list() -> [Entry] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return items.compactMap { folder in
            guard let p = try? load(folder: folder) else { return nil }
            return Entry(folder: folder, project: p)
        }
        .sorted { $0.project.createdAt > $1.project.createdAt }
    }
}

// MARK: - Formatting helpers

func formatTime(_ t: Double, precise: Bool = false) -> String {
    let t = max(0, t)
    let minutes = Int(t) / 60
    let seconds = t - Double(minutes * 60)
    if precise {
        return String(format: "%d:%05.2f", minutes, seconds)
    }
    return String(format: "%d:%02d", minutes, Int(seconds))
}
