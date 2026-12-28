import AppKit
import IslandCore
import QuartzCore
import SwiftUI

/// Render each small pixel frame once. The window server advances the frame,
/// rather than waking or invalidating the SwiftUI session list on every tick.
@MainActor enum PetArtwork {
    static let size = CGSize(width: 32.5, height: 17)
    static let pad: CGFloat = 5
    private static let ratio: CGFloat = 4
    private static var cache: [IslandPhase: [CGImage]] = [:]

    static func frames(_ phase: IslandPhase) -> [CGImage] {
        let shared: IslandPhase
        switch phase {
        case .started: shared = .working
        case .waiting, .plan, .question: shared = .approval
        default: shared = phase
        }
        if let cached = cache[shared] { return cached }
        let result = (0..<(shared == .working ? 6 : shared == .approval ? 4 : 1)).compactMap { draw(shared, $0) }
        cache[shared] = result
        return result
    }

    private static func draw(_ phase: IslandPhase, _ frame: Int) -> CGImage? {
        let width = size.width + 2 * pad
        let height = size.height + 2 * pad
        guard
            let ctx = CGContext(
                data: nil, width: Int(width * ratio), height: Int(height * ratio), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.scaleBy(x: ratio, y: ratio)
        let body: [UInt8]
        let mark: [UInt8]
        let color: CGColor
        var lift: CGFloat = 0
        switch phase {
        case .working:
            body = [0b010010, 0b101101, 0b111111, frame < 3 ? 0b110011 : 0b011110]
            mark =
                [
                    [0b0110, 0b1111, 0b1111, 0b0110],
                    [0b0110, 0b1111, 0b1111, 0b0100],
                    [0b0010, 0b0111, 0b1110, 0b0100],
                    [0b0010, 0b0110, 0b0110, 0b0100],
                    [0b0100, 0b1110, 0b0111, 0b0010],
                    [0b0110, 0b1111, 0b1111, 0b0010],
                ][frame]
            color = CGColor(red: 0.30, green: 0.61, blue: 1, alpha: 1)
        case .approval:
            body = [0b010010, 0b101101, 0b111111, 0b110011]
            mark = [0b0110, 0b1001, 0b0001, 0b0010, 0, 0b0010]
            lift = [0, 0.6, 1.25, 0.55][frame]
            color = CGColor(red: 1, green: 0.565, blue: 0.20, alpha: 1)
        case .failed:
            body = [0b010010, 0b101101, 0b111111, 0b100001]
            mark = [0b0110, 0b0110, 0b0110, 0, 0b0110]
            color = CGColor(red: 1, green: 0.38, blue: 0.34, alpha: 1)
        default:
            body = [0b010010, 0b101101, 0b111111, 0b011011]
            mark = phase == .completed ? [3, 3, 3, 3] : []
            color =
                phase == .ended ? CGColor(gray: 0.65, alpha: 1) : CGColor(red: 0.2, green: 0.84, blue: 0.5, alpha: 1)
        }
        let shape = CGMutablePath()
        let lights = CGMutablePath()
        func pixels(_ mask: [UInt8], columns: Int, start: CGFloat, lift: CGFloat = 0) {
            let pitch: CGFloat = 2.5
            for (row, bits) in mask.enumerated() {
                for col in 0..<columns where bits & (1 << (columns - col - 1)) != 0 {
                    let rect = CGRect(
                        x: pad + start + CGFloat(col) * pitch,
                        y: (height + CGFloat(mask.count) * pitch) / 2 - CGFloat(row + 1) * pitch + lift, width: 2.24,
                        height: 2.24)
                    shape.addRect(rect)
                    if row == 0 { lights.addRect(rect) }
                }
            }
        }
        pixels(body, columns: 6, start: 0.75)
        pixels(mark, columns: phase == .completed ? 2 : 4, start: 20.25, lift: lift)
        ctx.saveGState()
        ctx.setFillColor(color)
        ctx.setShadow(offset: .zero, blur: ratio * 2.85, color: color.copy(alpha: 0.58))
        ctx.addPath(shape)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.15))
        ctx.addPath(lights)
        ctx.fillPath()
        return ctx.makeImage()
    }
}

/// This view never participates in hit testing. A phase transition changes
/// the existing sprite without restarting neighboring avatars.
private final class PetLayerView: NSView {
    private let sprite = CALayer()
    private var current: IslandPhase?
    private var motion = false
    private var multiplier: CGFloat = 1
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        sprite.contentsGravity = .resize
        sprite.magnificationFilter = .nearest
        sprite.minificationFilter = .linear
        layer?.masksToBounds = false
        layer?.addSublayer(sprite)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() {
        super.layout()
        let inset = PetArtwork.pad * multiplier
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sprite.frame = bounds.insetBy(dx: -inset, dy: -inset)
        CATransaction.commit()
    }
    func set(phase: IslandPhase, moving: Bool, scale: CGFloat) {
        if multiplier != scale {
            multiplier = scale
            needsLayout = true
        }
        guard current != phase || motion != moving else { return }
        current = phase
        motion = moving
        let frames = PetArtwork.frames(phase)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sprite.removeAnimation(forKey: "island.motion")
        sprite.contents = frames.first
        if moving && frames.count > 1 {
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.calculationMode = .discrete
            animation.values = frames
            animation.duration = phase.active ? 1.25 : 1.55
            animation.repeatCount = .infinity
            animation.beginTime = 0
            sprite.add(animation, forKey: "island.motion")
        }
        CATransaction.commit()
    }
}
private struct PetSprite: NSViewRepresentable {
    let phase: IslandPhase
    let scale: CGFloat
    func makeNSView(context: Context) -> PetLayerView { PetLayerView(frame: .zero) }
    func updateNSView(_ view: PetLayerView, context: Context) { view.set(phase: phase, moving: true, scale: scale) }
}

struct PixelPet: View {
    var phase: IslandPhase
    var animated = true
    var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        let size = PetArtwork.size
        let inset = PetArtwork.pad * 2
        Group {
            if animated && !reduce && (phase.active || phase.interactive || phase == .waiting) {
                PetSprite(phase: phase, scale: scale)
            } else if let still = PetArtwork.frames(phase).first {
                Image(decorative: still, scale: 4).resizable().interpolation(.high)
                    .frame(width: (size.width + inset) * scale, height: (size.height + inset) * scale)
            }
        }
        .frame(width: size.width * scale, height: size.height * scale)
        .allowsHitTesting(false)
        .accessibilityLabel(phase.action)
    }
}
