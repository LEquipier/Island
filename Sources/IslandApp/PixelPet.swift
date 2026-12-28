import AppKit
import IslandCore
import QuartzCore
import SwiftUI

extension IslandEvent {
    var activityTool: String {
        switch metadata["hookEvent"] {
        case "PostToolUse", "PostToolUseFailure", "PostToolBatch", "AfterAgentThought": return ""
        default: return tool
        }
    }
}

enum PetActivity: CaseIterable {
    case thinking, writing, command, working, approval, waiting, completed, failed, idle, ended

    init(phase: IslandPhase, tool: String) {
        switch phase {
        case .started, .working:
            let name = tool.lowercased().components(separatedBy: "__").last ?? ""
            switch name.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "") {
            case "", "thinking", "reasoning", "think", "unknown": self = .thinking
            case "write", "edit", "multiedit", "writefile", "editfile", "applypatch", "patch",
                 "createfile", "strreplace", "replacestringinfile", "notebookedit", "replace": self = .writing
            case "bash", "shell", "exec", "execcommand", "shellcommand", "runcommand", "terminal",
                 "powershell", "runterminalcmd", "runinterminal", "writestdin": self = .command
            default: self = .working
            }
        case .approval: self = .approval
        case .waiting, .question, .plan: self = .waiting
        case .completed: self = .completed
        case .failed: self = .failed
        case .idle: self = .idle
        case .ended: self = .ended
        }
    }

    var timing: (count: Int, seconds: Double) {
        switch self {
        case .thinking: return (8, 1.35)
        case .writing: return (6, 0.90)
        case .command: return (6, 1.0)
        case .approval: return (6, 1.65)
        case .waiting: return (4, 1.55)
        case .working: return (6, 1.25)
        default: return (1, 0)
        }
    }
}

/// Render each small pixel frame once. The window server advances the frame,
/// rather than waking or invalidating the SwiftUI session list on every tick.
@MainActor enum PetArtwork {
    static let size = CGSize(width: 32.5, height: 17)
    static let pad: CGFloat = 5
    private static let ratio: CGFloat = 4
    private static var cache: [PetActivity: [CGImage]] = [:]

    static func frames(_ phase: IslandPhase, tool: String = "") -> [CGImage] {
        frames(for: PetActivity(phase: phase, tool: tool))
    }

    static func frames(for activity: PetActivity) -> [CGImage] {
        if let cached = cache[activity] { return cached }
        let result = (0..<activity.timing.count).compactMap { draw(activity, $0) }
        cache[activity] = result
        return result
    }

    private static func draw(_ activity: PetActivity, _ frame: Int) -> CGImage? {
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
        var columns = 4
        switch activity {
        case .thinking:
            // Three dots rise in a small wave while the pet blinks.
            body = [0b010010, frame == 6 ? 0b111111 : 0b101101, 0b111111, 0b011110]
            columns = 5
            let raised: UInt8 = [0, 16, 20, 4, 5, 1, 0, 0][frame]
            mark = [raised, 21 ^ raised]
            color = CGColor(red: 0.40, green: 0.73, blue: 1, alpha: 1)
        case .writing:
            // Alternate the feet and type three lines of code.
            body = [0b010010, 0b101101, 0b111111, frame % 2 == 0 ? 0b110010 : 0b010011]
            mark = [[15, 0, 14, 0, 12], [8, 0, 0, 0, 0], [15, 0, 0, 0, 0],
                    [15, 0, 8, 0, 0], [15, 0, 14, 0, 0], [15, 0, 14, 0, 8]][frame]
            color = CGColor(red: 0.73, green: 0.58, blue: 1, alpha: 1)
        case .command:
            body = [0b010010, 0b101101, 0b111111, 0b110011]
            columns = 5
            let shift = [0, 1, 1, 0, 0, 0][frame]
            mark = [16 >> shift, 8 >> shift, 4 >> shift, 8 >> shift, (16 >> shift) | (frame < 3 ? 3 : 0)]
            color = CGColor(red: 0.23, green: 0.90, blue: 0.84, alpha: 1)
        case .approval:
            body = [0b010010, 0b101101, 0b111111, 0b110011]
            columns = 5
            mark = [31, frame < 2 ? 14 : 10, 4, frame < 2 ? 10 : 14, 31]
            lift = [0, 0.5, 1.5, 1.5, 0.5, 0][frame]
            color = CGColor(red: 1, green: 0.65, blue: 0.18, alpha: 1)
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
        case .waiting:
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
            columns = 5
            mark = activity == .completed ? [1, 2, 20, 8] : []
            color =
                activity == .ended ? CGColor(gray: 0.65, alpha: 1) : CGColor(red: 0.2, green: 0.84, blue: 0.5, alpha: 1)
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
        pixels(mark, columns: columns, start: 20.25, lift: lift)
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
    private var current: PetActivity?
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
    func set(activity: PetActivity, moving: Bool, scale: CGFloat) {
        if multiplier != scale {
            multiplier = scale
            needsLayout = true
        }
        guard current != activity || motion != moving else { return }
        current = activity
        motion = moving
        let frames = PetArtwork.frames(for: activity)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sprite.removeAnimation(forKey: "island.motion")
        sprite.contents = frames.first
        if moving && frames.count > 1 {
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.calculationMode = .discrete
            animation.values = frames
            animation.duration = activity.timing.seconds
            animation.repeatCount = .infinity
            animation.beginTime = 0
            sprite.add(animation, forKey: "island.motion")
        }
        CATransaction.commit()
    }
}
private struct PetSprite: NSViewRepresentable {
    let activity: PetActivity
    let scale: CGFloat
    func makeNSView(context: Context) -> PetLayerView { PetLayerView(frame: .zero) }
    func updateNSView(_ view: PetLayerView, context: Context) { view.set(activity: activity, moving: true, scale: scale) }
}

struct PixelPet: View {
    var phase: IslandPhase
    var tool = ""
    var animated = true
    var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        let activity = PetActivity(phase: phase, tool: tool)
        let size = PetArtwork.size
        let inset = PetArtwork.pad * 2
        Group {
            if animated && !reduce && (phase.active || phase.interactive || phase == .waiting) {
                PetSprite(activity: activity, scale: scale)
            } else if let still = PetArtwork.frames(for: activity).first {
                Image(decorative: still, scale: 4).resizable().interpolation(.high)
                    .frame(width: (size.width + inset) * scale, height: (size.height + inset) * scale)
            }
        }
        .frame(width: size.width * scale, height: size.height * scale)
        .allowsHitTesting(false)
        .accessibilityLabel(phase.action)
    }
}
