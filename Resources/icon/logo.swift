import AppKit
import CoreGraphics

// Renders the Fernwerk app icon in the style of hexwerk and lesewerk: dark
// tile, teal→blue outline, white text. Usage: logo <size> <out.png> — `make
// icon` builds Resources/AppIcon.icns from it.
let args = CommandLine.arguments
let size = CGFloat(Double(args[1])!), out = args[2]

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
let s = size / 1024
let tile = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185 * s, cornerHeight: 185 * s, transform: nil)
let small = size <= 64

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
func gradient(_ a: UInt32, _ b: UInt32) -> CGGradient {
    CGGradient(colorsSpace: cs, colors: [color(a), color(b)] as CFArray, locations: [0, 1])!
}
func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }

// Tile with a soft shadow, as in the siblings.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 28 * s, color: color(0x000000, 0.35))
ctx.addPath(tilePath)
ctx.setFillColor(color(0x101218))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()
ctx.drawLinearGradient(gradient(0x1E2230, 0x0B0D13), start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])
ctx.restoreGState()

// Folder outline in the gradient.
let folder = CGMutablePath()
folder.addLines(between: [p(232, 262), p(792, 262), p(792, 662), p(512, 662), p(462, 732), p(232, 732)])
folder.closeSubpath()
ctx.saveGState()
ctx.addPath(folder)
ctx.setLineWidth((small ? 74 : 46) * s)
ctx.setLineJoin(.round)
ctx.replacePathWithStrokedPath()
ctx.clip()
ctx.drawLinearGradient(gradient(0x5EEAD4, 0x3B82F6), start: CGPoint(x: tile.minX, y: tile.maxY), end: CGPoint(x: tile.maxX, y: tile.minY), options: [])
ctx.restoreGState()

// The text: "ssh://" says what Fernwerk does; at 16 and 32 pixels it turns
// to mush, so the small sizes show "~/" instead (chosen 2026-12-17; folder
// with "~/", a connection line and signal arcs were the alternatives).
let text = small ? "~/" : "ssh://"
let c = p(512, 462)
func line(_ pt: CGFloat) -> CTLine {
    let font = NSFont.monospacedSystemFont(ofSize: pt, weight: small ? .heavy : .semibold)
    return CTLineCreateWithAttributedString(
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white, .kern: -pt * 0.04]))
}
// Shrunk to fit inside the folder outline.
var pt = (small ? 250 : 210) * s
var l = line(pt)
let maxWidth = 470 * s
let w = CTLineGetBoundsWithOptions(l, .useGlyphPathBounds).width
if w > maxWidth {
    pt *= maxWidth / w
    l = line(pt)
}
let b = CTLineGetBoundsWithOptions(l, .useGlyphPathBounds)
ctx.textPosition = CGPoint(x: c.x - b.midX, y: c.y - b.midY)
CTLineDraw(l, ctx)

let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
