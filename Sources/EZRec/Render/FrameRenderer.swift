import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Everything the renderer needs to draw a frame. Immutable snapshot.
struct RenderSnapshot: @unchecked Sendable {
    var project: Project
    var path: CursorPath
    var map: EditMap
    var displayPointWidth: Double
    var keys: KeystrokeTrack = .empty
}

/// Thread-safe holder for the current snapshot. The editor swaps snapshots as
/// the user edits; render threads read whatever is current.
final class RenderState: @unchecked Sendable {
    private let lock = NSLock()
    private var current: RenderSnapshot

    init(_ snapshot: RenderSnapshot) { current = snapshot }

    var snapshot: RenderSnapshot {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func update(_ body: (inout RenderSnapshot) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&current)
    }
}

/// Renders one output frame: source frame + smooth cursor + click and scroll
/// effects, then the zoom "camera", then captions and keystrokes.
final class FrameRenderer: @unchecked Sendable {
    let state: RenderState
    let overlays = OverlayCache()
    let highQuality: Bool
    let ciContext: CIContext

    init(state: RenderState, highQuality: Bool) {
        self.state = state
        self.highQuality = highQuality
        self.ciContext = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            .cacheIntermediates: false,
        ])
    }

    func render(source: CIImage, outputTime: Double, outputSize: CGSize) -> CIImage {
        let snap = state.snapshot
        return render(source: source, sourceTime: snap.map.sourceTime(output: outputTime),
                      outputSize: outputSize, snapshot: snap)
    }

    func render(source: CIImage, sourceTime s: Double, outputSize: CGSize, snapshot snap: RenderSnapshot) -> CIImage {
        let srcExtent = source.extent
        let W = srcExtent.width, H = srcExtent.height
        let project = snap.project
        var img = source

        // --- Cursor -------------------------------------------------------
        let style = project.cursor
        if style.visible && !snap.path.isEmpty {
            let p = snap.path.position(at: s)
            let pos = CGPoint(x: srcExtent.minX + p.x * W, y: srcExtent.minY + (1 - p.y) * H)
            let pxPerPoint = W / max(1, snap.displayPointWidth)

            if style.clickEffect {
                let ring = overlays.ripple(style: style, pixelsPerPoint: pxPerPoint)
                for (click, progress) in snap.path.activeRipples(at: s) {
                    let e = 1 - pow(1 - progress, 3)            // ease-out
                    let scale = 0.25 + 0.75 * e
                    let alpha = (1 - progress) * 0.9
                    let cpos = CGPoint(x: srcExtent.minX + click.x * W, y: srcExtent.minY + (1 - click.y) * H)
                    let r = ring
                        .transformed(by: CGAffineTransform(translationX: -ring.extent.midX, y: -ring.extent.midY)
                            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                            .concatenating(CGAffineTransform(translationX: cpos.x, y: cpos.y)))
                    img = Self.fade(r, alpha: alpha).composited(over: img)
                }
            }

            if style.scrollEffect, let scroll = snap.path.scroll(at: s), scroll.strength > 0.01 {
                let badge = overlays.scrollBadge(style: style, direction: scroll.direction, pixelsPerPoint: pxPerPoint)
                let center = Self.scrollBadgeCenter(tip: pos, style: style, direction: scroll.direction, time: s,
                                                    pixelsPerPoint: pxPerPoint, bounds: srcExtent)
                let grow = 0.8 + 0.2 * scroll.strength
                let b = badge.transformed(by: CGAffineTransform(translationX: -badge.extent.midX, y: -badge.extent.midY)
                    .concatenating(CGAffineTransform(scaleX: grow, y: grow))
                    .concatenating(CGAffineTransform(translationX: center.x, y: center.y)))
                img = Self.fade(b, alpha: scroll.strength).composited(over: img)
            }

            let cursor = overlays.cursor(style: style, pixelsPerPoint: pxPerPoint)
            let press = style.clickEffect ? snap.path.pressScale(at: s) : 1
            let c = cursor.image.transformed(by:
                CGAffineTransform(translationX: -cursor.hotspot.x, y: -cursor.hotspot.y)
                    .concatenating(CGAffineTransform(scaleX: press, y: press))
                    .concatenating(CGAffineTransform(translationX: pos.x, y: pos.y)))
            img = c.composited(over: img)
        }
        img = img.cropped(to: srcExtent)

        // --- Zoom camera --------------------------------------------------
        let view = Self.viewRect(at: s, snapshot: snap, sourceExtent: srcExtent)
        let outRect = CGRect(origin: .zero, size: outputSize)
        let scale = min(outputSize.width / view.width, outputSize.height / view.height)
        let offsetX = (outputSize.width - view.width * scale) / 2
        let offsetY = (outputSize.height - view.height * scale) / 2

        // Clamp to extent (edge pixels repeat outwards) so resampling never pulls
        // in transparent pixels, which would show up as dark lines on the edges.
        var framed = img.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -view.minX, y: -view.minY))
        if highQuality && scale < 0.98 {
            let f = CIFilter.lanczosScaleTransform()
            f.inputImage = framed
            f.scale = Float(scale)
            f.aspectRatio = 1
            framed = (f.outputImage ?? framed).transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))
        } else {
            framed = framed.transformed(by: CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY)))
        }
        framed = framed.cropped(to: outRect)

        // --- Captions -----------------------------------------------------
        var captionRect: CGRect?
        if project.captionStyle.enabled,
           let caption = project.captions.first(where: { s >= $0.start && s < $0.end }),
           !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fontSize = outputSize.height * 0.04 * project.captionStyle.fontScale
            let bubble = overlays.caption(text: caption.text, fontSize: fontSize, maxWidth: outputSize.width * 0.82)
            let margin = outputSize.height * 0.06
            let x = (outputSize.width - bubble.extent.width) / 2
            let y = project.captionStyle.position == .bottom
                ? margin
                : outputSize.height - margin - bubble.extent.height
            // Gentle fade in/out
            let fadeIn = min(1, (s - caption.start) / 0.12)
            let fadeOut = min(1, (caption.end - s) / 0.12)
            let positioned = bubble.transformed(by: CGAffineTransform(translationX: x.rounded(), y: y.rounded()))
            framed = Self.fade(positioned, alpha: max(0, min(fadeIn, fadeOut))).composited(over: framed)
            captionRect = positioned.extent
        }

        // --- Keystrokes ---------------------------------------------------
        let keyStyle = project.keys
        if keyStyle.enabled, let shown = snap.keys.label(at: s) {
            let fontSize = outputSize.height * 0.032 * keyStyle.scale
            var bubble = overlays.keys(shown.label, fontSize: fontSize)
            let maxWidth = outputSize.width * 0.9
            if bubble.extent.width > maxWidth {
                let k = maxWidth / bubble.extent.width
                bubble = bubble.transformed(by: CGAffineTransform(scaleX: k, y: k))
            }
            let size = bubble.extent.size
            let margin = outputSize.height * 0.06
            let gap = outputSize.height * 0.015
            var y = keyStyle.position == .bottom ? margin : outputSize.height - margin - size.height
            // Stack next to a caption on the same edge instead of covering it.
            if let r = captionRect, project.captionStyle.position == keyStyle.position {
                y = keyStyle.position == .bottom ? r.maxY + gap : r.minY - gap - size.height
            }
            let x = (outputSize.width - size.width) / 2
            let positioned = bubble.transformed(by: CGAffineTransform(
                translationX: (x - bubble.extent.minX).rounded(), y: (y - bubble.extent.minY).rounded()))
            framed = Self.fade(positioned, alpha: shown.alpha).composited(over: framed)
        }

        return framed.composited(over: CIImage(color: CIColor.black).cropped(to: outRect)).cropped(to: outRect)
    }

    /// The part of the source frame that is visible at source time `s`.
    static func viewRect(at s: Double, snapshot snap: RenderSnapshot, sourceExtent: CGRect) -> CGRect {
        let W = sourceExtent.width, H = sourceExtent.height
        var bestP = 0.0
        var best: ZoomSegment?
        for z in snap.project.zooms where s > z.start && s < z.end {
            let T = min(0.65, (z.end - z.start) / 2)
            let p = ease((s - z.start) / T) * ease((z.end - s) / T)
            if p > bestP { bestP = p; best = z }
        }
        guard let z = best, bestP > 0.0001, z.scale > 1.001 else { return sourceExtent }

        let focus: CGPoint = z.followCursor && !snap.path.isEmpty
            ? snap.path.camera(at: s, follow: z.followSpeed)
            : CGPoint(x: z.focusX, y: z.focusY)
        let vw = W / z.scale, vh = H / z.scale
        var cx = focus.x * W
        var cy = (1 - focus.y) * H
        cx = min(max(cx, vw / 2), W - vw / 2)
        cy = min(max(cy, vh / 2), H - vh / 2)
        let target = CGRect(x: sourceExtent.minX + cx - vw / 2, y: sourceExtent.minY + cy - vh / 2, width: vw, height: vh)
        return lerp(sourceExtent, target, bestP)
    }

    /// Where the scroll badge sits: beside the pointer (left of it near the right
    /// edge), bobbing gently in the scroll direction. Source pixels, y up.
    static func scrollBadgeCenter(tip: CGPoint, style: CursorStyle, direction: CursorPath.ScrollDirection,
                                  time: Double, pixelsPerPoint: Double, bounds: CGRect) -> CGPoint {
        let k = style.size
        let vertical = direction == .up || direction == .down
        let halfWidth = (vertical ? OverlayCache.scrollBadgeShort : OverlayCache.scrollBadgeLong) / 2 * k
        let shapeRight: Double, shapeMidY: Double
        switch style.shape {
        case .arrow: shapeRight = 12.4 * k; shapeMidY = 10 * k
        case .dot: shapeRight = 8 * k; shapeMidY = 0
        case .ring: shapeRight = 11.5 * k; shapeMidY = 0
        }
        // Points relative to the tip, y down.
        var dx = shapeRight + 5 * k + halfWidth
        if tip.x + (dx + halfWidth) * pixelsPerPoint > bounds.maxX {
            dx = -((style.shape == .arrow ? 0 : shapeRight) + 5 * k + halfWidth)
        }
        let bob = sin(time * 2 * .pi * 2.2) * 1.2 * k
        var dy = shapeMidY
        switch direction {
        case .up: dy -= bob
        case .down: dy += bob
        case .left: dx -= bob
        case .right: dx += bob
        }
        return CGPoint(x: tip.x + dx * pixelsPerPoint, y: tip.y - dy * pixelsPerPoint)
    }

    static func ease(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    private static func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t,
               y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t,
               height: a.height + (b.height - a.height) * t)
    }

    private static func fade(_ image: CIImage, alpha: Double) -> CIImage {
        if alpha >= 0.999 { return image }
        let a = CGFloat(max(0, alpha))
        // CIColorMatrix works on un-premultiplied colour, so scaling alpha alone fades uniformly.
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: a),
        ])
    }
}
