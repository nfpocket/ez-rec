import CoreGraphics
import Foundation

/// Raw mouse and keyboard data captured while recording. Positions are
/// normalised to the recorded display (0...1, top-left origin); times are
/// seconds relative to the first video frame.
struct CursorRecording: Codable {
    struct Sample: Codable { var t: Double; var x: Double; var y: Double }
    struct Click: Codable { var t: Double; var x: Double; var y: Double; var right: Bool = false }
    /// One scroll-wheel / trackpad step. Positive `dy` scrolls up, positive `dx` left (AppKit's convention).
    struct Scroll: Codable { var t: Double; var dx: Double; var dy: Double }
    /// One key press. `mods` is a `KeyMods` bit mask, `chars` the typed text and
    /// `base` the key without modifiers (except ⇧), as AppKit reports them.
    struct Key: Codable { var t: Double; var code: Int; var mods: Int; var chars: String; var base: String }

    /// Size of the recorded display in points (used to keep the cursor at a
    /// sensible physical size regardless of video resolution).
    var displayPointWidth: Double
    var displayPointHeight: Double
    var samples: [Sample]
    var clicks: [Click]
    var scrolls: [Scroll] = []
    var keys: [Key] = []
}

extension CursorRecording {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(displayPointWidth: try c.decode(Double.self, forKey: .displayPointWidth),
                  displayPointHeight: try c.decode(Double.self, forKey: .displayPointHeight),
                  samples: c.value(.samples, or: []),
                  clicks: c.value(.clicks, or: []))
        scrolls = c.value(.scrolls, or: [])
        keys = c.value(.keys, or: [])
    }
}

/// Smoothed, pre-computed cursor and camera paths. Immutable and thread safe,
/// so it can be read from the video compositor's render threads.
final class CursorPath: @unchecked Sendable {
    static let rate = 240.0

    let startTime: Double
    private let xs: [Double]
    private let ys: [Double]
    /// Camera paths per follow-speed level, computed lazily (render threads may ask).
    private var cameraCache: [Int: (xs: [Double], ys: [Double])] = [:]
    private let cameraLock = NSLock()
    static let followLevels = 20
    let clicks: [CursorRecording.Click]
    let scrolls: [CursorRecording.Scroll]
    let isEmpty: Bool

    init(recording: CursorRecording?, smoothing: Double, duration: Double) {
        let samples = (recording?.samples ?? []).sorted { $0.t < $1.t }
        clicks = (recording?.clicks ?? []).sorted { $0.t < $1.t }
        scrolls = (recording?.scrolls ?? []).sorted { $0.t < $1.t }
        isEmpty = samples.isEmpty

        let t0 = min(0, samples.first?.t ?? 0)
        let t1 = max(duration, samples.last?.t ?? duration) + 0.5
        let count = max(2, Int(((t1 - t0) * Self.rate).rounded(.up)) + 1)
        startTime = t0

        // 1. Resample the (irregular) raw samples on a fixed grid.
        var rawX = [Double](repeating: 0.5, count: count)
        var rawY = [Double](repeating: 0.5, count: count)
        if !samples.isEmpty {
            var j = 0
            for i in 0..<count {
                let t = t0 + Double(i) / Self.rate
                while j + 1 < samples.count && samples[j + 1].t <= t { j += 1 }
                let a = samples[j]
                if j + 1 < samples.count, t > a.t {
                    let b = samples[j + 1]
                    let f = (t - a.t) / max(1e-6, b.t - a.t)
                    rawX[i] = a.x + (b.x - a.x) * f
                    rawY[i] = a.y + (b.y - a.y) * f
                } else {
                    rawX[i] = a.x
                    rawY[i] = a.y
                }
            }
        }

        // 2. Zero-phase spring smoothing (forward + backward pass) so the
        //    cursor glides without lagging behind what was clicked.
        let s = min(max(smoothing, 0), 1)
        let omega = 70.0 * pow(0.1, s)          // 70 rad/s (crisp) ... 7 rad/s (floaty)
        var sx = Self.zeroPhaseSpring(rawX, omega: omega)
        var sy = Self.zeroPhaseSpring(rawY, omega: omega)

        // 3. Pull the smoothed path back onto the real position around clicks,
        //    so the pointer is exactly on target when something gets clicked.
        let window = 0.18
        for c in clicks {
            let lo = max(0, Int(((c.t - window) - t0) * Self.rate))
            let hi = min(count - 1, Int(((c.t + window) - t0) * Self.rate))
            if lo > hi { continue }
            for i in lo...hi {
                let t = t0 + Double(i) / Self.rate
                let d = abs(t - c.t) / window
                let w = Self.smoothstep(1 - d)
                sx[i] += (rawX[i] - sx[i]) * w
                sy[i] += (rawY[i] - sy[i]) * w
            }
        }
        xs = sx
        ys = sy
    }

    // MARK: Queries

    func position(at t: Double) -> CGPoint { sample(xs, ys, t) }

    /// Where a cursor-following zoom looks. `follow` 0 = calm and lazy,
    /// 1 = snaps to the pointer.
    func camera(at t: Double, follow: Double) -> CGPoint {
        let level = Int((min(max(follow, 0), 1) * Double(Self.followLevels)).rounded())
        let path = cameraPath(level: level)
        return sample(path.xs, path.ys, t)
    }

    /// Spring stiffness for a follow level: ~1.2 rad/s (very calm) … 30 rad/s (snappy).
    static func cameraOmega(follow: Double) -> Double { 1.2 * pow(25, min(max(follow, 0), 1)) }

    private func cameraPath(level: Int) -> (xs: [Double], ys: [Double]) {
        cameraLock.lock(); defer { cameraLock.unlock() }
        if let cached = cameraCache[level] { return cached }
        let omega = Self.cameraOmega(follow: Double(level) / Double(Self.followLevels))
        let path = (xs: Self.zeroPhaseSpring(xs, omega: omega), ys: Self.zeroPhaseSpring(ys, omega: omega))
        cameraCache[level] = path
        return path
    }

    /// Clicks whose ripple animation is visible at time t, with progress 0...1.
    func activeRipples(at t: Double, duration: Double = 0.5) -> [(click: CursorRecording.Click, progress: Double)] {
        var result: [(CursorRecording.Click, Double)] = []
        guard !clicks.isEmpty else { return [] }
        // Binary search for the first click after t - duration
        var lo = 0, hi = clicks.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if clicks[mid].t < t - duration { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        while i < clicks.count && clicks[i].t <= t {
            result.append((clicks[i], (t - clicks[i].t) / duration))
            i += 1
        }
        return result
    }

    /// Scale factor for a short "press" animation around clicks (1 = no effect).
    func pressScale(at t: Double) -> Double {
        var bump = 0.0
        for (click, _) in activeRipples(at: t + 0.06, duration: 0.36) {
            let d = t - click.t   // -0.06 ... 0.3
            let v: Double
            if d < 0 { v = 1 + d / 0.06 } else { v = max(0, 1 - d / 0.3) }
            bump = max(bump, Self.smoothstep(v))
        }
        return 1 - 0.16 * bump
    }

    enum ScrollDirection: Hashable { case up, down, left, right }

    /// The scroll badge at time t: which way is being scrolled and how visible
    /// the badge is (0...1, fading in on the first step and out after the last).
    func scroll(at t: Double) -> (direction: ScrollDirection, strength: Double)? {
        // Last scroll step at or before t.
        var lo = 0, hi = scrolls.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if scrolls[mid].t <= t { lo = mid + 1 } else { hi = mid }
        }
        let i = lo - 1
        guard i >= 0 else { return nil }
        let age = t - scrolls[i].t
        let fadeOut = 1 - Self.smoothstep((age - 0.2) / 0.35)
        guard fadeOut > 0.001 else { return nil }

        // Direction from the last fraction of a second; fade in where a burst starts.
        var dx = 0.0, dy = 0.0
        var j = i
        while j >= 0 && scrolls[j].t > t - 0.35 {
            dx += scrolls[j].dx; dy += scrolls[j].dy
            j -= 1
        }
        if dx == 0 && dy == 0 { dx = scrolls[i].dx; dy = scrolls[i].dy }
        var first = i
        while first > 0 && scrolls[first].t - scrolls[first - 1].t < 0.4 && scrolls[first - 1].t > t - 0.3 { first -= 1 }
        let burstStarts = first == 0 || scrolls[first].t - scrolls[first - 1].t >= 0.4
        let fadeIn = burstStarts ? Self.smoothstep((t - scrolls[first].t) / 0.1) : 1

        let direction: ScrollDirection = abs(dy) >= abs(dx) ? (dy > 0 ? .up : .down) : (dx > 0 ? .left : .right)
        return (direction, min(fadeIn, fadeOut))
    }

    // MARK: Helpers

    private func sample(_ ax: [Double], _ ay: [Double], _ t: Double) -> CGPoint {
        let f = (t - startTime) * Self.rate
        if f <= 0 { return CGPoint(x: ax[0], y: ay[0]) }
        let i = Int(f)
        if i >= ax.count - 1 { return CGPoint(x: ax[ax.count - 1], y: ay[ay.count - 1]) }
        let frac = f - Double(i)
        return CGPoint(x: ax[i] + (ax[i + 1] - ax[i]) * frac,
                       y: ay[i] + (ay[i + 1] - ay[i]) * frac)
    }

    static func smoothstep(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c * c * (3 - 2 * c)
    }

    private static func spring(_ input: [Double], omega: Double) -> [Double] {
        guard let first = input.first else { return input }
        let dt = 1.0 / rate
        var out = input
        var x = first
        var v = 0.0
        // Critically damped spring, integrated with small sub-steps for stability.
        let sub = max(1, Int((omega * dt / 0.2).rounded(.up)))
        let h = dt / Double(sub)
        for i in input.indices {
            let target = input[i]
            for _ in 0..<sub {
                let a = omega * omega * (target - x) - 2 * omega * v
                v += a * h
                x += v * h
            }
            out[i] = x
        }
        return out
    }

    private static func zeroPhaseSpring(_ input: [Double], omega: Double) -> [Double] {
        let forward = spring(input, omega: omega)
        return Array(spring(Array(forward.reversed()), omega: omega).reversed())
    }
}
