// Renders the AnonSurf app icon (1024x1024 PNG) with Core Graphics.
// Usage: swift Tools/make-icon.swift <out.png>
//
// Design: a white shield on a deep indigo -> teal rounded square, with
// concentric rings cut into the shield (layers of routing) and a centre dot.

import AppKit
import CoreGraphics

let size = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                          bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fatalError() }

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r / 255, g / 255, b / 255, a])!
}

// ---- background: macOS-style rounded square (824pt body, 100pt margin)
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bgPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0, 0, 0, 0.35))
ctx.addPath(bgPath)
ctx.setFillColor(rgb(40, 30, 90))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()
let bg = CGGradient(colorsSpace: cs,
                    colors: [rgb(58, 36, 140), rgb(34, 72, 160), rgb(16, 150, 160)] as CFArray,
                    locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 200, y: 924), end: CGPoint(x: 824, y: 100), options: [])
// soft top highlight
let hi = CGGradient(colorsSpace: cs, colors: [rgb(255, 255, 255, 0.18), rgb(255, 255, 255, 0)] as CFArray,
                    locations: [0, 1])!
ctx.drawRadialGradient(hi, startCenter: CGPoint(x: 512, y: 980), startRadius: 0,
                       endCenter: CGPoint(x: 512, y: 980), endRadius: 620, options: [])
ctx.restoreGState()

// ---- shield
let cx: CGFloat = 512
let shield = CGMutablePath()
shield.move(to: CGPoint(x: cx, y: 800))
shield.addCurve(to: CGPoint(x: 740, y: 718), control1: CGPoint(x: 600, y: 760), control2: CGPoint(x: 680, y: 735))
shield.addLine(to: CGPoint(x: 740, y: 520))
shield.addCurve(to: CGPoint(x: cx, y: 218), control1: CGPoint(x: 740, y: 370), control2: CGPoint(x: 640, y: 270))
shield.addCurve(to: CGPoint(x: 284, y: 520), control1: CGPoint(x: 384, y: 270), control2: CGPoint(x: 284, y: 370))
shield.addLine(to: CGPoint(x: 284, y: 718))
shield.addCurve(to: CGPoint(x: cx, y: 800), control1: CGPoint(x: 344, y: 735), control2: CGPoint(x: 424, y: 760))
shield.closeSubpath()

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(10, 10, 40, 0.45))
ctx.addPath(shield)
ctx.setFillColor(rgb(255, 255, 255))
ctx.fillPath()
ctx.restoreGState()

// subtle vertical shading on the shield
ctx.saveGState()
ctx.addPath(shield)
ctx.clip()
let sh = CGGradient(colorsSpace: cs, colors: [rgb(255, 255, 255, 0), rgb(200, 210, 240, 0.55)] as CFArray,
                    locations: [0, 1])!
ctx.drawLinearGradient(sh, start: CGPoint(x: 0, y: 800), end: CGPoint(x: 0, y: 218), options: [])
ctx.restoreGState()

// ---- layered rings inside the shield
let ringCenter = CGPoint(x: cx, y: 520)
let ringColor = rgb(52, 60, 150)
ctx.setStrokeColor(ringColor)
ctx.setLineCap(.round)
for (r, w) in [(150.0, 30.0), (98.0, 26.0)] as [(CGFloat, CGFloat)] {
    ctx.setLineWidth(w)
    ctx.addArc(center: ringCenter, radius: r, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()
}
// centre dot in teal
ctx.setFillColor(rgb(16, 160, 165))
ctx.addEllipse(in: CGRect(x: ringCenter.x - 46, y: ringCenter.y - 46, width: 92, height: 92))
ctx.fillPath()

// ---- write PNG
let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png") }
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
