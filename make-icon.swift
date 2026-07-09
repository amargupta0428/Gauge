#!/usr/bin/env swift
//
// Generates AppIcon.icns from code, no design tools needed. It draws a rounded
// tile with a blue gradient and a white "gauge" SF Symbol at every size macOS
// wants, then hands the .iconset to `iconutil`.
//
// Usage:  swift make-icon.swift   (produces ./AppIcon.icns)
//
import Cocoa

let variants: [(name: String, px: Int)] = [
    ("icon_16x16", 16),   ("icon_16x16@2x", 32),
    ("icon_32x32", 32),   ("icon_32x32@2x", 64),
    ("icon_128x128", 128),("icon_128x128@2x", 256),
    ("icon_256x256", 256),("icon_256x256@2x", 512),
    ("icon_512x512", 512),("icon_512x512@2x", 1024),
]

/// Returns an SF Symbol image tinted a solid color (template -> filled).
func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
    let copy = image.copy() as! NSImage
    copy.lockFocus()
    color.set()
    NSRect(origin: .zero, size: copy.size).fill(using: .sourceAtop)
    copy.unlockFocus()
    copy.isTemplate = false
    return copy
}

func renderPNG(px: Int) -> Data? {
    let size = CGFloat(px)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Rounded tile with the ~10% padding macOS icons use.
    let inset = size * 0.09
    let rect = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let radius = rect.width * 0.2237
    let tile = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.26, green: 0.56, blue: 0.99, alpha: 1),
        NSColor(calibratedRed: 0.11, green: 0.33, blue: 0.86, alpha: 1),
    ])
    gradient?.draw(in: tile, angle: -90)

    // White gauge glyph, centered.
    let config = NSImage.SymbolConfiguration(pointSize: size * 0.52, weight: .semibold)
    let symbolName = NSImage(systemSymbolName: "gauge.medium", accessibilityDescription: nil) != nil
        ? "gauge.medium" : "gauge"
    if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let glyph = tinted(symbol, .white)
        let g = glyph.size
        glyph.draw(in: NSRect(x: (size - g.width) / 2, y: (size - g.height) / 2,
                              width: g.width, height: g.height))
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let fm = FileManager.default
let iconset = "AppIcon.iconset"
try? fm.removeItem(atPath: iconset)
try! fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)

for v in variants {
    guard let data = renderPNG(px: v.px) else { fatalError("render failed at \(v.px)") }
    try! data.write(to: URL(fileURLWithPath: "\(iconset)/\(v.name).png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset, "-o", "AppIcon.icns"]
try! iconutil.run()
iconutil.waitUntilExit()
try? fm.removeItem(atPath: iconset)
print(iconutil.terminationStatus == 0 ? "Wrote AppIcon.icns" : "iconutil failed")
