import AppKit

enum AppIcon {
    /// Draws the app icon: a dark rounded square, a polished pointer and a record dot.
    static func make(size: CGFloat) -> NSImage {
        NSImage(size: CGSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = rect.width / 1024
            let inset = 100 * s
            let body = rect.insetBy(dx: inset, dy: inset)
            let radius = 185 * s

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -12 * s), blur: 28 * s, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            let bodyPath = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(bodyPath)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(bodyPath)
            ctx.clip()
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                      colors: [NSColor(srgbRed: 0.17, green: 0.20, blue: 0.42, alpha: 1).cgColor,
                                               NSColor(srgbRed: 0.08, green: 0.08, blue: 0.16, alpha: 1).cgColor] as CFArray,
                                      locations: [0, 1])!
            ctx.drawLinearGradient(gradient, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])

            // Halo
            let tip = CGPoint(x: body.minX + 330 * s, y: body.maxY - 270 * s)
            ctx.setFillColor(NSColor(srgbRed: 0.35, green: 0.55, blue: 1, alpha: 0.28).cgColor)
            ctx.fillEllipse(in: CGRect(x: tip.x - 170 * s, y: tip.y - 170 * s, width: 340 * s, height: 340 * s))

            // Pointer
            let k = 24 * s
            let pts: [CGPoint] = [
                CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 17.2), CGPoint(x: 4.1, y: 13.3),
                CGPoint(x: 6.9, y: 19.7), CGPoint(x: 9.7, y: 18.5), CGPoint(x: 6.9, y: 12.2),
                CGPoint(x: 12.4, y: 12.2),
            ].map { CGPoint(x: tip.x + $0.x * k, y: tip.y - $0.y * k) }
            let pointer = CGMutablePath()
            pointer.addLines(between: pts)
            pointer.closeSubpath()
            ctx.setShadow(offset: CGSize(width: 0, height: -8 * s), blur: 20 * s, color: NSColor.black.withAlphaComponent(0.5).cgColor)
            ctx.addPath(pointer)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(34 * s)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setFillColor(NSColor(srgbRed: 0.18, green: 0.45, blue: 0.98, alpha: 1).cgColor)
            ctx.drawPath(using: .fillStroke)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.addPath(pointer)
            ctx.fillPath()

            // Record dot
            let dot = CGRect(x: body.maxX - 300 * s, y: body.minY + 110 * s, width: 190 * s, height: 190 * s)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.fillEllipse(in: dot.insetBy(dx: -16 * s, dy: -16 * s))
            ctx.setFillColor(NSColor(srgbRed: 0.96, green: 0.23, blue: 0.27, alpha: 1).cgColor)
            ctx.fillEllipse(in: dot)
            ctx.restoreGState()
            return true
        }
    }

    /// Writes an .iconset folder (used by build.sh to produce AppIcon.icns).
    static func writeIconset(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = base * scale
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                make(size: CGFloat(px)).draw(in: CGRect(x: 0, y: 0, width: px, height: px))
                NSGraphicsContext.restoreGraphicsState()
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
            }
        }
    }
}
