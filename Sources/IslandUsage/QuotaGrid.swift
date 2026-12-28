import SwiftUI

/// Use the tallest intrinsic card in each row. An incomplete last row shares
/// all the available width rather than leaving an empty grid cell.
struct QuotaGrid: Layout {
    struct Plan {
        let frames: [CGRect]
        let height: CGFloat
        init(width: CGFloat, count: Int, measure: (Int, CGFloat) -> CGFloat) {
            let gap: CGFloat = 8
            let columns = max(1, min(4, Int((width + gap) / 250)))
            var result = [CGRect]()
            var y: CGFloat = 0
            for start in stride(from: 0, to: count, by: columns) {
                let n = min(columns, count - start)
                let w = max(0, (width - CGFloat(n - 1) * gap) / CGFloat(n))
                let rowHeight = (0..<n).map { measure(start + $0, w) }.max() ?? 0
                for i in 0..<n {
                    result.append(CGRect(x: CGFloat(i) * (w + gap), y: y, width: w, height: rowHeight))
                }
                y += rowHeight + gap
            }
            frames = result
            height = max(0, y - gap)
        }
    }
    private func plan(_ width: CGFloat, _ views: Subviews) -> Plan {
        Plan(width: width, count: views.count) { i, w in
            views[i].sizeThatFits(ProposedViewSize(width: w, height: nil)).height.rounded(.up)
        }
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 608
        return CGSize(width: width, height: plan(width, subviews).height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (child, frame) in zip(subviews, plan(bounds.width, subviews).frames) {
            child.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                proposal: ProposedViewSize(frame.size))
        }
    }
}

extension UsageCenter.CardResult {
    var title: String {
        switch self {
        case .updated: return uText("已更新", "Updated")
        case .unchanged: return uText("暂无新读数", "No new reading")
        case .failed: return uText("刷新失败", "Refresh failed")
        }
    }
}

struct QuotaRefreshIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var spinning = false

    var body: some View {
        if reduce {
            Image(systemName: "hourglass").foregroundStyle(.white)
        } else {
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .frame(width: 11, height: 11)
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .onAppear {
                    withAnimation(.linear(duration: 0.75).repeatForever(autoreverses: false)) { spinning = true }
                }
        }
    }
}

struct QuotaRefreshButton: View {
    let accounts: [UsageReading]
    @ObservedObject var center: UsageCenter
    @State private var hovering = false
    @State private var busy = false
    var body: some View {
        let active = busy || accounts.contains(where: center.cardBusy)
        let provider = accounts.first?.provider ?? ""
        let results = accounts.compactMap { center.cardResults[$0.id] }
        let feedback: UsageCenter.CardResult? = results.contains(.failed) ? .failed :
            (results.contains(.updated) ? .updated : results.first)
        let status = active ? uText("读取用量…", "Reading usage…") : feedback?.title ?? ""
        let title = uText("刷新用量", "Refresh usage") + " · " + (accounts.first?.name ?? "")
        Button {
            guard !active else { return }
            busy = true
            Task { @MainActor in
                for account in accounts { _ = await center.refreshCard(account) }
                busy = false
            }
        } label: {
            Group {
                if active {
                    QuotaRefreshIndicator()
                } else if let feedback, !hovering {
                    switch feedback {
                    case .updated: Image(systemName: "checkmark").foregroundStyle(Color.quotaGreen)
                    case .unchanged: Image(systemName: "equal")
                    case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.quotaRed)
                    }
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(hovering || active ? 1 : 0.64))
            .frame(width: 22, height: 22)
            .background(.white.opacity(hovering ? 0.13 : 0), in: Circle())
            .contentShape(Rectangle())
        }
        .onHover { hovering = $0 }
        .disabled(active || !center.preferences.enabled)
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(status)
        .accessibilityIdentifier("island.quota.refresh." + provider)
        .help(status.isEmpty ? title : title + " · " + status)
    }
}
