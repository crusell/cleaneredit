// CleanerEdit app icon + logo. Regenerate with: swift design/icon/render.swift
// Sibling of CleanerShot's icon: same squircle, lighting, white strokes, one glass pane, one glossy accent.
// Draws in a 1024-unit space (y down), body 824x824 per Apple's macOS icon grid.
import AppKit
import SwiftUI
import UniformTypeIdentifiers

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: srgb, components: [
        CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, a,
    ])!
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: srgb, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

func squircle(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
}

extension CGContext {
    func scoped(_ body: () -> Void) { saveGState(); body(); restoreGState() }

    func linear(_ g: CGGradient, _ a: CGPoint, _ b: CGPoint) {
        drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    func radial(_ g: CGGradient, _ c: CGPoint, _ r: CGFloat) {
        drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [.drawsAfterEndLocation])
    }
}

func render(_ px: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(px) / 1024
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: s, y: -s)
    func shadow(_ dy: CGFloat, _ blur: CGFloat, _ alpha: CGFloat) {
        ctx.setShadow(offset: CGSize(width: 0, height: -dy * s), blur: blur * s, color: rgb(0x000000, alpha))
    }

    let small = px <= 32       // 16 and 32 px: bolder glyph, no fine detail
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(body, 185.4)

    // Standard macOS icon drop shadow.
    ctx.scoped {
        shadow(10, 22, 0.32)
        ctx.addPath(shape); ctx.setFillColor(rgb(0xC0303A)); ctx.fillPath()
    }

    // Body: magenta -> coral -> amber, with a soft top-left glow and bottom shade.
    ctx.scoped {
        ctx.addPath(shape); ctx.clip()
        ctx.linear(gradient([(0, rgb(0xE5308F)), (0.5, rgb(0xF6503C)), (1, rgb(0xFFA220))]),
                   CGPoint(x: 140, y: 100), CGPoint(x: 884, y: 924))
        ctx.radial(gradient([(0, rgb(0xFFFFFF, 0.30)), (1, rgb(0xFFFFFF, 0))]), CGPoint(x: 260, y: 130), 620)
        ctx.linear(gradient([(0, rgb(0x5A0A20, 0)), (1, rgb(0x5A0A20, 0.26))]),
                   CGPoint(x: 0, y: 560), CGPoint(x: 0, y: 924))
        // Glass rim light.
        ctx.addPath(shape); ctx.setLineWidth(small ? 20 : 9); ctx.replacePathWithStrokedPath(); ctx.clip()
        ctx.linear(gradient([(0, rgb(0xFFFFFF, 0.7)), (0.45, rgb(0xFFFFFF, 0.06)), (1, rgb(0xFFFFFF, 0.3))]),
                   CGPoint(x: 0, y: 100), CGPoint(x: 0, y: 924))
    }

    // Three lines of text; the last one ends in a glass selection and the caret.
    let lw: CGFloat = small ? 104 : 64
    let left: CGFloat = small ? 262 : 300
    let rows: [CGFloat] = small ? [322, 512, 702] : [340, 496, 652]
    let ends: [CGFloat] = small ? [520, 762, 440] : [560, 760, 450]
    let caretX: CGFloat = small ? 640 : 612
    let caretW: CGFloat = small ? 112 : 60
    let caretH: CGFloat = small ? 236 : 204

    // Floating glass pane: the "selected text".
    if !small {
        let rect = CGRect(x: left - 62, y: rows[2] - 84, width: caretX - left + 62, height: 168)
        let pane = squircle(rect, 50)
        ctx.scoped {   // shadow only, under a translucent sheet
            ctx.addRect(CGRect(x: 0, y: 0, width: 1024, height: 1024)); ctx.addPath(pane); ctx.clip(using: .evenOdd)
            shadow(16, 36, 0.3)
            ctx.addPath(pane); ctx.setFillColor(rgb(0x000000)); ctx.fillPath()
        }
        ctx.scoped {
            ctx.addPath(pane); ctx.clip()
            ctx.linear(gradient([(0, rgb(0xFFFFFF, 0.42)), (1, rgb(0xFFFFFF, 0.10))]),
                       CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY))
            ctx.addPath(pane); ctx.setLineWidth(8); ctx.replacePathWithStrokedPath(); ctx.clip()
            ctx.linear(gradient([(0, rgb(0xFFFFFF, 0.95)), (0.6, rgb(0xFFFFFF, 0.15)), (1, rgb(0xFFFFFF, 0.45))]),
                       CGPoint(x: 0, y: rect.minY), CGPoint(x: 0, y: rect.maxY))
        }
    }

    let lines = CGMutablePath()
    for (y, end) in zip(rows, ends) {
        lines.move(to: CGPoint(x: left, y: y))
        lines.addLine(to: CGPoint(x: end, y: y))
    }
    ctx.scoped {
        shadow(small ? 0 : 10, small ? 0 : 22, 0.28)
        ctx.addPath(lines)
        ctx.setLineWidth(lw); ctx.setLineCap(.round)
        ctx.setStrokeColor(rgb(0xFFFFFF)); ctx.strokePath()
    }

    // Caret: glossy blue pill (CleanerShot's blue, as the accent).
    let bar = CGRect(x: caretX - caretW / 2, y: rows[2] - caretH / 2, width: caretW, height: caretH)
    let caret = CGPath(roundedRect: bar, cornerWidth: caretW / 2, cornerHeight: caretW / 2, transform: nil)
    ctx.scoped {
        shadow(small ? 0 : 12, small ? 0 : 24, 0.35)
        ctx.addPath(caret); ctx.setFillColor(rgb(0x2457F0)); ctx.fillPath()
    }
    ctx.scoped {
        ctx.addPath(caret); ctx.clip()
        ctx.linear(gradient([(0, rgb(0x4FA8FF)), (1, rgb(0x2440E8))]),
                   CGPoint(x: 0, y: bar.minY), CGPoint(x: 0, y: bar.maxY))
        if !small {
            // Specular highlight + rim.
            ctx.scoped {
                let hl = bar.insetBy(dx: 12, dy: 10)
                ctx.addPath(CGPath(roundedRect: CGRect(x: hl.minX, y: hl.minY, width: hl.width, height: 96),
                                   cornerWidth: hl.width / 2, cornerHeight: hl.width / 2, transform: nil)); ctx.clip()
                ctx.linear(gradient([(0, rgb(0xFFFFFF, 0.6)), (1, rgb(0xFFFFFF, 0))]),
                           CGPoint(x: 0, y: hl.minY), CGPoint(x: 0, y: hl.minY + 96))
            }
            ctx.addPath(caret); ctx.setLineWidth(8); ctx.replacePathWithStrokedPath(); ctx.clip()
            ctx.linear(gradient([(0, rgb(0xFFFFFF, 0.55)), (0.5, rgb(0xFFFFFF, 0)), (1, rgb(0xFFFFFF, 0.25))]),
                       CGPoint(x: 0, y: bar.minY), CGPoint(x: 0, y: bar.maxY))
        }
    }
    return ctx.makeImage()!
}

func write(_ image: CGImage, _ url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "failed to write \(url.path)")
}

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let iconset = here.appendingPathComponent("AppIcon.appiconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

var entries: [String] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        write(render(pt * scale), iconset.appendingPathComponent(name))
        entries.append("""
            { "filename" : "\(name)", "idiom" : "mac", "scale" : "\(scale)x", "size" : "\(pt)x\(pt)" }
        """)
    }
}
let info = #""info" : { "author" : "xcode", "version" : 1 }"#
try "{\n  \"images\" : [\n\(entries.joined(separator: ",\n"))\n  ],\n  \(info)\n}\n"
    .write(to: iconset.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
write(render(1024), here.appendingPathComponent("preview.png"))
// In-app logo (About window, README): 256 pt at 1x and 2x.
write(render(256), here.appendingPathComponent("logo.png"))
write(render(512), here.appendingPathComponent("logo@2x.png"))
print("Rendered \(entries.count) icons to \(iconset.path)")
