import SwiftUI
import IslandCore

extension Color {
    static let quotaGreen = Color(red: 0.18, green: 0.83, blue: 0.43)
    static let quotaGold = Color(red: 1, green: 0.69, blue: 0.24)
    static let quotaRed = Color(red: 1, green: 0.36, blue: 0.34)
    static let quotaBlue = Color(red: 0.34, green: 0.64, blue: 1)
    static func quota(_ percent: Double) -> Color {
        percent >= 95 ? .quotaRed : percent >= 75 ? .quotaGold : .quotaGreen
    }
    static func providerTint(_ key: String) -> Color {
        switch key {
        case "claude": return Color(red: 0.91, green: 0.47, blue: 0.32)
        case "codex": return Color(red: 0.22, green: 0.53, blue: 0.97)
        case "agy", "antigravity": return Color(red: 0.38, green: 0.35, blue: 0.96)
        case "gemini", "deepseek", "dsh": return Color(red: 0.34, green: 0.44, blue: 0.99)
        case "opencode", "cursor": return Color(red: 0.28, green: 0.30, blue: 0.35)
        case "hermes": return Color(red: 0.94, green: 0.58, blue: 0.13)
        case "kimi": return Color(red: 0.14, green: 0.31, blue: 0.8)
        default: return Color(red: 0.11, green: 0.66, blue: 0.62)
        }
    }
}

struct ProviderIcon: View {
    var id: String
    var symbol: String? = nil
    var side: CGFloat
    private var fallbackSymbol: String {
        switch id {
        case "gemini": return "sparkle"
        case "agy", "antigravity": return "sparkles"
        case "hermes": return "paperplane.fill"
        case "opencode": return "square.inset.filled"
        case "dsh", "deepseek": return "water.waves"
        case "pi": return "function"
        case "cursor": return "cube.fill"
        default: return "chart.bar.fill"
        }
    }
    var body: some View {
        ZStack {
            if id != "codex" {
                RoundedRectangle(cornerRadius: side * 0.23, style: .continuous).fill(Color.providerTint(id))
            }
            if id == "codex" {
                Canvas { context, size in
                    // Six interlaced lobes, drawn directly at the target size on transparent black.
                    context.translateBy(x: size.width / 2, y: size.height / 2)
                    context.scaleBy(x: size.width / 24, y: size.height / 24)
                    var lobe = Path()
                    lobe.move(to: CGPoint(x: -3.1, y: -1.8))
                    lobe.addLine(to: CGPoint(x: 2.8, y: -5.2))
                    lobe.addCurve(to: CGPoint(x: 10, y: -4.3), control1: CGPoint(x: 5.2, y: -6.7), control2: CGPoint(x: 8.2, y: -6.1))
                    lobe.addCurve(to: CGPoint(x: 9.5, y: 4.3), control1: CGPoint(x: 12.2, y: -1.7), control2: CGPoint(x: 11.7, y: 2.2))
                    for _ in 0..<6 {
                        context.stroke(lobe, with: .foreground, style: .init(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                        context.rotate(by: .degrees(60))
                    }
                }
            } else if id == "claude" {
                Canvas { context, size in
                    let radius = size.width / 2
                    let origin = CGPoint(x: radius, y: radius)
                    var lines = Path()
                    for i in 0..<13 {
                        let theta = CGFloat(i) * 2 * .pi / 13
                        let scale = radius * (i % 3 == 1 ? 0.62 : 0.77)
                        lines.move(to: origin)
                        lines.addLine(to: CGPoint(x: origin.x + cos(theta) * scale, y: origin.y + sin(theta) * scale))
                    }
                    context.stroke(lines, with: .color(.white), style: .init(lineWidth: max(0.8, radius * 0.15), lineCap: .round))
                }
            } else {
                Image(systemName: symbol ?? fallbackSymbol).font(.system(size: side * 0.62, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

public struct UsageHeader: View {
    @ObservedObject var center: UsageCenter
    let compact: Bool

    public init(center: UsageCenter, compact: Bool = false) {
        self.center = center
        self.compact = compact
    }

    public var body: some View {
        if center.preferences.enabled && (!compact || center.preferences.showCollapsed) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let reading = center.preferredReading {
                    let source = center.preferences.sources.first { $0.id == reading.provider }
                    let detail = help(reading)
                    ViewThatFits(in: .horizontal) {
                        if compact && reading.windows.count == 1 {
                            line(reading, source: source, date: context.date, countdown: true, labels: true, pair: false, cards: false)
                        }
                        if !compact {
                            line(reading, source: source, date: context.date, countdown: true, labels: true, pair: true, cards: true)
                            line(reading, source: source, date: context.date, countdown: true, labels: true, pair: true, cards: false)
                        }
                        line(reading, source: source, date: context.date, countdown: false, labels: true, pair: true, cards: false)
                        line(reading, source: source, date: context.date, countdown: false, labels: false, pair: true, cards: false)
                        line(reading, source: source, date: context.date, countdown: false, labels: false, pair: false, cards: false)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(detail))
                    .help(detail)
                } else if !compact {
                    HStack(spacing: 5) {
                        Image(systemName: "chart.bar.fill")
                        Text(center.isRefreshing ? uText("读取用量…", "Reading usage…") : uText("查看用量", "Usage"))
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                }
            }
            .lineLimit(1)
            .frame(maxWidth: compact ? 92 : 199, minHeight: 18, maxHeight: 22, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private func line(_ reading: UsageReading, source: UsageSource?, date: Date,
                      countdown: Bool, labels: Bool, pair: Bool, cards: Bool) -> some View {
        let size: CGFloat = compact ? 10 : 11.5
        let remaining = center.preferences.remaining
        let amounts = source?.display == .value || source?.display == .total
        let items = pair ? Array(reading.windows.prefix(2)) : [reading.tightest].compactMap { $0 }
        let showBalance = (amounts || items.isEmpty || (cards && (reading.provider.hasPrefix("custom.") || reading.provider == "codex"))) &&
            source?.display != .windows
        return HStack(spacing: compact ? 3 : 4) {
            ProviderIcon(id: reading.provider, symbol: source?.symbol, side: 13)
                .foregroundStyle(.white)
                .overlay(alignment: .bottomTrailing) {
                    if center.refreshError(for: reading) != nil {
                        Circle().fill(Color.quotaGold).frame(width: 5, height: 5)
                            .overlay(Circle().stroke(.black, lineWidth: 1))
                    }
                }
            if !amounts {
                ForEach(items.indices, id: \.self) { i in
                    let window = items[i]
                    if i > 0 { Capsule().fill(.white.opacity(0.23)).frame(width: 1, height: 8) }
                    if labels { Text(window.label).fontWeight(.bold).foregroundStyle(.white.opacity(0.76)) }
                    Text("\(window.percent(remaining: remaining))%").fontWeight(.heavy).foregroundStyle(center.health(window, in: reading, now: date).color)
                    if countdown, let value = window.countdown(now: date) {
                        Text(value).fontWeight(.medium).foregroundStyle(.white.opacity(0.40))
                    }
                }
            }
            if let amount = reading.balance, showBalance {
                Text(center.preferences.displayBalance(amount, provider: reading.provider, compact: true))
                    .fontWeight(.bold).foregroundStyle(amount.value > 0 ? Color.quotaGreen : .quotaRed)
                if let limit = amount.limit, source?.display == .total && pair {
                    Text("/ " + center.preferences.displayBalance(amount, provider: reading.provider, value: limit, compact: true))
                        .foregroundStyle(.white.opacity(0.45))
                }
            } else if items.isEmpty || amounts {
                Text("—").foregroundStyle(.white.opacity(0.52))
            }
            if cards, center.preferences.showResetCards, let cards = reading.resetCards, cards.count > 0 {
                Image(systemName: "rectangle.stack.fill").font(.system(size: 9))
                Text("\(cards.count)").fontWeight(.bold)
            }
        }
        .font(.system(size: size, weight: .medium, design: .monospaced)).foregroundStyle(Color.quotaGold)
        .monospacedDigit().fixedSize(horizontal: true, vertical: false)
    }

    private func help(_ reading: UsageReading) -> String {
        var lines = [[reading.name, center.accountTitle(reading), reading.plan].filter { !$0.isEmpty }.joined(separator: " · ")]
        for window in reading.windows {
            lines.append("\(window.fullLabel)   \(window.percent(remaining: center.preferences.remaining))%   \(UsageFormat.time(window.resetsAt)) · \(center.health(window, in: reading).explanation)")
        }
        lines.append(contentsOf: reading.balances.map { center.preferences.displayBalance($0, provider: reading.provider) })
        if let hint = center.lastKnownHint(for: reading) { lines.append(hint) }
        if center.preferences.showResetCards, let cards = reading.resetCards, cards.count > 0 {
            lines.append("RESET × \(cards.count)" + (cards.earliestExpiry.map { " · " + UsageFormat.time($0) } ?? ""))
        }
        return lines.joined(separator: "\n")
    }
}
