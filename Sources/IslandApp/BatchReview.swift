import IslandCore
import SwiftUI

/// Holds an immutable list of complete requests for one session while it is
/// reviewed. A changed queue requires another explicit review.
struct BatchReview: View {
    @ObservedObject var model: IslandModel
    let session: IslandSession
    @State private var review: [IslandEvent] = []
    @State private var decision: IslandReply.Action?
    private var multiple: Bool {
        session.pending.count > 1
            && session.pending.allSatisfy { $0.phase == .approval && $0.requestID != nil && !$0.isWebRequest }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("还有 \(session.pending.count-1) 个请求等待处理", "\(session.pending.count-1) more requests pending"))
                    .font(.system(size: model.settings.fontSize - 1)).foregroundStyle(.secondary)
                Spacer()
                if multiple {
                    Button(review.isEmpty ? tr("批量审阅", "Review all") : tr("返回单条", "Review one")) {
                        review = review.isEmpty ? session.pending : []
                        decision = nil
                    }.buttonStyle(.plain).foregroundStyle(Color.tangerine)
                }
            }
            if !review.isEmpty && multiple {
                if review != session.pending {
                    Button(tr("请求列表已变化，重新审阅", "Requests changed. Review again.")) {
                        review = session.pending
                        decision = nil
                    }.buttonStyle(IslandButtonStyle())
                } else {
                    ForEach(Array(review.enumerated()), id: \.offset) { n, e in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(n+1). \(e.tool)").fontWeight(.semibold).foregroundStyle(Color.tangerine)
                            if !e.message.isEmpty {
                                Text(e.message).foregroundStyle(Color.secondaryInk).textSelection(.enabled)
                            }
                            if let diff = e.metadata["diff"]?.nonempty {
                                DiffBlock(path: e.command, diff: diff, size: model.settings.fontSize)
                            } else {
                                Text(e.command).textSelection(.enabled).font(
                                    .system(size: model.settings.fontSize, design: .monospaced)
                                )
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
                    }
                    if let action = decision {
                        let actionTitle =
                            action == .allow
                            ? tr("确认允许 \(review.count) 项", "Confirm \(review.count) approvals")
                            : tr("确认拒绝 \(review.count) 项", "Confirm \(review.count) denials")
                        HStack {
                            Button(tr("取消", "Cancel")) { decision = nil }.buttonStyle(IslandButtonStyle())
                            Button(actionTitle) { _ = model.answerReviewed(review, action) }
                                .buttonStyle(
                                    IslandButtonStyle(fill: action == .allow ? .tangerine : .rose, text: .black))
                        }
                    } else {
                        HStack {
                            Button(tr("全部拒绝", "Deny all")) { decision = .deny }.buttonStyle(IslandButtonStyle())
                            Button(tr("全部允许", "Allow all")) { decision = .allow }.buttonStyle(
                                IslandButtonStyle(fill: .white.opacity(0.90), text: .black))
                        }
                    }
                }
                Divider()
            }
        }
    }
}
extension IslandModel {
    @discardableResult func answerReviewed(_ events: [IslandEvent], _ action: IslandReply.Action) -> Bool {
        guard let first = events.first, events.count > 1, action == .allow || action == .deny,
            let session = visible.first(where: { $0.id == first.key }), session.pending == events,
            events.allSatisfy({
                $0.phase == .approval && $0.key == first.key && $0.requestID != nil && !$0.isWebRequest
            })
        else { return false }
        for event in events {
            guard answer(event, .init(action)) else { return false }
        }
        return true
    }
}
