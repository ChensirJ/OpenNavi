import AppKit
import CoreGraphics
import Foundation

let size: CGFloat = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()

guard let ctx = CGContext(
    data: nil,
    width: Int(size),
    height: Int(size),
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to create graphics context\n", stderr)
    exit(1)
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [r, g, b, a])!
}

// 1. Flat macOS Squircle canvas (modern solid royal-cobalt blue, zero muddy 3D shadows/glows)
let inset: CGFloat = 92
let iconRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let radius: CGFloat = 188
let squircle = CGPath(roundedRect: iconRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

let bgBlue = rgba(0.118, 0.369, 0.949) // #1E5EF2 — crisp flat modern blue

ctx.saveGState()
ctx.addPath(squircle)
ctx.setFillColor(bgBlue)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()

// 2. Minimalist flat geometric 3-tier database mark (pure crisp white)
let dbWidth: CGFloat = 432
let dbX: CGFloat = (size - dbWidth) / 2 - 22
let ellipseH: CGFloat = 112

// Helper for a clean flat curved cylinder band (no gradients, no specular rims, no shadows)
func drawFlatBand(topY: CGFloat, height: CGFloat, fill: CGColor) {
    let path = CGMutablePath()
    // Top inner curve (matches the ellipse curve above)
    path.move(to: CGPoint(x: dbX, y: topY))
    path.addCurve(
        to: CGPoint(x: dbX + dbWidth, y: topY),
        control1: CGPoint(x: dbX, y: topY - ellipseH * 0.68),
        control2: CGPoint(x: dbX + dbWidth, y: topY - ellipseH * 0.68)
    )
    path.addLine(to: CGPoint(x: dbX + dbWidth, y: topY - height))
    // Bottom curve
    path.addCurve(
        to: CGPoint(x: dbX, y: topY - height),
        control1: CGPoint(x: dbX + dbWidth, y: topY - height - ellipseH * 0.68),
        control2: CGPoint(x: dbX, y: topY - height - ellipseH * 0.68)
    )
    path.closeSubpath()
    ctx.addPath(path)
    ctx.setFillColor(fill)
    ctx.fillPath()
}

// Top oval cap
let topCapY: CGFloat = 668
let topCapRect = CGRect(x: dbX, y: topCapY - ellipseH / 2, width: dbWidth, height: ellipseH)
ctx.addEllipse(in: topCapRect)
ctx.setFillColor(rgba(1.0, 1.0, 1.0, 1.0))
ctx.fillPath()

// Middle band
drawFlatBand(topY: 624, height: 102, fill: rgba(1.0, 1.0, 1.0, 0.90))

// Bottom band
drawFlatBand(topY: 486, height: 102, fill: rgba(1.0, 1.0, 1.0, 0.78))

// 3. Flat geometric navigation compass badge (bottom-right) with clean knockout ring
let badgeCenter = CGPoint(x: 682, y: 344)
let knockoutRadius: CGFloat = 152
let badgeRadius: CGFloat = 124

// Flat knockout ring in exact background blue for crisp separation
ctx.addEllipse(in: CGRect(
    x: badgeCenter.x - knockoutRadius,
    y: badgeCenter.y - knockoutRadius,
    width: knockoutRadius * 2,
    height: knockoutRadius * 2
))
ctx.setFillColor(bgBlue)
ctx.fillPath()

// Solid flat dark-navy compass disc (#0F172A)
ctx.addEllipse(in: CGRect(
    x: badgeCenter.x - badgeRadius,
    y: badgeCenter.y - badgeRadius,
    width: badgeRadius * 2,
    height: badgeRadius * 2
))
ctx.setFillColor(rgba(0.059, 0.090, 0.165))
ctx.fillPath()

// Flat geometric 45-degree compass diamond needle
ctx.saveGState()
ctx.translateBy(x: badgeCenter.x, y: badgeCenter.y)
ctx.rotate(by: -.pi / 4)

let northNeedle = CGMutablePath()
northNeedle.move(to: CGPoint(x: 0, y: 80))
northNeedle.addLine(to: CGPoint(x: 24, y: 0))
northNeedle.addLine(to: CGPoint(x: -24, y: 0))
northNeedle.closeSubpath()
ctx.addPath(northNeedle)
ctx.setFillColor(rgba(1.0, 1.0, 1.0, 1.0))
ctx.fillPath()

let southNeedle = CGMutablePath()
southNeedle.move(to: CGPoint(x: 0, y: -80))
southNeedle.addLine(to: CGPoint(x: 24, y: 0))
southNeedle.addLine(to: CGPoint(x: -24, y: 0))
southNeedle.closeSubpath()
ctx.addPath(southNeedle)
ctx.setFillColor(rgba(0.220, 0.741, 0.973, 1.0)) // #38BDF8 flat sky cyan
ctx.fillPath()

// Center pivot dot
ctx.addEllipse(in: CGRect(x: -9, y: -9, width: 18, height: 18))
ctx.setFillColor(rgba(0.059, 0.090, 0.165))
ctx.fillPath()
ctx.restoreGState()

ctx.restoreGState()

guard let cgImage = ctx.makeImage() else {
    fputs("Failed to create image\n", stderr)
    exit(1)
}
let rep = NSBitmapImageRep(cgImage: cgImage)
rep.size = NSSize(width: size, height: size)
guard let data = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
