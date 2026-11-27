import AppKit

// Code-native master artwork. Generate every macOS icon size with exact pixel dimensions.
let output = CommandLine.arguments.dropFirst().first ?? "packaging/AppIcon.iconset"
try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
  NSColor(calibratedRed: red, green: green, blue: blue, alpha: alpha)
}

let navy = color(0.035, 0.105, 0.22)
let cyan = color(0.24, 0.90, 0.96)
let ice = color(0.91, 0.99, 1.0)

func rounded(_ rect: NSRect, radius: CGFloat, fill: NSColor) {
  fill.setFill()
  NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
}

func line(_ points: [NSPoint], width: CGFloat, tint: NSColor) {
  let path = NSBezierPath()
  path.move(to: points[0])
  for point in points.dropFirst() { path.line(to: point) }
  path.lineWidth = width
  path.lineCapStyle = .round
  path.lineJoinStyle = .round
  tint.setStroke()
  path.stroke()
}

func drawIcon(pixels: Int) {
  let tile = NSBezierPath(roundedRect: NSRect(x: 54, y: 54, width: 916, height: 916), xRadius: 206, yRadius: 206)
  NSGraphicsContext.saveGraphicsState()
  tile.addClip()
  NSGradient(starting: color(0.075, 0.25, 0.43), ending: navy)!.draw(in: tile, angle: -65)
  NSGraphicsContext.restoreGraphicsState()

  // Incoming network branches and square data packets; kept bold at Dock sizes.
  let wire = cyan.withAlphaComponent(0.78)
  line([NSPoint(x: 220, y: 700), NSPoint(x: 275, y: 700), NSPoint(x: 275, y: 590), NSPoint(x: 340, y: 590)], width: 27, tint: wire)
  line([NSPoint(x: 220, y: 420), NSPoint(x: 275, y: 420), NSPoint(x: 275, y: 520), NSPoint(x: 340, y: 520)], width: 27, tint: wire)
  rounded(NSRect(x: 162, y: 656, width: 88, height: 88), radius: 22, fill: cyan)
  rounded(NSRect(x: 162, y: 376, width: 88, height: 88), radius: 22, fill: cyan)

  // Inspection lens: a packet is visibly captured inside the circular frame.
  let lensRect = NSRect(x: 325, y: 335, width: 465, height: 465)
  let lens = NSBezierPath(ovalIn: lensRect)
  color(0.045, 0.17, 0.29).setFill()
  lens.fill()
  lens.lineWidth = 42
  ice.setStroke()
  lens.stroke()

  // The handle remains separate from the incoming wires at small sizes.
  line([NSPoint(x: 726, y: 398), NSPoint(x: 830, y: 294)], width: 79, tint: ice)
  line([NSPoint(x: 760, y: 364), NSPoint(x: 830, y: 294)], width: 79, tint: cyan)

  let packet = NSRect(x: 408, y: 454, width: 300, height: 228)
  rounded(packet, radius: 34, fill: ice)
  rounded(NSRect(x: 408, y: 608, width: 300, height: 74), radius: 30, fill: cyan)
  // Square off the bottom edge of the packet header.
  cyan.setFill()
  NSRect(x: 408, y: 608, width: 300, height: 36).fill()
  line([NSPoint(x: 451, y: 560), NSPoint(x: 665, y: 560)], width: pixels <= 32 ? 27 : 24, tint: navy)
  line([NSPoint(x: 451, y: 505), NSPoint(x: 596, y: 505)], width: pixels <= 32 ? 27 : 24, tint: navy)
}

let sizes = [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32),
  ("icon_32x32@2x", 64), ("icon_128x128", 128), ("icon_128x128@2x", 256),
  ("icon_256x256", 256), ("icon_256x256@2x", 512), ("icon_512x512", 512),
  ("icon_512x512@2x", 1024)]
for (name, pixels) in sizes {
  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
  let context = NSGraphicsContext.current!.cgContext
  context.setShouldAntialias(true)
  context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
  drawIcon(pixels: pixels)
  NSGraphicsContext.restoreGraphicsState()
  try bitmap.representation(using: .png, properties: [:])!.write(
    to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
}
