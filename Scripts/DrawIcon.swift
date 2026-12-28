import AppKit
import Foundation

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = destination.appendingPathComponent("Island.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
func render(_ size: Int, url: URL, phone: Bool = false) throws {
    guard
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let g = NSGraphicsContext(bitmapImageRep: rep)
    else { throw CocoaError(.fileWriteUnknown) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = g
    g.cgContext.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    func rounded(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(
            roundedRect: NSRect(x: x, y: 1024 - top - h, width: w, height: h), xRadius: radius, yRadius: radius)
    }
    func gray(_ v: CGFloat) -> NSColor { NSColor(srgbRed: v, green: v + 0.002, blue: v + 0.008, alpha: 1) }
    let base = phone ? rounded(-2, -2, 1028, 1028, 0) : rounded(100, 100, 824, 824, 186)
    if !phone {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = CGFloat(size) * 0.024
        shadow.shadowOffset = CGSize(width: 0, height: -CGFloat(size) * 0.011)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.set()
        gray(0.73).setFill()
        base.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
    NSGradient(colors: [gray(0.96), gray(0.83), gray(0.79), gray(0.85)])!.draw(in: base, angle: -90)
    if !phone {
        NSGradient(colors: [gray(0.98), gray(0.81), gray(0.83)])!.draw(in: rounded(106, 106, 812, 812, 181), angle: -90)
        gray(0.91).setStroke()
        base.lineWidth = 3
        base.stroke()
    }
    let x: CGFloat = phone ? 72 : 156
    let top: CGFloat = phone ? 82 : 155
    let w: CGFloat = 1024 - x * 2
    let h: CGFloat = w * 0.532
    let glass = rounded(x, top, w, h, w * 0.172)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowBlurRadius = CGFloat(size) * 0.013
    shadow.shadowOffset = .init(width: 0, height: -CGFloat(size) * 0.018)
    shadow.shadowColor = .black.withAlphaComponent(0.28)
    shadow.set()
    NSColor.black.setFill()
    glass.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [gray(0.007), gray(0.026), gray(0.16)])!.draw(in: glass, angle: -90)
    NSColor.white.withAlphaComponent(0.45).setStroke()
    glass.lineWidth = 3
    glass.stroke()
    let pitch = w * 0.064
    let start = 512 - pitch * 5
    let y = top + h * 0.5 - pitch * 2
    for (r, line) in ["010010", "101101", "111111", "110011"].enumerated() {
        for (c, cell) in line.enumerated() where cell == "1" {
            NSColor.white.setFill()
            rounded(start + pitch * CGFloat(c), y + pitch * CGFloat(r), pitch * 0.83, pitch * 0.83, pitch * 0.08).fill()
        }
    }
    for n in 0..<4 {
        NSColor(srgbRed: 0.35 + CGFloat(n) * 0.07, green: 0.71 + CGFloat(n) * 0.03, blue: 1, alpha: 1).setFill()
        rounded(start + pitch * 8.3, y + pitch * CGFloat(n), pitch * 0.86, pitch * 0.83, pitch * 0.08).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    var rendered = rep
    if phone,
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
        let image = rep.cgImage
    {
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        if let rgb = context.makeImage() { rendered = NSBitmapImageRep(cgImage: rgb) }
    }
    guard let data = rendered.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: url, options: .atomic)
}
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        try render(pt * scale, url: iconset.appendingPathComponent("icon_\(pt)x\(pt)\(scale==2 ? "@2x":"").png"))
    }
}
try render(1024, url: destination.appendingPathComponent("Island-iOS.png"), phone: true)
