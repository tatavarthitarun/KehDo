// Draws the KehDo app icon (1024x1024 PNG). Usage: swift tools/makeicon.swift out.png
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
let nsctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = nsctx
let ctx = nsctx.cgContext

func rgb(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}
let ink = rgb(0x1F3A93), inkDeep = rgb(0x1B3282), saffron = rgb(0xE8590C)

// Rounded square, inset ~10% like Big Sur icons. The design is a 120-unit SVG box whose
// 6...114 rounded rect (rx 26) maps onto this square.
let inset = S * 0.1
let sq = NSRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
let k = sq.width / 108
func px(_ x: CGFloat) -> CGFloat { sq.minX + (x - 6) * k }
func py(_ y: CGFloat) -> CGFloat { sq.maxY - (y - 6) * k }
let squarePath = NSBezierPath(roundedRect: sq, xRadius: 26 * k, yRadius: 26 * k)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.25).cgColor)
ink.setFill(); squarePath.fill()
ctx.restoreGState()

ctx.saveGState()
squarePath.addClip()
NSGradient(starting: ink, ending: inkDeep)!.draw(in: sq, angle: -90) // ink at top, slightly deeper at bottom
ctx.restoreGState()

// White Devanagari "क", centred at x=56, baseline y=80, size 66 (SVG units).
let fontSize = 66 * k
guard let font = NSFont(name: "KohinoorDevanagari-Bold", size: fontSize) else { fatalError("Kohinoor Devanagari Bold missing") }
let line = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{0915}", attributes: [
    .font: font, .foregroundColor: NSColor.white]))
let w = CTLineGetTypographicBounds(line, nil, nil, nil)
ctx.saveGState()
ctx.textPosition = CGPoint(x: px(56) - CGFloat(w) / 2, y: py(80))
CTLineDraw(line, ctx)
ctx.restoreGState()

// Three saffron bars, bottom-right.
saffron.setFill()
for (x, y, bw, bh) in [(82.0, 80.0, 5.0, 14.0), (90.0, 74.0, 5.0, 26.0), (98.0, 82.0, 5.0, 10.0)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
    NSBezierPath(roundedRect: NSRect(x: px(x), y: py(y + bh), width: bw * k, height: bh * k),
                 xRadius: 2.5 * k, yRadius: 2.5 * k).fill()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
