import AppKit
import SwiftUI

private enum Lane {
    static let ruler: CGFloat = 22
    static let main: CGFloat = 78
    static let gap: CGFloat = 6
    static let segment: CGFloat = 26
    static let keys: CGFloat = 22
    static var mainTop: CGFloat { ruler }
    static var zoomTop: CGFloat { ruler + main + gap }
    static var captionTop: CGFloat { zoomTop + segment + 4 }
    static var keysTop: CGFloat { captionTop + segment + 4 }
    /// The keystroke lane only shows when keys were recorded.
    static func total(hasKeys: Bool) -> CGFloat { (hasKeys ? keysTop + keys : captionTop + segment) + 6 }
}

struct TimelinePanel: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                LegendDot(color: .red, label: "Cut")
                LegendDot(color: .yellow, label: "Pause (not cut yet)")
                LegendDot(color: .blue, label: "Zoom")
                LegendDot(color: .purple, label: "Caption")
                if hasKeys { LegendDot(color: .teal, label: "Keys") }
                Spacer()
                Text("Drag on the waveform to select · ⌫ cut · Z zoom · C caption" + (hasKeys ? " · K hide keys" : "") + " · Space play")
                    .font(.caption).foregroundStyle(.secondary)
                Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
                Slider(value: $model.timelineZoom, in: 1...12)
                    .frame(width: 110)
                    .controlSize(.small)
                Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)

            GeometryReader { geo in
                ScrollView(.horizontal, showsIndicators: model.timelineZoom > 1) {
                    TimelineCanvas(model: model, width: max(200, (geo.size.width - 28) * model.timelineZoom))
                        .padding(.horizontal, 14)
                }
            }
            .frame(height: Lane.total(hasKeys: hasKeys) + 8)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private var hasKeys: Bool { !model.keyGroups.isEmpty }
}

private struct LegendDot: View {
    let color: Color
    let label: String
    var body: some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.7)).frame(width: 10, height: 10)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Canvas

private struct TimelineCanvas: View {
    @ObservedObject var model: EditorModel
    let width: CGFloat

    private enum DragKind {
        case scrub
        case select(anchor: Double)
        case moveZoom(UUID, TimeRange, grab: Double)
        case resizeZoom(UUID, TimeRange, leftEdge: Bool)
        case moveCaption(UUID, TimeRange, grab: Double)
        case resizeCaption(UUID, TimeRange, leftEdge: Bool)
        case tapKeys(Int?)
        case tapLane
    }

    private struct DragState {
        var kind: DragKind
        var before: Project
        var moved = false
    }

    @State private var drag: DragState?

    private var duration: Double { max(0.01, model.project.duration) }
    private var hasKeys: Bool { !model.keyGroups.isEmpty }
    private var total: CGFloat { Lane.total(hasKeys: hasKeys) }
    private func x(_ t: Double) -> CGFloat { CGFloat(t / duration) * width }
    private func time(_ x: CGFloat) -> Double { min(max(0, Double(x / width) * duration), duration) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RulerView(duration: duration, width: width)
                .frame(width: width, height: Lane.ruler)

            WaveformView(levels: model.analysis?.levelsDB ?? [], duration: duration, width: width,
                         analyzing: model.analyzing)
                .equatable()
                .frame(width: width, height: Lane.main)
                .offset(y: Lane.mainTop)

            overlays
                .frame(width: width, height: Lane.main)
                .offset(y: Lane.mainTop)

            laneBackground.offset(y: Lane.zoomTop)
            ForEach(model.project.zooms) { z in
                SegmentBlock(color: .blue, selected: model.selection == .zoom(z.id),
                             icon: "plus.magnifyingglass", text: String(format: "%.1f×", z.scale) + (z.followCursor ? " · follows cursor" : ""))
                    .frame(width: max(4, x(z.end) - x(z.start)), height: Lane.segment)
                    .offset(x: x(z.start), y: Lane.zoomTop)
            }

            laneBackground.offset(y: Lane.captionTop)
            ForEach(model.project.captions) { c in
                SegmentBlock(color: .purple, selected: model.selection == .caption(c.id),
                             icon: nil, text: c.text.isEmpty ? "…" : c.text)
                    .frame(width: max(4, x(c.end) - x(c.start)), height: Lane.segment)
                    .offset(x: x(c.start), y: Lane.captionTop)
            }

            if hasKeys {
                lane(height: Lane.keys).offset(y: Lane.keysTop)
                keysLane
                    .frame(width: width, height: Lane.keys)
                    .offset(y: Lane.keysTop)
            }

            PlayheadView(clock: model.clock, duration: duration, width: width, height: total)
                .allowsHitTesting(false)
        }
        .frame(width: width, height: total, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged(dragChanged)
                .onEnded(dragEnded)
        )
        .onContinuousHover { phase in
            switch phase {
            case .active(let p):
                if case .some(.resize) = hit(p) { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
            case .ended:
                NSCursor.arrow.set()
            }
        }
    }

    private var laneBackground: some View { lane(height: Lane.segment) }

    private func lane(height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Color.primary.opacity(0.05))
            .frame(width: width, height: height)
    }

    /// Where each keystroke entry sits in the keys lane: from its first key, at
    /// least wide enough for a short label, but never over the next entry.
    private func keyChips() -> [(group: KeyGroup, minX: CGFloat, maxX: CGFloat)] {
        let groups = model.keyGroups
        return groups.indices.map { i in
            let g = groups[i]
            let a = x(g.start)
            let next = i + 1 < groups.count ? x(groups[i + 1].start) - 2 : width
            let wanted = max(x(g.end) - a, CGFloat(min(g.label.plain.count, 14)) * 6.5 + 12)
            return (g, a, max(a + 6, min(a + wanted, next)))
        }
    }

    /// Keystroke entries (teal) and hidden ones (grey, hatched).
    private var keysLane: some View {
        let chips = keyChips()
        let hidden = model.project.hiddenKeys
        let states = chips.map { model.visibility(of: $0.group) }
        let selectedID: Int? = { if case .keyGroup(let id) = model.selection { return id }; return nil }()
        let duration = self.duration, width = self.width
        return Canvas { ctx, size in
            for r in hidden {
                let rect = CGRect(x: CGFloat(r.start / duration) * width, y: 0,
                                  width: max(1, CGFloat(r.duration / duration) * width), height: size.height)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.gray.opacity(0.25)))
                ctx.drawLayer { layer in
                    layer.clip(to: Path(rect))
                    var hatch = Path()
                    var xx = rect.minX - rect.height
                    while xx < rect.maxX {
                        hatch.move(to: CGPoint(x: xx, y: rect.maxY))
                        hatch.addLine(to: CGPoint(x: xx + rect.height, y: rect.minY))
                        xx += 6
                    }
                    layer.stroke(hatch, with: .color(.gray.opacity(0.5)), lineWidth: 1)
                }
            }
            for (chip, state) in zip(chips, states) {
                let rect = CGRect(x: chip.minX, y: 3, width: chip.maxX - chip.minX, height: size.height - 6)
                let shape = Path(roundedRect: rect, cornerRadius: 4)
                let isHidden = state == .hidden
                ctx.fill(shape, with: .color(isHidden ? .gray.opacity(0.35) : .teal.opacity(0.6)))
                if chip.group.id == selectedID {
                    ctx.stroke(shape, with: .color(.white), lineWidth: 1.5)
                }
                guard rect.width > 16 else { continue }
                let text = Text(chip.group.summary(hidden: isHidden))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(isHidden ? 0.6 : 1))
                ctx.drawLayer { layer in
                    layer.clip(to: shape)
                    layer.draw(text, at: CGPoint(x: rect.minX + 4, y: rect.midY), anchor: .leading)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func keyGroup(at p: CGPoint) -> Int? {
        keyChips().first { p.x >= $0.minX - 2 && p.x <= $0.maxX + 2 }?.group.id
    }

    /// Cuts, pending pauses and the selection, drawn over the waveform.
    private var overlays: some View {
        let cuts = model.project.cuts
        let pauses = model.pendingSilences
        let selection = model.selection
        let width = self.width
        let duration = self.duration
        return Canvas { ctx, size in
            func rect(_ r: TimeRange) -> CGRect {
                CGRect(x: CGFloat(r.start / duration) * width, y: 0,
                       width: max(1, CGFloat(r.duration / duration) * width), height: size.height)
            }
            for p in pauses {
                ctx.fill(Path(rect(p)), with: .color(.yellow.opacity(0.22)))
            }
            for c in cuts {
                let r = rect(c)
                ctx.fill(Path(r), with: .color(Color(white: 0.1).opacity(0.55)))
                ctx.drawLayer { layer in
                    layer.clip(to: Path(r))
                    var hatch = Path()
                    var xx = r.minX - r.height
                    while xx < r.maxX {
                        hatch.move(to: CGPoint(x: xx, y: r.maxY))
                        hatch.addLine(to: CGPoint(x: xx + r.height, y: r.minY))
                        xx += 7
                    }
                    layer.stroke(hatch, with: .color(.red.opacity(0.55)), lineWidth: 1.2)
                }
                let selected = selection == .cut(c)
                ctx.stroke(Path(r.insetBy(dx: 0.5, dy: 0.5)), with: .color(.red.opacity(selected ? 1 : 0.7)),
                           lineWidth: selected ? 2 : 1)
            }
            if case .range(let s) = selection {
                let r = rect(s)
                ctx.fill(Path(r), with: .color(.white.opacity(0.2)))
                ctx.stroke(Path(r.insetBy(dx: 0.5, dy: 0.5)), with: .color(.white.opacity(0.9)), lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: Hit testing

    private enum Hit {
        case zoom(UUID, TimeRange)
        case caption(UUID, TimeRange)
        case resize(isZoom: Bool, UUID, TimeRange, leftEdge: Bool)
    }

    private func hit(_ p: CGPoint) -> Hit? {
        let edge: CGFloat = 6
        if p.y >= Lane.zoomTop && p.y < Lane.zoomTop + Lane.segment {
            for z in model.project.zooms.reversed() {
                let a = x(z.start), b = x(z.end)
                if abs(p.x - a) <= edge { return .resize(isZoom: true, z.id, z.range, leftEdge: true) }
                if abs(p.x - b) <= edge { return .resize(isZoom: true, z.id, z.range, leftEdge: false) }
                if p.x > a && p.x < b { return .zoom(z.id, z.range) }
            }
        } else if p.y >= Lane.captionTop && p.y < Lane.captionTop + Lane.segment {
            for c in model.project.captions.reversed() {
                let a = x(c.start), b = x(c.end)
                if abs(p.x - a) <= edge { return .resize(isZoom: false, c.id, c.range, leftEdge: true) }
                if abs(p.x - b) <= edge { return .resize(isZoom: false, c.id, c.range, leftEdge: false) }
                if p.x > a && p.x < b { return .caption(c.id, c.range) }
            }
        }
        return nil
    }

    // MARK: Gestures

    private func dragChanged(_ value: DragGesture.Value) {
        if drag == nil {
            let p = value.startLocation
            let kind: DragKind
            if p.y < Lane.ruler {
                kind = .scrub
            } else if p.y < Lane.zoomTop - Lane.gap / 2 {
                kind = .select(anchor: time(p.x))
            } else if hasKeys && p.y >= Lane.keysTop - 2 {
                kind = .tapKeys(keyGroup(at: p))
            } else if let h = hit(p) {
                switch h {
                case .zoom(let id, let r): kind = .moveZoom(id, r, grab: time(p.x))
                case .caption(let id, let r): kind = .moveCaption(id, r, grab: time(p.x))
                case .resize(let isZoom, let id, let r, let left):
                    kind = isZoom ? .resizeZoom(id, r, leftEdge: left) : .resizeCaption(id, r, leftEdge: left)
                }
            } else {
                kind = .tapLane
            }
            drag = DragState(kind: kind, before: model.project)
            if case .scrub = kind { model.player.pause(); model.seek(source: time(p.x)) }
        }
        guard var state = drag else { return }
        let moved = abs(value.translation.width) > 3 || abs(value.translation.height) > 3
        if moved { state.moved = true }
        let t = time(value.location.x)
        let minLen = 0.25

        switch state.kind {
        case .scrub:
            model.seek(source: t)
        case .select(let anchor):
            if state.moved {
                model.selection = .range(TimeRange(start: min(anchor, t), end: max(anchor, t)))
            }
        case .moveZoom(let id, let r, let grab), .moveCaption(let id, let r, let grab):
            guard state.moved else { break }
            let start = min(max(0, r.start + (t - grab)), duration - r.duration)
            let nr = TimeRange(start: start, end: start + r.duration)
            if case .moveZoom = state.kind { model.setZoomRange(id, nr) } else { model.setCaptionRange(id, nr) }
        case .resizeZoom(let id, let r, let left), .resizeCaption(let id, let r, let left):
            guard state.moved else { break }
            let nr = left
                ? TimeRange(start: min(t, r.end - minLen), end: r.end)
                : TimeRange(start: r.start, end: max(t, r.start + minLen))
            if case .resizeZoom = state.kind { model.setZoomRange(id, nr) } else { model.setCaptionRange(id, nr) }
        case .tapLane, .tapKeys:
            break
        }
        drag = state
    }

    private func dragEnded(_ value: DragGesture.Value) {
        guard let state = drag else { return }
        drag = nil
        let t = time(value.location.x)
        if !state.moved {
            // A click.
            switch state.kind {
            case .scrub:
                break
            case .select:
                if let cut = model.project.cuts.first(where: { $0.contains(t) }) {
                    model.select(.cut(cut))
                } else {
                    model.selection = .none
                    model.seek(source: t)
                }
            case .moveZoom(let id, _, _), .resizeZoom(let id, _, _):
                model.select(.zoom(id))
            case .moveCaption(let id, _, _), .resizeCaption(let id, _, _):
                model.select(.caption(id))
                model.seek(source: model.project.captions.first { $0.id == id }?.start ?? t)
            case .tapKeys(let id?):
                model.select(.keyGroup(id))
                model.seek(source: model.keyGroups[id].start)
            case .tapLane, .tapKeys(nil):
                model.selection = .none
                model.seek(source: t)
            }
            return
        }
        switch state.kind {
        case .moveZoom(let id, _, _), .resizeZoom(let id, _, _):
            model.registerUndo(before: state.before, name: "Adjust Zoom")
            model.select(.zoom(id))
        case .moveCaption(let id, _, _), .resizeCaption(let id, _, _):
            model.registerUndo(before: state.before, name: "Adjust Caption")
            model.select(.caption(id))
        case .select:
            if case .range(let r) = model.selection { model.seek(source: r.start) }
        default:
            break
        }
    }
}

// MARK: - Pieces

private struct SegmentBlock: View {
    let color: Color
    let selected: Bool
    let icon: String?
    let text: String

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 5)
                .fill(color.opacity(selected ? 0.85 : 0.55))
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(selected ? Color.white : color.opacity(0.9), lineWidth: selected ? 2 : 1)
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.caption2) }
                Text(text).font(.caption).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
        }
        .clipped()
    }
}

private struct RulerView: View {
    let duration: Double
    let width: CGFloat

    var body: some View {
        Canvas { ctx, size in
            let pps = Double(width) / duration
            let steps: [Double] = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
            let major = steps.first { $0 * pps >= 70 } ?? 600
            let minor = major / 5
            var i = 0
            while Double(i) * minor <= duration + 0.0001 {
                let t = (Double(i) * minor * 1000).rounded() / 1000
                let xx = CGFloat(t * pps)
                let isMajor = i % 5 == 0
                i += 1
                var p = Path()
                p.move(to: CGPoint(x: xx, y: size.height))
                p.addLine(to: CGPoint(x: xx, y: size.height - (isMajor ? 8 : 4)))
                ctx.stroke(p, with: .color(.secondary.opacity(isMajor ? 0.8 : 0.4)), lineWidth: 1)
                if isMajor {
                    let label = major < 1 ? String(format: "%.1fs", t) : formatTime(t.rounded())
                    ctx.draw(Text(label).font(.system(size: 9.5)).foregroundStyle(.secondary),
                             at: CGPoint(x: xx + 3, y: 2), anchor: .topLeading)
                }
            }
        }
    }
}

private struct WaveformView: View, Equatable {
    let levels: [Float]
    let duration: Double
    let width: CGFloat
    let analyzing: Bool

    static func == (a: Self, b: Self) -> Bool {
        a.levels.count == b.levels.count && a.duration == b.duration && a.width == b.width && a.analyzing == b.analyzing
    }

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 5),
                     with: .color(Color(white: 0.16)))
            guard !levels.isEmpty else { return }
            let framesPerSecond = AudioAnalysis.frameRate
            let column: CGFloat = 2
            let mid = size.height / 2
            var path = Path()
            var xx: CGFloat = 0
            while xx < size.width {
                let t0 = Double(xx / width) * duration
                let t1 = Double((xx + column) / width) * duration
                let i0 = max(0, Int(t0 * framesPerSecond))
                let i1 = min(levels.count, max(i0 + 1, Int(t1 * framesPerSecond)))
                var peak: Float = -100
                if i0 < levels.count {
                    for i in i0..<i1 { peak = max(peak, levels[i]) }
                }
                let norm = CGFloat(min(max((peak + 60) / 55, 0), 1))
                let h = max(1, norm * (size.height - 8))
                path.addRect(CGRect(x: xx, y: mid - h / 2, width: column * 0.7, height: h))
                xx += column
            }
            ctx.fill(path, with: .color(Color(red: 0.45, green: 0.75, blue: 1.0).opacity(0.85)))
        }
        .overlay {
            if analyzing && levels.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Analysing audio…").font(.caption).foregroundStyle(.secondary)
                }
            } else if levels.isEmpty {
                Text("No audio in this recording").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PlayheadView: View {
    @ObservedObject var clock: PlaybackClock
    let duration: Double
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let xx = CGFloat(clock.sourceTime / duration) * width
        ZStack(alignment: .top) {
            Rectangle().fill(Color.white).frame(width: 1.5, height: height)
            Triangle().fill(Color.white).frame(width: 11, height: 8)
        }
        .shadow(color: .black.opacity(0.4), radius: 1)
        .offset(x: xx - 5.5)
        .frame(width: 11, height: height)
    }

    private struct Triangle: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.closeSubpath()
            return p
        }
    }
}
