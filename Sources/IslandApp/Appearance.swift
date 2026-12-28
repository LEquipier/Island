import AppKit
import IslandCore
import SwiftUI

extension Color {
    static let sky = Color(red: 0.325, green: 0.610, blue: 1)
    static let seafoam = Color(red: 0.205, green: 0.84, blue: 0.501)
    static let tangerine = Color(red: 1, green: 0.56, blue: 0.22)
    static let rose = Color(red: 1, green: 0.36, blue: 0.34)
    static let secondaryInk = Color.white.opacity(0.62)
    static let tertiaryInk = Color.white.opacity(0.42)
}
extension IslandPhase {
    var ink: Color {
        switch self {
        case .question, .approval, .waiting, .plan: return .tangerine
        case .failed: return .rose
        case .completed, .idle: return .seafoam
        case .ended: return .gray
        default: return .sky
        }
    }
    var action: String {
        switch self {
        case .started, .working: return tr("工作中…", "Working…")
        case .approval: return tr("等待审批", "Approval")
        case .question: return tr("等待回答", "Question")
        case .plan: return tr("计划", "Plan")
        case .waiting: return tr("等待输入", "Waiting")
        case .idle: return tr("就绪", "Ready")
        case .completed: return tr("完成", "Done")
        case .failed: return tr("需要注意", "Attention")
        case .ended: return tr("已结束", "Ended")
        }
    }
}
extension IslandEvent {
    var isWebRequest: Bool { metadata["webElicitation"] == "true" }
    var compactStatus: String? {
        guard phase.active, tool.lowercased() == "compact" else { return nil }
        switch metadata["compact"] {
        case "end": return tr("已压缩", "Compacted")
        default: return tr("压缩中", "Compacting")
        }
    }
    var status: String {
        guard phase.active else { return phase.action }
        if let compactStatus { return compactStatus }
        switch tool.lowercased() {
        case "", "unknown": return phase.action
        case "read", "read_file", "readfile": return tr("读取中", "Reading")
        case "thinking", "reasoning": return tr("思考中…", "Thinking…")
        case "write", "write_file", "writefile": return tr("写入中", "Writing")
        case "edit", "multiedit", "apply_patch": return tr("编辑中", "Editing")
        case "grep", "websearch", "search", "web_search": return tr("搜索中", "Searching")
        case "glob", "find": return tr("查找中", "Finding")
        case "task", "agent": return tr("任务中", "Tasking")
        case "exec", "exec_command", "bash", "shell", "shell_command": return tr("执行中", "Running")
        case "webfetch", "fetch": return tr("获取中", "Fetching")
        default: return tool.replacingOccurrences(of: "mcp__", with: "").replacingOccurrences(of: "__", with: ": ")
        }
    }
    var agentInk: Color {
        switch agent {
        case "claude": return Color(red: 0.94, green: 0.56, blue: 0.43)
        case "gemini", "codex", "deepseek", "dsh": return .sky
        case "opencode", "cursor": return .white.opacity(0.86)
        case "hermes", "grok": return .tangerine
        default: return .seafoam
        }
    }
}

/// The concave upper corners follow the bottom edge of the menu bar.
struct IslandContour: Shape {
    var attached: Bool
    var shoulder: CGFloat
    var radius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(shoulder, radius) }
        set {
            shoulder = newValue.first
            radius = newValue.second
        }
    }
    func path(in r: CGRect) -> Path {
        if !attached {
            return RoundedRectangle(cornerRadius: min(radius, r.height * 0.5), style: .continuous)
                .path(in: r.insetBy(dx: shoulder, dy: 0))
        }
        let a = min(shoulder, r.height * 0.25)
        let b = min(radius, r.height * 0.48)
        let x0 = r.minX + a
        let x1 = r.maxX - a
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: x1, y: r.minY + a), control: CGPoint(x: x1, y: r.minY))
        p.addLine(to: CGPoint(x: x1, y: r.maxY - b))
        p.addCurve(
            to: CGPoint(x: x1 - b, y: r.maxY), control1: CGPoint(x: x1, y: r.maxY - b * 0.31),
            control2: CGPoint(x: x1 - b * 0.31, y: r.maxY))
        p.addLine(to: CGPoint(x: x0 + b, y: r.maxY))
        p.addCurve(
            to: CGPoint(x: x0, y: r.maxY - b), control1: CGPoint(x: x0 + b * 0.31, y: r.maxY),
            control2: CGPoint(x: x0, y: r.maxY - b * 0.31))
        p.addLine(to: CGPoint(x: x0, y: r.minY + a))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.minY), control: CGPoint(x: x0, y: r.minY))
        p.closeSubpath()
        return p
    }
}

struct IslandBackdrop: View {
    let contour: IslandContour
    var glass: Bool
    var expanded: Bool = true
    let settings: IslandSettings
    @Environment(\.accessibilityReduceTransparency) private var reduce
    var body: some View {
        if glass && !reduce {
            ZStack {
                if #available(macOS 26.0, *) {
                    Color.clear.glassEffect(.regular, in: contour)
                } else {
                    Rectangle().fill(.ultraThinMaterial)
                }
                LinearGradient(
                    colors: [
                        .black.opacity(1 - settings.transparency * 0.38),
                        .black.opacity(max(0.08, 1 - settings.transparency)),
                        .black.opacity(0.22 + 0.66 * settings.readability),
                    ], startPoint: .top, endPoint: .bottom)
                contour.stroke(.white.opacity(0.15), lineWidth: 1)
                // Keep the same glass and mask throughout the morph. Switching
                // backing views here used to cross-fade two different shapes.
                Color.black.opacity(expanded ? 0 : 1)
            }
        } else {
            contour.fill(.black)
        }
    }
}

struct IslandButtonStyle: ButtonStyle {
    var fill: Color = .white.opacity(0.135)
    var text: Color = .white
    var height: CGFloat = 26
    var radius: CGFloat = 6
    var stretch = true
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduce
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(enabled ? text : Color.white.opacity(0.53))
            .padding(.horizontal, 8)
            .frame(maxWidth: stretch ? .infinity : nil)
            .frame(height: height)
            .background(
                enabled ? fill : Color.white.opacity(0.09),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(
                    .white.opacity(configuration.isPressed ? 0.18 : 0.06), lineWidth: 0.75)
            )
            .contentShape(Rectangle())
            .brightness(configuration.isPressed ? -0.12 : 0)
            .scaleEffect(configuration.isPressed && !reduce ? 0.98 : 1)
            .animation(reduce ? nil : .easeInOut(duration: 0.14), value: enabled)
            .animation(reduce ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct HeaderIcon: View {
    let name: String
    let help: String
    var action: () -> Void
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hover ? .white : .white.opacity(0.68))
                .frame(width: 22, height: 22)
                .background(.white.opacity(hover ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(reduce ? nil : .easeOut(duration: 0.11), value: hover)
        .accessibilityLabel(help)
        .help(help)
    }
}

struct AgentBadge: View {
    let text: String
    var color: Color = .white.opacity(0.65)
    var fontSize: CGFloat = 9.5
    var bundleID: String?
    var icon = false
    var body: some View {
        Group {
            if icon, let image = Self.appIcon(bundleID, name: text) {
                Image(nsImage: image).resizable().interpolation(.high).frame(width: fontSize + 6, height: fontSize + 6)
                    .help(text).accessibilityLabel(text)
            } else {
                Text(text)
                    .font(.system(size: max(9, fontSize), weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(color)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(color.opacity(0.115), in: RoundedRectangle(cornerRadius: 3))
            }
        }
    }
    private static var icons = [String: NSImage]()
    static func appIcon(_ id: String?, name: String) -> NSImage? {
        let identifiers = [
            "Claude": "com.anthropic.claudefordesktop", "Codex": "com.openai.codex", "iTerm": "com.googlecode.iterm2",
            "Terminal": "com.apple.Terminal", "Ghostty": "com.mitchellh.ghostty",
            "Cursor": "com.todesktop.230313mzl4w4u92", "VS Code": "com.microsoft.VSCode", "Orca": "com.stablyai.orca",
        ]
        guard let key = id?.nonempty ?? identifiers[name] else { return nil }
        if let cached = icons[key] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: key) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        icons[key] = image
        return image
    }
}

struct DemoUsage: View {
    var compact = false
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "asterisk").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                .frame(width: 11, height: 11).background(Color.orange, in: RoundedRectangle(cornerRadius: 2))
            Text("5h").fontWeight(.semibold)
            Text("94%").foregroundStyle(Color.seafoam).fontWeight(.bold)
            if !compact { Text("3h43m").foregroundStyle(Color.tertiaryInk) }
            Text("|").foregroundStyle(.white.opacity(0.2))
            if !compact { Text("7d").fontWeight(.semibold) }
            Text("63%").foregroundStyle(Color.seafoam).fontWeight(.bold)
            if !compact { Text("5d20h").foregroundStyle(Color.tertiaryInk) }
        }.font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.white.opacity(0.8)).fixedSize()
    }
}
