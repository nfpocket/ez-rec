import AppKit
import CoreImage
import CoreText

/// Draws (and caches) the bitmaps composited on top of the video: the custom
/// cursor, click ripples, the scroll badge, caption and keystroke bubbles.
/// Safe to use from render threads.
final class OverlayCache: @unchecked Sendable {
    struct CursorImage {
        let image: CIImage
        /// Hotspot in image coordinates (bottom-left origin).
        let hotspot: CGPoint
    }

    private struct CursorKey: Hashable {
        let shape: CursorShape
        let color: RGBA
        let size: Double
        let highlight: Bool
        let scale: Double
    }

    private struct RippleKey: Hashable {
        let color: RGBA
        let size: Double
        let scale: Double
    }

    private struct CaptionKey: Hashable {
        let text: String
        let fontSize: Double
        let maxWidth: Double
    }

    private struct ScrollKey: Hashable {
        let color: RGBA
        let size: Double
        let direction: CursorPath.ScrollDirection
        let scale: Double
    }

    private struct KeysKey: Hashable {
        let label: KeyLabel
        let fontSize: Double
    }

    private let lock = NSLock()
    private var cursorCache: [CursorKey: CursorImage] = [:]
    private var rippleCache: [RippleKey: CIImage] = [:]
    private var captionCache: [CaptionKey: CIImage] = [:]
    private var scrollCache: [ScrollKey: CIImage] = [:]
    private var keysCache: [KeysKey: CIImage] = [:]

    // MARK: Cursor

    func cursor(style: CursorStyle, pixelsPerPoint: Double) -> CursorImage {
        let key = CursorKey(shape: style.shape, color: style.color, size: style.size,
                            highlight: style.highlight, scale: (pixelsPerPoint * 100).rounded() / 100)
        lock.lock(); defer { lock.unlock() }
        if let cached = cursorCache[key] { return cached }
        if cursorCache.count > 16 { cursorCache.removeAll() }
        let img = Self.drawCursor(style: style, scale: key.scale)
        cursorCache[key] = img
        return img
    }

    private static func drawCursor(style: CursorStyle, scale: Double) -> CursorImage {
        let k = style.size                          // size multiplier
        let haloRadius = style.highlight ? 15.0 * k : 0
        let shapeExtent: Double
        switch style.shape {
        case .arrow: shapeExtent = 21 * k
        case .dot: shapeExtent = 8 * k
        case .ring: shapeExtent = 12 * k
        }
        let half = max(haloRadius, shapeExtent) + 6 * k   // points, square canvas centred on hotspot
        let px = Int((2 * half * scale).rounded(.up))
        guard let ctx = makeContext(width: px, height: px) else {
            return CursorImage(image: CIImage.empty(), hotspot: .zero)
        }
        // Work in points with a y-down coordinate system centred on the hotspot.
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: half, y: half)
        ctx.scaleBy(x: 1, y: -1)

        let color = style.color.cgColor
        let white = CGColor(gray: 1, alpha: 1)
        let isLight = (style.color.r * 0.3 + style.color.g * 0.59 + style.color.b * 0.11) > 0.8
        let outline = isLight ? CGColor(gray: 0.1, alpha: 1) : white

        if style.highlight {
            let r = haloRadius
            ctx.setFillColor(style.color.withAlpha(0.22).cgColor)
            ctx.fillEllipse(in: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
        }

        // Shadow parameters are specified in device pixels, not in the CTM's units.
        ctx.setShadow(offset: CGSize(width: 0, height: -1.2 * k * scale), blur: 3 * k * scale,
                      color: CGColor(gray: 0, alpha: 0.38))
        switch style.shape {
        case .arrow:
            let pts: [CGPoint] = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 17.2), CGPoint(x: 4.1, y: 13.3),
                CGPoint(x: 6.9, y: 19.7), CGPoint(x: 9.7, y: 18.5), CGPoint(x: 6.9, y: 12.2),
                CGPoint(x: 12.4, y: 12.2),
            ].map { CGPoint(x: $0.x * k, y: $0.y * k) }
            let path = CGMutablePath()
            path.addLines(between: pts)
            path.closeSubpath()
            ctx.setLineJoin(.round)
            ctx.setLineWidth(1.7 * k)
            ctx.addPath(path)
            ctx.setStrokeColor(outline)
            ctx.setFillColor(color)
            ctx.drawPath(using: .fillStroke)
            // Re-fill without shadow so the stroke sits cleanly on top
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.addPath(path)
            ctx.fillPath()
        case .dot:
            let r = 7.0 * k
            let rect = CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)
            ctx.setFillColor(color)
            ctx.fillEllipse(in: rect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setLineWidth(1.6 * k)
            ctx.setStrokeColor(outline)
            ctx.strokeEllipse(in: rect)
        case .ring:
            let r = 10.0 * k
            let rect = CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)
            ctx.setFillColor(style.color.withAlpha(0.18).cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setLineWidth(3.0 * k)
            ctx.setStrokeColor(color)
            ctx.strokeEllipse(in: rect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setFillColor(color)
            let d = 2.2 * k
            ctx.fillEllipse(in: CGRect(x: -d, y: -d, width: 2 * d, height: 2 * d))
        }

        guard let cg = ctx.makeImage() else { return CursorImage(image: CIImage.empty(), hotspot: .zero) }
        let center = Double(px) / 2
        return CursorImage(image: CIImage(cgImage: cg), hotspot: CGPoint(x: center, y: center))
    }

    // MARK: Click ripple

    /// A ring at its maximum size; scale/fade it per frame. Centred at its extent's midpoint.
    func ripple(style: CursorStyle, pixelsPerPoint: Double) -> CIImage {
        let key = RippleKey(color: style.color, size: style.size, scale: (pixelsPerPoint * 100).rounded() / 100)
        lock.lock(); defer { lock.unlock() }
        if let cached = rippleCache[key] { return cached }
        if rippleCache.count > 16 { rippleCache.removeAll() }
        let r = 24.0 * style.size
        let line = 3.0 * style.size
        let half = r + line
        let px = Int((2 * half * key.scale).rounded(.up))
        guard let ctx = Self.makeContext(width: px, height: px) else { return CIImage.empty() }
        ctx.scaleBy(x: key.scale, y: key.scale)
        ctx.translateBy(x: half, y: half)
        ctx.setStrokeColor(style.color.withAlpha(0.9).cgColor)
        ctx.setLineWidth(line)
        ctx.strokeEllipse(in: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
        ctx.setFillColor(style.color.withAlpha(0.15).cgColor)
        ctx.fillEllipse(in: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
        let img = ctx.makeImage().map { CIImage(cgImage: $0) } ?? CIImage.empty()
        rippleCache[key] = img
        return img
    }

    // MARK: Scroll badge

    /// Badge size in points (times the cursor size), along and across the scroll direction.
    static let scrollBadgeLong = 25.0
    static let scrollBadgeShort = 15.0

    /// A capsule with two chevrons pointing the way the page scrolls. Centred at its extent's midpoint.
    func scrollBadge(style: CursorStyle, direction: CursorPath.ScrollDirection, pixelsPerPoint: Double) -> CIImage {
        let key = ScrollKey(color: style.color, size: style.size, direction: direction,
                            scale: (pixelsPerPoint * 100).rounded() / 100)
        lock.lock(); defer { lock.unlock() }
        if let cached = scrollCache[key] { return cached }
        if scrollCache.count > 16 { scrollCache.removeAll() }
        let img = Self.drawScrollBadge(style: style, direction: direction, scale: key.scale)
        scrollCache[key] = img
        return img
    }

    private static func drawScrollBadge(style: CursorStyle, direction: CursorPath.ScrollDirection, scale: Double) -> CIImage {
        let k = style.size
        let vertical = direction == .up || direction == .down
        let w = (vertical ? scrollBadgeShort : scrollBadgeLong) * k
        let h = (vertical ? scrollBadgeLong : scrollBadgeShort) * k
        let pad = 5 * k
        guard let ctx = makeContext(width: Int(((w + 2 * pad) * scale).rounded(.up)),
                                    height: Int(((h + 2 * pad) * scale).rounded(.up))) else { return CIImage.empty() }
        // Points, y down, origin at the badge centre.
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: w / 2 + pad, y: h / 2 + pad)
        ctx.scaleBy(x: 1, y: -1)

        let isLight = (style.color.r * 0.3 + style.color.g * 0.59 + style.color.b * 0.11) > 0.8
        let ink = isLight ? CGColor(gray: 0.1, alpha: 1) : CGColor(gray: 1, alpha: 1)
        let capsule = CGPath(roundedRect: CGRect(x: -w / 2, y: -h / 2, width: w, height: h),
                             cornerWidth: min(w, h) / 2, cornerHeight: min(w, h) / 2, transform: nil)
        ctx.setShadow(offset: CGSize(width: 0, height: -1.2 * k * scale), blur: 3 * k * scale,
                      color: CGColor(gray: 0, alpha: 0.38))
        ctx.addPath(capsule)
        ctx.setFillColor(style.color.cgColor)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(capsule)
        ctx.setStrokeColor(ink)
        ctx.setLineWidth(1.5 * k)
        ctx.strokePath()

        // Chevrons drawn for "down", then mirrored/swapped into the real direction.
        func place(_ p: CGPoint) -> CGPoint {
            switch direction {
            case .down: return p
            case .up: return CGPoint(x: p.x, y: -p.y)
            case .right: return CGPoint(x: p.y, y: p.x)
            case .left: return CGPoint(x: -p.y, y: p.x)
            }
        }
        ctx.setLineWidth(1.9 * k)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for (offset, alpha) in [(-3.4, 0.5), (3.0, 1.0)] {
            let pts = [CGPoint(x: -4.0, y: -2.0), CGPoint(x: 0, y: 2.0), CGPoint(x: 4.0, y: -2.0)]
                .map { place(CGPoint(x: $0.x * k, y: ($0.y + offset) * k)) }
            ctx.addLines(between: pts)
            ctx.setStrokeColor(ink.copy(alpha: alpha) ?? ink)
            ctx.strokePath()
        }
        return ctx.makeImage().map { CIImage(cgImage: $0) } ?? CIImage.empty()
    }

    // MARK: Keystrokes

    /// Typed text in a bubble, or a shortcut as a row of key caps.
    func keys(_ label: KeyLabel, fontSize: Double) -> CIImage {
        let key = KeysKey(label: label, fontSize: (fontSize * 10).rounded() / 10)
        lock.lock()
        if let cached = keysCache[key] { lock.unlock(); return cached }
        lock.unlock()

        let img = Self.drawKeys(label, fontSize: key.fontSize)

        lock.lock()
        if keysCache.count > 64 { keysCache.removeAll() }
        keysCache[key] = img
        lock.unlock()
        return img
    }

    private static func drawKeys(_ label: KeyLabel, fontSize: Double) -> CIImage {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold) as CTFont
        let white = CGColor(gray: 1, alpha: 1)
        func line(_ s: String, color: CGColor = white) -> (line: CTLine, width: Double, ascent: Double, descent: Double) {
            let attributed = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
            let l = CTLineCreateWithAttributedString(attributed)
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let width = CTLineGetTypographicBounds(l, &ascent, &descent, &leading)
            return (l, width, ascent, descent)
        }
        func draw(_ l: (line: CTLine, width: Double, ascent: Double, descent: Double), in ctx: CGContext, centerX: Double, centerY: Double) {
            ctx.textPosition = CGPoint(x: centerX - l.width / 2, y: centerY - (l.ascent - l.descent) / 2)
            CTLineDraw(l.line, ctx)
        }

        let pad = fontSize * 0.42
        let capHeight = fontSize * 1.6
        switch label {
        case .text(let text):
            let l = line(text)
            let w = Int((l.width + 2 * fontSize * 0.75).rounded(.up))
            let h = Int((capHeight + 2 * pad * 0.6).rounded(.up))
            guard let ctx = makeContext(width: w, height: h) else { return CIImage.empty() }
            let box = CGRect(x: 0, y: 0, width: w, height: h)
            let radius = min(fontSize * 0.55, Double(h) / 2)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.setFillColor(CGColor(gray: 0.04, alpha: 0.78))
            ctx.fillPath()
            draw(l, in: ctx, centerX: box.midX, centerY: box.midY)
            return ctx.makeImage().map { CIImage(cgImage: $0) } ?? CIImage.empty()

        case .combo(let caps, let count):
            let gap = fontSize * 0.3
            let lines = caps.map { line($0) }
            let capWidths = lines.map { max(capHeight, $0.width + fontSize * 0.8) }
            let counter = count > 1 ? line("×\(count)", color: CGColor(gray: 1, alpha: 0.75)) : nil
            var contentWidth = capWidths.reduce(0, +) + gap * Double(max(0, caps.count - 1))
            if let counter { contentWidth += gap * 1.5 + counter.width }
            let w = Int((contentWidth + 2 * pad).rounded(.up))
            let h = Int((capHeight + 2 * pad).rounded(.up))
            guard let ctx = makeContext(width: w, height: h) else { return CIImage.empty() }
            let box = CGRect(x: 0, y: 0, width: w, height: h)
            let radius = min(fontSize * 0.6, Double(h) / 2)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.setFillColor(CGColor(gray: 0.04, alpha: 0.78))
            ctx.fillPath()

            var x = pad
            let capRadius = fontSize * 0.32
            for (l, capWidth) in zip(lines, capWidths) {
                let cap = CGRect(x: x, y: pad, width: capWidth, height: capHeight)
                // A key cap: lighter face with a darker lip at the bottom.
                ctx.addPath(CGPath(roundedRect: cap, cornerWidth: capRadius, cornerHeight: capRadius, transform: nil))
                ctx.setFillColor(CGColor(gray: 1, alpha: 0.1))
                ctx.fillPath()
                let face = CGRect(x: cap.minX, y: cap.minY + fontSize * 0.09, width: cap.width, height: cap.height - fontSize * 0.09)
                ctx.addPath(CGPath(roundedRect: face, cornerWidth: capRadius, cornerHeight: capRadius, transform: nil))
                ctx.setFillColor(CGColor(gray: 1, alpha: 0.16))
                ctx.fillPath()
                ctx.addPath(CGPath(roundedRect: face.insetBy(dx: 0.5, dy: 0.5), cornerWidth: capRadius, cornerHeight: capRadius, transform: nil))
                ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
                ctx.setLineWidth(1)
                ctx.strokePath()
                draw(l, in: ctx, centerX: face.midX, centerY: face.midY)
                x += capWidth + gap
            }
            if let counter {
                draw(counter, in: ctx, centerX: x - gap + gap * 1.5 + counter.width / 2, centerY: box.midY)
            }
            return ctx.makeImage().map { CIImage(cgImage: $0) } ?? CIImage.empty()
        }
    }

    // MARK: Captions

    func caption(text: String, fontSize: Double, maxWidth: Double) -> CIImage {
        let key = CaptionKey(text: text, fontSize: (fontSize * 10).rounded() / 10, maxWidth: maxWidth.rounded())
        lock.lock()
        if let cached = captionCache[key] { lock.unlock(); return cached }
        lock.unlock()

        let img = Self.drawCaption(text: text, fontSize: key.fontSize, maxWidth: key.maxWidth)

        lock.lock()
        if captionCache.count > 64 { captionCache.removeAll() }
        captionCache[key] = img
        lock.unlock()
        return img
    }

    private static func drawCaption(text: String, fontSize: Double, maxWidth: Double) -> CIImage {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold) as CTFont
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(gray: 1, alpha: 1),
            .paragraphStyle: para,
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let padH = fontSize * 0.75
        let padV = fontSize * 0.42
        let textMax = max(50, maxWidth - 2 * padH)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil,
            CGSize(width: textMax, height: .greatestFiniteMagnitude), nil)
        let textW = ceil(suggested.width) + 2
        let textH = ceil(suggested.height) + 2
        let w = Int(textW + 2 * padH)
        let h = Int(textH + 2 * padV)
        guard let ctx = makeContext(width: w, height: h) else { return CIImage.empty() }

        let box = CGRect(x: 0, y: 0, width: w, height: h)
        let radius = min(fontSize * 0.55, Double(h) / 2)
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.setFillColor(CGColor(gray: 0.04, alpha: 0.78))
        ctx.fillPath()

        let path = CGPath(rect: CGRect(x: padH, y: padV, width: textW, height: textH), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)
        return ctx.makeImage().map { CIImage(cgImage: $0) } ?? CIImage.empty()
    }

    // MARK: Utilities

    static func makeContext(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.setAllowsAntialiasing(true)
        ctx?.setShouldAntialias(true)
        ctx?.interpolationQuality = .high
        return ctx
    }
}
