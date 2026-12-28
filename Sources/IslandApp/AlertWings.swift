import IslandCore
import SwiftUI

/// Presentation data contains no tokens or account identifiers. A warning
/// opens Usage, never an operation that spends a balance or a reset card.
struct UsageGlance: Equatable, Identifiable {
    enum Kind: String { case warning, exhausted, restored, lowBalance, cardsAdded, cardsExpiring }
    let id: UUID
    var kind: Kind
    let provider: String
    let window: String
    let value: Double?
    let cardCount: Int?
    let date: Date?
    let message: String

    init(
        id: UUID = UUID(), kind: Kind, provider: String, window: String = "", value: Double? = nil,
        cardCount: Int? = nil, date: Date? = nil, message: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.provider = String(provider.oneLine.prefix(60))
        self.window = String(window.oneLine.prefix(22))
        self.value = value.flatMap { $0.isFinite ? min(100, max(0, $0)) : nil }
        self.cardCount = cardCount.map { max(0, $0) }
        self.date = date
        self.message = String(message.oneLine.prefix(140))
    }

    var isCard: Bool { kind == .cardsAdded || kind == .cardsExpiring }
    var color: Color {
        switch kind {
        case .warning, .cardsExpiring: return .tangerine
        case .exhausted, .lowBalance: return .rose
        case .restored, .cardsAdded: return .seafoam
        }
    }
    var title: String {
        switch kind {
        case .warning: return tr("用量预警", "Usage warning")
        case .exhausted: return tr("额度已用完", "Limit reached")
        case .lowBalance: return tr("余额不足", "Low balance")
        case .restored: return tr("额度已恢复", "Limit reset")
        case .cardsAdded: return tr("重置卡到账", "Reset card received")
        case .cardsExpiring: return tr("重置卡即将过期", "Reset card expiring")
        }
    }
    func detail(at time: Date) -> String {
        switch kind {
        case .warning, .exhausted:
            guard let value else { return title }
            let percent = Int(value.rounded())
            return tr("已使用 \(percent)%", "\(percent)% used")
        case .lowBalance: return message.nonempty ?? title
        case .restored: return title
        case .cardsAdded: return message.nonempty ?? title
        case .cardsExpiring:
            guard let date else { return message.nonempty ?? title }
            let seconds = date.timeIntervalSince(time)
            guard seconds > 0 else { return tr("已过期", "Expired") }
            let remaining =
                seconds >= 86400
                ? "\(Int(seconds / 86400))d \(Int(seconds / 3600) % 24)h"
                : seconds >= 3600
                    ? "\(Int(seconds / 3600))h \(Int(seconds / 60) % 60)m" : "\(max(1, Int(ceil(seconds / 60))))m"
            return tr("还剩 \(remaining)", "\(remaining) left")
        }
    }
}

struct AlertWings: View {
    let item: UsageGlance
    let cutout: CGFloat
    let width: CGFloat
    let animated: Bool
    let showUsage: () -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var entered = false
    private var wing: CGFloat { max(0, (width - cutout) * 0.5) }
    private var moving: Bool { animated && !reduce }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: showUsage) {
                HStack(spacing: 7) {
                    if item.isCard {
                        ResetCardMark(received: item.kind == .cardsAdded, entered: entered || !moving)
                    } else {
                        ZStack {
                            Circle().stroke(.white.opacity(0.14), lineWidth: 2)
                            Circle().trim(
                                from: 0,
                                to: entered || !moving ? ((item.kind == .restored ? 100 : item.value ?? 100) / 100) : 0
                            )
                            .stroke(item.color, style: .init(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(moving ? .smooth(duration: 0.35).delay(0.09) : nil, value: entered)
                            Image(systemName: item.kind == .restored ? "checkmark" : "exclamationmark")
                                .font(.system(size: 9, weight: .heavy)).foregroundStyle(item.color)
                        }.frame(width: 17, height: 17)
                    }
                    Text(item.provider).fontWeight(.semibold).truncationMode(.tail)
                    if let count = item.cardCount, item.isCard {
                        Text((item.kind == .cardsAdded ? "+" : "×") + String(count))
                            .foregroundStyle(item.color).fontWeight(.bold).layoutPriority(1)
                    } else if !item.window.isEmpty {
                        Text(item.window).foregroundStyle(.white.opacity(0.64)).layoutPriority(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 12).padding(.trailing, 5)
                .frame(width: wing).contentShape(Rectangle())
            }.accessibilityLabel(item.provider + " · " + item.title)
            Color.clear.frame(width: cutout)
            HStack(spacing: 4) {
                Button(action: showUsage) {
                    Group {
                        if item.kind == .cardsExpiring && animated {
                            TimelineView(.periodic(from: .now, by: 60)) { context in
                                Text(item.detail(at: context.date))
                            }
                        } else {
                            Text(item.detail(at: Date()))
                        }
                    }.fontWeight(.semibold).foregroundStyle(item.color)
                        .frame(maxWidth: .infinity, alignment: .trailing).contentShape(Rectangle())
                }
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 20, height: 20)
                        .background(.white.opacity(0.1), in: Circle()).contentShape(Rectangle())
                }.accessibilityLabel(tr("关闭", "Close"))
            }.padding(.leading, 5).padding(.trailing, 9).frame(width: wing)
        }
        .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.82)
        .help(item.title + (item.message.isEmpty ? "" : "\n" + item.message))
        .onAppear { if moving { entered = true } }
    }
}

private struct ResetCardMark: View {
    let received: Bool
    let entered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.3))
                .frame(width: 19, height: 13).rotationEffect(.degrees(-12)).offset(x: -2, y: -1)
            RoundedRectangle(cornerRadius: 3)
                .fill(
                    LinearGradient(
                        colors: received ? [Color(red: 0.74, green: 1, blue: 0.89), .seafoam] : [.yellow, .tangerine],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .frame(width: 20, height: 14)
                .overlay {
                    Image(systemName: received ? "arrow.clockwise" : "clock")
                        .font(.system(size: 9, weight: .bold)).foregroundStyle(.black.opacity(0.75))
                }
                .rotation3DEffect(.degrees(entered ? 0 : -96), axis: (x: 0.15, y: 1, z: 0), perspective: 0.65)
                .offset(y: entered ? 0 : 6)
                .animation(reduce ? nil : .spring(duration: 0.45, bounce: 0.2).delay(0.08), value: entered)
        }.frame(width: 23, height: 19)
    }
}

struct CompactPulse: View {
    let outline: IslandContour
    let signal: CompactSignal
    var body: some View {
        ZStack {
            outline.stroke(signal.phase.ink.opacity(0.9), lineWidth: 2)
            outline.stroke(signal.phase.ink.opacity(0.55), lineWidth: 8).blur(radius: 5)
        }
        .keyframeAnimator(initialValue: 0.0, trigger: signal.sequence) { view, amount in
            view.opacity(amount)
        } keyframes: { _ in
            CubicKeyframe(0.85, duration: 0.18)
            CubicKeyframe(0.35, duration: 0.30)
            CubicKeyframe(0.67, duration: 0.22)
            CubicKeyframe(0, duration: 0.64)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
