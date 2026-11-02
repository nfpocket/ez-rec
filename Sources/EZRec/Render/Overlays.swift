import AppKit
import CoreImage
import CoreText

/// Draws (and caches) the bitmaps composited on top of the video: the custom
/// cursor, click ripples and caption bubbles. Safe to use from render threads.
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

    private let lock = NSLock()
    private var cursorCache: [CursorKey: CursorImage] = [:]
    private var rippleCache: [RippleKey: CIImage] = [:]
    private var captionCache: [CaptionKey: CIImage] = [:]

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
