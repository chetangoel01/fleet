// Scratch, never committed: a made-up Mac's screen for the App Store picture of Screen: the Mac Blue wallpaper, a menu
// bar, and Fleet's own menu (a real capture of the Mac app with the sample computers) open under its icon.
//   swift desk.swift DIR      -> DIR/desk.rgb (raw RGB, 2560 x 1600) and DIR/desk.png to look at
import AppKit

let dir = CommandLine.arguments[1]
let W = 2560, H = 1600, bar: CGFloat = 48
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: W * 4, bitsPerPixel: 32)!
NSGraphicsContext.saveGraphicsState()
let context = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = context
// Top-left origin, as a screen is read.
let cg = context.cgContext
cg.translateBy(x: 0, y: CGFloat(H))
cg.scaleBy(x: 1, y: -1)
let flipped = NSGraphicsContext(cgContext: cg, flipped: true)
NSGraphicsContext.current = flipped

func draw(_ image: NSImage, in rect: NSRect, alpha: CGFloat = 1) {
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
}

// The wallpaper, filling the screen.
let wall = NSImage(contentsOfFile: dir + "/wall-blue.jpg")!
let side = max(CGFloat(W), CGFloat(H))
draw(wall, in: NSRect(x: (CGFloat(W) - side) / 2, y: (CGFloat(H) - side) / 2, width: side, height: side))

// The menu bar: clear, as on macOS 26 and 27, with white type and a faint shade so it reads.
NSGradient(starting: NSColor(white: 0, alpha: 0.16), ending: NSColor(white: 0, alpha: 0))!
    .draw(in: NSRect(x: 0, y: 0, width: CGFloat(W), height: bar * 1.6), angle: 90)
let shadow = NSShadow()
shadow.shadowColor = NSColor(white: 0, alpha: 0.25)
shadow.shadowBlurRadius = 3
shadow.shadowOffset = NSSize(width: 0, height: -1)

func text(_ s: String, x: CGFloat, bold: Bool = false) -> CGFloat {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 26, weight: bold ? .bold : .medium),
        .foregroundColor: NSColor.white, .shadow: shadow]
    let string = NSAttributedString(string: s, attributes: attributes)
    let size = string.size()
    string.draw(at: NSPoint(x: x, y: (bar - size.height) / 2))
    return size.width
}

func symbol(_ name: String, x: CGFloat, size: CGFloat = 26, weight: NSFont.Weight = .medium) -> CGFloat {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [.white]))
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!
    let s = image.size
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    draw(image, in: NSRect(x: x, y: (bar - s.height) / 2, width: s.width, height: s.height))
    NSGraphicsContext.restoreGraphicsState()
    return s.width
}

var x: CGFloat = 40
x += symbol("apple.logo", x: x, size: 28) + 44
x += text("Finder", x: x, bold: true) + 40
for item in ["File", "Edit", "View", "Go", "Window", "Help"] { x += text(item, x: x) + 40 }

// Right side, from the clock leftwards.
let clock = "Wed Dec 30  9:41 AM"
let clockWidth = NSAttributedString(string: clock, attributes: [.font: NSFont.systemFont(ofSize: 26, weight: .medium)]).size().width
var right = CGFloat(W) - 40 - clockWidth
_ = text(clock, x: right)
for name in ["switch.2", "magnifyingglass", "wifi", "battery.100percent"] {
    let config = NSImage.SymbolConfiguration(pointSize: name.hasPrefix("battery") ? 30 : 26, weight: .medium)
    let width = NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!.size.width
    right -= 40 + width
    _ = symbol(name, x: right, size: name.hasPrefix("battery") ? 30 : 26)
}
// Fleet's icon, server.rack, lit while its menu is open.
let fleetWidth = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)!
    .withSymbolConfiguration(.init(pointSize: 26, weight: .medium))!.size.width
right -= 44 + fleetWidth
NSColor(white: 1, alpha: 0.28).setFill()
NSBezierPath(roundedRect: NSRect(x: right - 14, y: 5, width: fleetWidth + 28, height: bar - 10), xRadius: 10, yRadius: 10).fill()
_ = symbol("server.rack", x: right)

// Fleet's menu, its top edge just under the bar. The capture has its shadow around it: 80 px left, 58 px above.
let menu = NSImage(contentsOfFile: dir + "/menu.png")!
let rep2 = menu.representations.first!
let mw = CGFloat(rep2.pixelsWide), mh = CGFloat(rep2.pixelsHigh)
draw(menu, in: NSRect(x: right - 14 - 80, y: bar + 6 - 58, width: mw, height: mh))

NSGraphicsContext.restoreGraphicsState()

// Out: PNG to look at, and raw RGB for the screen's stand-in.
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/desk.png"))
var rgb = [UInt8](repeating: 0, count: W * H * 3)
let p = rep.bitmapData!
for i in 0..<(W * H) {
    rgb[i * 3] = p[i * 4]; rgb[i * 3 + 1] = p[i * 4 + 1]; rgb[i * 3 + 2] = p[i * 4 + 2]
}
try! Data(rgb).write(to: URL(fileURLWithPath: dir + "/desk.rgb"))
print("desk", W, H)
