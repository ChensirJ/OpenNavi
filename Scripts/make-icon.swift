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

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [r, g, b, a])!
}

// 1. Apple HIG macOS Squircle canvas with subtle shadow
let inset: CGFloat = 86
let iconRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let radius: CGFloat = 192
let squircle = CGPath(roundedRect: iconRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: color(0.02, 0.06, 0.16, 0.45))
ctx.addPath(squircle)
ctx.setFillColor(color(0.07, 0.14, 0.34))
ctx.fillPath()
ctx.restoreGState()

// 2. Rich deep indigo -> royal blue -> ocean cyan gradient background
ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()

let bgColors = [
    color(0.06, 0.11, 0.28),
    color(0.09, 0.25, 0.56),
    color(0.08, 0.48, 0.78)
] as CFArray
if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: iconRect.minX, y: iconRect.minY),
        end: CGPoint(x: iconRect.maxX, y: iconRect.maxY),
        options: []
    )
}

// Subtle top-left ambient glow
let glowColors = [color(0.35, 0.78, 1.0, 0.38), color(0.35, 0.78, 1.0, 0.0)] as CFArray
if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: iconRect.minX + 180, y: iconRect.maxY - 120),
        startRadius: 0,
        endCenter: CGPoint(x: iconRect.minX + 180, y: iconRect.maxY - 120),
        endRadius: 520,
        options: [.drawsAfterEndLocation]
    )
}

// Bottom-right subtle violet depth glow
let bottomGlow = [color(0.38, 0.22, 0.85, 0.28), color(0.38, 0.22, 0.85, 0.0)] as CFArray
if let bg2 = CGGradient(colorsSpace: colorSpace, colors: bottomGlow, locations: [0.0, 1.0]) {
    ctx.drawRadialGradient(
        bg2,
        startCenter: CGPoint(x: iconRect.maxX - 140, y: iconRect.minY + 140),
        startRadius: 0,
        endCenter: CGPoint(x: iconRect.maxX - 140, y: iconRect.minY + 140),
        endRadius: 420,
        options: [.drawsAfterEndLocation]
    )
}

// 3. Layered translucent glass database discs (3 sleek tiers)
func drawDatabaseLayer(centerY: CGFloat, width: CGFloat, thickness: CGFloat, topAlpha: CGFloat, bodyAlpha: CGFloat) {
    let x = (size - width) / 2
    let ellipseH: CGFloat = width * 0.27

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 24, color: color(0.02, 0.07, 0.20, 0.35))

    // Cylinder body path
    let body = CGMutablePath()
    body.move(to: CGPoint(x: x, y: centerY))
    body.addLine(to: CGPoint(x: x, y: centerY - thickness))
    body.addEllipse(in: CGRect(x: x, y: centerY - thickness - ellipseH / 2, width: width, height: ellipseH))
    body.addRect(CGRect(x: x, y: centerY - thickness, width: width, height: thickness))

    let sidePath = CGMutablePath()
    sidePath.move(to: CGPoint(x: x, y: centerY))
    sidePath.addLine(to: CGPoint(x: x, y: centerY - thickness))
    // Bottom arc
    sidePath.addCurve(
        to: CGPoint(x: x + width, y: centerY - thickness),
        control1: CGPoint(x: x, y: centerY - thickness - ellipseH * 0.72),
        control2: CGPoint(x: x + width, y: centerY - thickness - ellipseH * 0.72)
    )
    sidePath.addLine(to: CGPoint(x: x + width, y: centerY))
    sidePath.closeSubpath()

    ctx.addPath(sidePath)
    ctx.clip()
    let sideGradColors = [
        color(0.74, 0.89, 1.0, bodyAlpha),
        color(0.95, 0.98, 1.0, bodyAlpha + 0.08),
        color(0.65, 0.84, 0.98, bodyAlpha)
    ] as CFArray
    if let sideGrad = CGGradient(colorsSpace: colorSpace, colors: sideGradColors, locations: [0.0, 0.42, 1.0]) {
        ctx.drawLinearGradient(sideGrad, start: CGPoint(x: x, y: centerY), end: CGPoint(x: x + width, y: centerY), options: [])
    }
    ctx.restoreGState()

    // Top ellipse face
    let topRect = CGRect(x: x, y: centerY - ellipseH / 2, width: width, height: ellipseH)
    ctx.saveGState()
    ctx.addEllipse(in: topRect)
    ctx.clip()
    let topGradColors = [
        color(1.0, 1.0, 1.0, topAlpha),
        color(0.84, 0.94, 1.0, topAlpha * 0.92)
    ] as CFArray
    if let topGrad = CGGradient(colorsSpace: colorSpace, colors: topGradColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(topGrad, start: CGPoint(x: x, y: topRect.maxY), end: CGPoint(x: x + width, y: topRect.minY), options: [])
    }
    ctx.restoreGState()

    // Crisp specular rim on top ellipse
    ctx.saveGState()
    ctx.addEllipse(in: topRect.insetBy(dx: 1.5, dy: 1.5))
    ctx.setStrokeColor(color(1.0, 1.0, 1.0, 0.75))
    ctx.setLineWidth(3.0)
    ctx.strokePath()
    ctx.restoreGState()
}

let dbWidth: CGFloat = 460
drawDatabaseLayer(centerY: 365, width: dbWidth, thickness: 86, topAlpha: 0.78, bodyAlpha: 0.68)
drawDatabaseLayer(centerY: 505, width: dbWidth, thickness: 86, topAlpha: 0.88, bodyAlpha: 0.78)
drawDatabaseLayer(centerY: 645, width: dbWidth, thickness: 86, topAlpha: 0.97, bodyAlpha: 0.88)

// 4. Precision Navigation Compass Badge (bottom-right) representing "OpenNavi"
let badgeCenter = CGPoint(x: 690, y: 318)
let badgeRadius: CGFloat = 132

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0.01, 0.05, 0.16, 0.50))
let badgeRect = CGRect(x: badgeCenter.x - badgeRadius, y: badgeCenter.y - badgeRadius, width: badgeRadius * 2, height: badgeRadius * 2)
ctx.addEllipse(in: badgeRect)
ctx.setFillColor(color(0.05, 0.14, 0.30))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addEllipse(in: badgeRect)
ctx.clip()
let badgeGradColors = [color(0.05, 0.72, 0.85), color(0.10, 0.45, 0.92)] as CFArray
if let badgeGrad = CGGradient(colorsSpace: colorSpace, colors: badgeGradColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(badgeGrad, start: CGPoint(x: badgeRect.minX, y: badgeRect.minY), end: CGPoint(x: badgeRect.maxX, y: badgeRect.maxY), options: [])
}
ctx.restoreGState()

// White ring around compass badge
ctx.saveGState()
ctx.addEllipse(in: badgeRect.insetBy(dx: 4, dy: 4))
ctx.setStrokeColor(color(1, 1, 1, 0.88))
ctx.setLineWidth(7)
ctx.strokePath()
ctx.restoreGState()

// Compass needle (tilted 45 deg NE-SW)
ctx.saveGState()
ctx.translateBy(x: badgeCenter.x, y: badgeCenter.y)
ctx.rotate(by: -.pi / 4)

let northNeedle = CGMutablePath()
northNeedle.move(to: CGPoint(x: 0, y: 84))
northNeedle.addLine(to: CGPoint(x: 24, y: 0))
northNeedle.addLine(to: CGPoint(x: -24, y: 0))
northNeedle.closeSubpath()
ctx.addPath(northNeedle)
ctx.setFillColor(color(1.0, 1.0, 1.0, 0.98))
ctx.fillPath()

let southNeedle = CGMutablePath()
southNeedle.move(to: CGPoint(x: 0, y: -84))
southNeedle.addLine(to: CGPoint(x: 24, y: 0))
southNeedle.addLine(to: CGPoint(x: -24, y: 0))
southNeedle.closeSubpath()
ctx.addPath(southNeedle)
ctx.setFillColor(color(0.75, 0.94, 1.0, 0.65))
ctx.fillPath()

// Center pivot dot
ctx.addEllipse(in: CGRect(x: -11, y: -11, width: 22, height: 22))
ctx.setFillColor(color(0.06, 0.25, 0.52, 1.0))
ctx.fillPath()
ctx.restoreGState()

// 5. Crisp subtle inner glass border on main squircle
ctx.saveGState()
let borderPath = CGPath(roundedRect: iconRect.insetBy(dx: 2, dy: 2), cornerWidth: radius - 2, cornerHeight: radius - 2, transform: nil)
ctx.addPath(borderPath)
ctx.setStrokeColor(color(1.0, 1.0, 1.0, 0.26))
ctx.setLineWidth(4.0)
ctx.strokePath()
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
