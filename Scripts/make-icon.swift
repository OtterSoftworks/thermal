// Thermal: fan control for Apple Silicon Macs
// SPDX-FileCopyrightText: 2026 Joris Neuteboom, OtterSoftware
// SPDX-License-Identifier: GPL-3.0-or-later

// Draws Thermal's app icon (a fan on a cool-to-warm gradient) and writes Assets/AppIcon.icns.
// Run: swift Scripts/make-icon.swift   (needs iconutil, part of macOS)
import AppKit

func render(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = size / 1024 // design in a 1024 grid

    // macOS icon grid: 824 pt body centred in 1024, corner radius ~185.
    let body = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185 * s, yRadius: 185 * s)

    // Soft drop shadow.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 28 * s, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    NSColor.black.setFill()
    shape.fill()
    ctx.restoreGState()

    // Background: deep blue (cool, top) to teal, with a warm glow at the bottom.
    ctx.saveGState()
    shape.addClip()
    NSGradient(colors: [NSColor(red: 0.07, green: 0.16, blue: 0.33, alpha: 1),
                        NSColor(red: 0.05, green: 0.42, blue: 0.48, alpha: 1)])!
        .draw(in: body, angle: -90)
    NSGradient(colors: [NSColor(red: 1.0, green: 0.55, blue: 0.2, alpha: 0.55), NSColor(red: 1.0, green: 0.55, blue: 0.2, alpha: 0)])!
        .draw(fromCenter: CGPoint(x: 512 * s, y: 60 * s), radius: 0, toCenter: CGPoint(x: 512 * s, y: 60 * s), radius: 520 * s, options: [])
    // Subtle top highlight.
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.16), NSColor.white.withAlphaComponent(0)])!
        .draw(in: CGRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)

    // Fan ring.
    let c = CGPoint(x: 512 * s, y: 512 * s)
    let ring = NSBezierPath(ovalIn: CGRect(x: c.x - 300 * s, y: c.y - 300 * s, width: 600 * s, height: 600 * s))
    ring.lineWidth = 22 * s
    NSColor.white.withAlphaComponent(0.25).setStroke()
    ring.stroke()

    // Nine swept blades (sickle shape: leading edge sweeps forward, tip narrow).
    for i in 0..<9 {
        let a = CGFloat(i) / 9 * 2 * .pi
        let blade = NSBezierPath()
        func p(_ r: CGFloat, _ ang: CGFloat) -> CGPoint { CGPoint(x: c.x + cos(ang) * r * s, y: c.y + sin(ang) * r * s) }
        blade.move(to: p(84, a))                                                        // root, leading
        blade.curve(to: p(272, a + 0.62), controlPoint1: p(170, a + 0.02), controlPoint2: p(240, a + 0.30))
        blade.curve(to: p(262, a + 0.86), controlPoint1: p(280, a + 0.72), controlPoint2: p(275, a + 0.82))
        blade.curve(to: p(84, a + 0.50), controlPoint1: p(200, a + 0.80), controlPoint2: p(120, a + 0.62))
        blade.close()
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4 * s), blur: 10 * s, color: NSColor.black.withAlphaComponent(0.3).cgColor)
        NSGradient(colors: [NSColor.white, NSColor(white: 0.86, alpha: 1)])!.draw(in: blade, angle: -90)
        ctx.restoreGState()
    }

    // Hub.
    let hub = NSBezierPath(ovalIn: CGRect(x: c.x - 78 * s, y: c.y - 78 * s, width: 156 * s, height: 156 * s))
    NSGradient(colors: [NSColor.white, NSColor(white: 0.82, alpha: 1)])!.draw(in: hub, angle: -90)
    let dot = NSBezierPath(ovalIn: CGRect(x: c.x - 26 * s, y: c.y - 26 * s, width: 52 * s, height: 52 * s))
    NSColor(red: 1.0, green: 0.55, blue: 0.2, alpha: 1).setFill()
    dot.fill()
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(base * scale)
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try render(size: px).representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}

try render(size: 1024).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("Assets/AppIcon.png"))
let out = root.appendingPathComponent("Assets/AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try p.run()
p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote \(out.path)" : "iconutil failed")
