// Draw the two local app icons using the same grid. Run during packaging.
import AppKit

typealias Point = NSPoint
let ink = NSColor(srgbRed: 0.045, green: 0.072, blue: 0.136, alpha: 1)

func stroke(_ a: Point, _ b: Point, _ width: CGFloat, _ color: NSColor) {
    let path = NSBezierPath()
    path.lineCapStyle = .round
    path.lineWidth = width
    path.move(to: a)
    path.line(to: b)
    color.setStroke()
    path.stroke()
}

func ground() {
    let rect = NSRect(x: 98, y: 98, width: 828, height: 828)
    let base = NSBezierPath(roundedRect: rect, xRadius: 192, yRadius: 192)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 25
    shadow.shadowOffset = NSSize(width: 0, height: -11)
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.33)
    shadow.set()
    ink.setFill()
    base.fill()
    NSGraphicsContext.restoreGraphicsState()
    let steel = NSColor(srgbRed: 0.23, green: 0.285, blue: 0.39, alpha: 1)
    NSGradient(colors: [ink, ink.blended(withFraction: 0.32, of: steel)!, steel])!.draw(in: base, angle: 72)
    NSColor.white.withAlphaComponent(0.14).setStroke()
    base.lineWidth = 6
    base.stroke()
}

func cube(_ small: Bool) {
    let top = Point(x: 512, y: 846)
    let center = Point(x: 512, y: 516)
    let left = Point(x: 223, y: 681)
    let right = Point(x: 801, y: 681)
    let low = Point(x: 512, y: 180)
    let base = Point(x: 223, y: 345)
    let end = Point(x: 801, y: 345)
    func blend(_ a: Point, _ b: Point, _ x: CGFloat) -> Point {
        Point(x: (1-x) * a.x + x * b.x, y: (1-x) * a.y + x * b.y)
    }
    func face(_ a: Point, _ b: Point, _ c: Point, _ d: Point,
              _ first: NSColor, _ last: NSColor, _ angle: CGFloat) {
        let plane = NSBezierPath()
        plane.move(to: a)
        for vertex in [b,c,d] { plane.line(to: vertex) }
        plane.close()
        NSGradient(starting: first, ending: last)!.draw(in: plane, angle: angle)
        let grid = ink.withAlphaComponent(0.56)
        if !small {
            for i in [CGFloat(1)/3, CGFloat(2)/3] {
                stroke(blend(a,b,i), blend(d,c,i), 12, grid)
                stroke(blend(a,d,i), blend(b,c,i), 12, grid)
            }
        }
        plane.lineJoinStyle = .round
        plane.lineWidth = small ? 31 : 17
        ink.setStroke()
        plane.stroke()
    }
    face(left,top,right,center, .init(srgbRed: 1, green: 0.31, blue: 0.48, alpha: 1),
         .init(srgbRed: 1, green: 0.8, blue: 0.36, alpha: 1), 45)
    face(base,left,center,low, .init(srgbRed: 0.26, green: 0.36, blue: 1, alpha: 1),
         .init(srgbRed: 0.79, green: 0.61, blue: 1, alpha: 1), 122)
    face(low,center,right,end, .init(srgbRed: 0.04, green: 0.62, blue: 0.96, alpha: 1),
         .init(srgbRed: 0.3, green: 1, blue: 0.75, alpha: 1), 76)
}

func target(_ small: Bool) {
    func point(_ radius: CGFloat, _ angle: CGFloat) -> Point {
        Point(x: 512 + radius * cos(angle), y: 512 + radius * sin(angle))
    }
    func disc(_ radius: CGFloat, _ color: NSColor) {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 512 - radius, y: 512 - radius, width: 2*radius, height: 2*radius)).fill()
    }
    let pieces = 720
    for i in 0..<pieces {
        let angle = 2 * CGFloat(i) * .pi / CGFloat(pieces)
        let color = NSColor(srgbRed: 0.26, green: 0.85, blue: 1, alpha: 1)
        let hue = NSColor(calibratedHue: CGFloat(i) / CGFloat(pieces), saturation: 0.76, brightness: 1, alpha: 1)
        let tone = hue.blended(withFraction: 0.08, of: color)!
        let arc = NSBezierPath()
        arc.move(to: point(175,angle))
        arc.line(to: point(314,angle))
        arc.line(to: point(314,angle + 0.035))
        arc.line(to: point(175,angle + 0.035))
        arc.close()
        tone.setFill()
        arc.fill()
    }
    disc(190, ink)
    disc(135, .white)
    if !small {
        disc(100, ink)
        disc(33, .white)
        for i in 0..<4 {
            let angle = CGFloat(i) * .pi / 2
            stroke(point(130,angle), point(354,angle), 51, ink)
            stroke(point(122,angle), point(354,angle), 26, .white)
        }
    }
}

func render(_ pixels: Int, _ calibration: Bool) throws -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    ground()
    if calibration { target(pixels <= 32) } else { cube(pixels <= 32) }
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for name in ["Correction", "Calibration"] {
    let dir = base.appendingPathComponent(name + ".iconset", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for n in [16,32,128,256,512] {
        for scale in [1,2] {
            let file = "icon_\(n)x\(n)" + (scale == 1 ? "" : "@2x") + ".png"
            try render(n * scale, name == "Calibration").write(to: dir.appendingPathComponent(file))
        }
    }
}
