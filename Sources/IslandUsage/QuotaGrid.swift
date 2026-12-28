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

struct QuotaRefreshButton: View {
    let accounts: [UsageReading]
    @ObservedObject var center: UsageCenter
    @Binding var results: [String: UsageCenter.CardResult]
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var hovering = false
    @State private var busy = false
    @State private var feedbackTask: Task<Void, Never>?
    var body: some View {
        let active =
            busy
            || accounts.contains { center.refreshingCards.contains($0.id) || center.networkBusy.contains($0.provider) }
        let provider = accounts.first?.provider ?? ""
        let title = uText("刷新用量", "Refresh usage") + " · " + (accounts.first?.name ?? "")
        Button {
            guard !active else { return }
            busy = true
            feedbackTask?.cancel()
            results = [:]
            Task { @MainActor in
                for account in accounts {
                    results[account.id] = await center.refreshCard(account)
                }
                busy = false
                feedbackTask = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    results = [:]
                }
            }
        } label: {
            Group {
                if active && !reduce {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: active ? "hourglass" : "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(hovering ? 1 : 0.64))
                }
            }
            .frame(width: 22, height: 22)
            .background(.white.opacity(hovering ? 0.13 : 0), in: Circle())
            .contentShape(Rectangle())
        }
        .onHover { hovering = $0 }
        .disabled(active || !center.preferences.enabled)
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("island.quota.refresh." + provider)
        .help(title)
        .onDisappear {
            feedbackTask?.cancel()
            results = [:]
        }
    }
}
