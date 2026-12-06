// Renders LanLatch's app icon into App/Assets.xcassets/AppIcon.appiconset and docs/images/icon.png.
// Run from the repo root: swift scripts/make-icon.swift
import AppKit

/// Renders the icon at exactly `size`×`size` pixels.
func render(_ size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(size)
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.18, yRadius: s * 0.18)
    // Same family as NagMeNot: a rounded square with a diagonal gradient and a white symbol.
    NSGradient(starting: NSColor(red: 0.40, green: 0.30, blue: 0.92, alpha: 1),
               ending: NSColor(red: 0.13, green: 0.58, blue: 0.96, alpha: 1))!.draw(in: path, angle: -60)
    // A drive connected to the network line: your NAS, latched on.
    if let sym = NSImage(systemSymbolName: "externaldrive.connected.to.line.below.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: s * 0.36, weight: .semibold)) {
        let tinted = NSImage(size: sym.size, flipped: false) { r in
            sym.draw(in: r); NSColor.white.set(); r.fill(using: .sourceAtop); return true
        }
        let w = tinted.size.width, h = tinted.size.height
        tinted.draw(in: NSRect(x: s / 2 - w / 2, y: s / 2 - h / 2, width: w, height: h))
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset")
try! fm.createDirectory(at: set, withIntermediateDirectories: true)
var images: [[String: String]] = []
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"
        try! render(base * scale).write(to: set.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(base)x\(base)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["version": 1, "author": "xcode"]]
try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: set.appendingPathComponent("Contents.json"))
try! fm.createDirectory(at: URL(fileURLWithPath: "docs/images"), withIntermediateDirectories: true)
try! render(512).write(to: URL(fileURLWithPath: "docs/images/icon.png"))
print("wrote AppIcon.appiconset and docs/images/icon.png")
