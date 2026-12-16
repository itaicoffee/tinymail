// Draws the TinyMail app icon. Run: swift scripts/make-icon.swift Resources/icon-1024.png
// Ink squircle, a small paper envelope, and a coral "unread" dot.
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let S: CGFloat = 1024
let ink1 = NSColor(srgbRed: 0.18, green: 0.20, blue: 0.31, alpha: 1)   // #2E3350
let ink2 = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.17, alpha: 1)   // #1A1C2B
let paper = NSColor(srgbRed: 1.00, green: 0.973, blue: 0.933, alpha: 1) // #FFF8EE
let fold = NSColor(srgbRed: 0.87, green: 0.84, blue: 0.80, alpha: 1)   // #DED6CC
let coral = NSColor(srgbRed: 1.00, green: 0.42, blue: 0.29, alpha: 1)  // #FF6B4A

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Squircle body on Apple's 824pt grid, with a soft drop shadow.
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ink2.setFill(); bodyPath.fill()
ctx.restoreGState()
NSGradient(starting: ink1, ending: ink2)!.draw(in: bodyPath, angle: -90)

// Envelope: deliberately small, sitting a touch below centre.
let env = NSRect(x: 512 - 190, y: 512 - 150, width: 380, height: 270)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.4).cgColor)
paper.setFill(); NSBezierPath(roundedRect: env, xRadius: 34, yRadius: 34).fill()
ctx.restoreGState()

// Flap: a V from the top corners to the middle.
let flap = NSBezierPath()
flap.move(to: NSPoint(x: env.minX + 30, y: env.maxY - 26))
flap.line(to: NSPoint(x: env.midX, y: env.midY - 6))
flap.line(to: NSPoint(x: env.maxX - 30, y: env.maxY - 26))
flap.lineWidth = 22; flap.lineCapStyle = .round; flap.lineJoinStyle = .round
fold.setStroke(); flap.stroke()

// Unread dot, cut out of the envelope corner with an ink ring.
let c = NSPoint(x: env.maxX - 8, y: env.maxY - 4), r: CGFloat = 62
ink1.blended(withFraction: 0.35, of: ink2)!.setFill()
NSBezierPath(ovalIn: NSRect(x: c.x - r - 18, y: c.y - r - 18, width: 2 * (r + 18), height: 2 * (r + 18))).fill()
coral.setFill()
NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)).fill()

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("Wrote \(out)")
