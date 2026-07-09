#!/usr/bin/env swift
//
// Renders the menu-bar readout to docs/menubar.png using the same AppKit
// drawing the app uses (SF Symbols + monospaced digits), so the README shows
// exactly what appears in the menu bar. Usage: swift render-readout.swift
//
import Cocoa

let fontSize: CGFloat = 44
let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular)
let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]

func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
    let c = image.copy() as! NSImage
    c.lockFocus(); color.set()
    NSRect(origin: .zero, size: c.size).fill(using: .sourceAtop)
    c.unlockFocus(); c.isTemplate = false
    return c
}

let out = NSMutableAttributedString()
func addSymbol(_ name: String) {
    let cfg = NSImage.SymbolConfiguration(pointSize: fontSize, weight: .regular)
    guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) else { return }
    let white = tinted(img, .white)
    let a = NSTextAttachment(); a.image = white
    a.bounds = CGRect(x: 0, y: (font.capHeight - white.size.height) / 2,
                      width: white.size.width, height: white.size.height)
    out.append(NSAttributedString(attachment: a))
    out.append(NSAttributedString(string: " ", attributes: attrs))
}

addSymbol("cpu");        out.append(NSAttributedString(string: "6%      ", attributes: attrs))
addSymbol("memorychip"); out.append(NSAttributedString(string: "72%", attributes: attrs))

let textSize = out.size()
let padX: CGFloat = 44, padY: CGFloat = 30
let scale: CGFloat = 2 // render @2x for crisp README display
let W = ceil(textSize.width + padX * 2), H = ceil(textSize.height + padY * 2)

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: W, height: H)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let bg = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: W, height: H),
                      xRadius: H * 0.26, yRadius: H * 0.26)
NSColor(calibratedWhite: 0.12, alpha: 1).setFill(); bg.fill()
out.draw(at: NSPoint(x: padX, y: padY))
NSGraphicsContext.restoreGraphicsState()

try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "docs/menubar.png"))
print("wrote docs/menubar.png \(Int(W * scale))x\(Int(H * scale))")
