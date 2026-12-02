import Foundation

/// Modifier keys held during a key press (stored as a bit mask in cursor.json).
struct KeyMods: OptionSet, Hashable {
    let rawValue: Int
    static let shift = KeyMods(rawValue: 1)
    static let control = KeyMods(rawValue: 2)
    static let option = KeyMods(rawValue: 4)
    static let command = KeyMods(rawValue: 8)

    /// In the order macOS menus show them: ⌃⌥⇧⌘.
    var symbols: [String] {
        var s: [String] = []
        if contains(.control) { s.append("⌃") }
        if contains(.option) { s.append("⌥") }
        if contains(.shift) { s.append("⇧") }
        if contains(.command) { s.append("⌘") }
        return s
    }
}

enum KeyDisplayMode: String, Codable, CaseIterable, Identifiable {
    case all, shortcuts
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "All keys"
        case .shortcuts: return "Shortcuts only"
        }
    }
}

struct KeystrokeStyle: Codable, Hashable {
    /// Show keystrokes in the video.
    var enabled = true
    var mode: KeyDisplayMode = .all
    var position: CaptionPosition = .bottom
    var scale: Double = 1.0
}

extension KeystrokeStyle {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.value(.enabled, or: enabled)
        mode = c.value(.mode, or: mode)
        position = c.value(.position, or: position)
        scale = c.value(.scale, or: scale)
    }
}

/// What the keystroke overlay shows: typed text, or a shortcut drawn as key caps.
enum KeyLabel: Hashable {
    case text(String)
    case combo([String], count: Int)

    var plain: String {
        switch self {
        case .text(let s): return s
        case .combo(let keys, let count): return keys.joined() + (count > 1 ? " ×\(count)" : "")
        }
    }
}

/// Key presses shown together: a run of typed text, or one shortcut (repeats counted).
struct KeyGroup: Identifiable {
    struct Step {
        let t: Double
        let label: KeyLabel
    }

    let id: Int
    let isText: Bool
    /// What the overlay shows after each key press of the group.
    let steps: [Step]
    /// When the key presses of this group happened.
    let keyTimes: [Double]

    var start: Double { steps.first?.t ?? 0 }
    var end: Double { steps.last?.t ?? 0 }
    var label: KeyLabel { steps.last?.label ?? .text("") }
    /// The range to hide so that exactly this group disappears.
    var range: TimeRange { TimeRange(start: start - 0.01, end: end + 0.01) }

    /// How the editor lists this group. Hidden typing is masked, so a password
    /// doesn't sit in plain sight in the editor either.
    func summary(hidden: Bool) -> String {
        switch label {
        case .text(let s):
            if hidden { return String(repeating: "•", count: min(max(s.count, 3), 12)) }
            return s.isEmpty ? "(typed, then deleted)" : "“\(s)”"
        case .combo:
            return label.plain
        }
    }
}

/// Recorded key presses turned into what the video shows over time. Immutable
/// and thread safe, so render threads can read it.
final class KeystrokeTrack: @unchecked Sendable {
    static let empty = KeystrokeTrack(keys: [])

    /// Typing pauses longer than this start a new text bubble.
    static let typingGap = 1.5
    /// The same shortcut pressed again within this time counts up (⌘Z ×3).
    static let repeatGap = 1.0
    /// How long a bubble stays after its last key.
    static let textLinger = 2.0
    static let comboLinger = 1.4

    let groups: [KeyGroup]

    init(keys: [CursorRecording.Key], hidden: [TimeRange] = [], mode: KeyDisplayMode = .all) {
        let hidden = TimeRange.merged(hidden, within: .greatestFiniteMagnitude)
        var groups: [KeyGroup] = []
        var isText = false
        var steps: [KeyGroup.Step] = []
        var times: [Double] = []
        var text = ""
        var combo: [String] = []
        var count = 0

        func flush() {
            if !steps.isEmpty {
                groups.append(KeyGroup(id: groups.count, isText: isText, steps: steps, keyTimes: times))
            }
            steps = []; times = []; text = ""; combo = []; count = 0
        }
        func add(_ t: Double, _ label: KeyLabel) {
            steps.append(KeyGroup.Step(t: t, label: label))
            times.append(t)
        }
        func addCombo(_ t: Double, _ keys: [String], gap: Double) {
            if !isText && combo == keys && gap < Self.repeatGap {
                count += 1
            } else {
                flush()
                isText = false
                combo = keys
                count = 1
            }
            add(t, .combo(keys, count: count))
        }

        for key in keys.sorted(by: { $0.t < $1.t }) {
            if hidden.contains(where: { $0.contains(key.t) }) { continue }
            guard let kind = Self.kind(of: key) else { continue }
            let gap = key.t - (times.last ?? -.infinity)
            let typing = isText && !steps.isEmpty && gap < Self.typingGap
            switch kind {
            case .text(let c):
                guard mode == .all else { continue }
                if !typing { flush(); isText = true }
                text += c
                add(key.t, .text(Self.tail(text)))
            case .backspace:
                guard mode == .all else { continue }
                if typing && !text.isEmpty {
                    text.removeLast()
                    add(key.t, .text(Self.tail(text)))
                } else {
                    addCombo(key.t, ["⌫"], gap: gap)
                }
            case .combo(let caps, let shortcut):
                guard mode == .all || shortcut else { continue }
                addCombo(key.t, caps, gap: gap)
            }
        }
        flush()
        self.groups = groups
    }

    /// The bubble at time t and its opacity, or nil when nothing is shown.
    func label(at t: Double) -> (label: KeyLabel, alpha: Double)? {
        var lo = 0, hi = groups.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if groups[mid].start <= t { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return nil }
        let g = groups[lo - 1]
        let fadeEnd = g.end + (g.isText ? Self.textLinger : Self.comboLinger)
        guard t < fadeEnd, let step = g.steps.last(where: { $0.t <= t }) else { return nil }
        if case .text(let s) = step.label, s.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        let fadeIn = min(1, (t - g.start) / 0.08)
        let fadeOut = min(1, (fadeEnd - t) / 0.25)
        return (step.label, max(0, min(fadeIn, fadeOut)))
    }

    // MARK: Classifying key presses

    enum Kind: Equatable {
        case text(String)
        case backspace
        /// Key caps to show; `shortcut` = held with ⌘, ⌃ or ⌥.
        case combo([String], shortcut: Bool)
    }

    static let specialKeys: [Int: String] = [
        36: "↩", 76: "⌤", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦", 53: "⎋",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    static func kind(of key: CursorRecording.Key) -> Kind? {
        let mods = KeyMods(rawValue: key.mods)
        if mods.isDisjoint(with: [.command, .control]) {
            // ⌥ alone still types (@, €, [ … on many layouts), so it counts as text.
            if key.code == 51 && !mods.contains(.option) { return .backspace }
            if key.code == 49 { return .text(" ") }
            if specialKeys[key.code] == nil, let c = printable(key.chars) { return .text(c) }
        }
        let name: String
        if let special = specialKeys[key.code] {
            name = special
        } else if let base = printable(key.base) {
            let upper = base.uppercased()
            name = upper.count == base.count ? upper : base
        } else {
            return nil
        }
        return .combo(mods.symbols + [name], shortcut: !mods.isDisjoint(with: [.command, .control, .option]))
    }

    /// The string if it is visible text (not a control or function-key character).
    private static func printable(_ s: String) -> String? {
        guard !s.isEmpty, s.unicodeScalars.allSatisfy({
            $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value)
        }) else { return nil }
        return s
    }

    private static func tail(_ s: String) -> String {
        s.count > 40 ? "…" + s.suffix(39) : s
    }
}
