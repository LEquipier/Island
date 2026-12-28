import IslandCore
import SwiftUI

struct FollowUpView: View {
    let event: IslandEvent
    let submit: (String) async throws -> String
    let cancel: () -> Void
    let dismiss: () -> Void
    @State private var text = ""
    @State private var output = ""
    @State private var error = ""
    @State private var inFlight = false
    @State private var confirm = false
    @FocusState private var editing: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(tr("继续追问", "Follow up")).font(.title2.weight(.semibold))
            HStack(spacing: 8) {
                Text(event.agentName).font(.headline)
                Text(event.title.nonempty ?? event.prompt.oneLine).lineLimit(1).foregroundStyle(.secondary)
            }
            Text(event.cwd + "\n" + event.sessionID)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                .textSelection(.enabled).lineLimit(4)
            if output.isEmpty {
                TextEditor(text: $text).focused($editing).scrollContentBackground(.hidden)
                    .font(.body).frame(minHeight: 95).padding(8)
                    .background(.primary.opacity(0.054), in: RoundedRectangle(cornerRadius: 9))
                    .disabled(inFlight)
                Text(
                    tr(
                        "仅继续这条本地 CLI 会话。发送将使用当前登录账号和相应额度。",
                        "Continue this local CLI session using your current account and quota.")
                )
                .font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView { Text(output).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
            }
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled) }
            Spacer(minLength: 0)
            HStack {
                if inFlight {
                    ProgressView().controlSize(.small)
                    Text(tr("等待回复…", "Waiting for reply…")).foregroundStyle(.secondary)
                    Spacer()
                    Button(tr("停止等待", "Stop waiting"), role: .destructive) { cancel() }
                } else {
                    Spacer()
                    Button(tr("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                    if output.isEmpty {
                        Button(tr("发送…", "Send…")) { confirm = true }
                            .buttonStyle(.borderedProminent).disabled(
                                text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf8.count > 16384)
                    }
                }
            }
        }.padding(24).padding(.top, 22)
            .onAppear { editing = true }
            .onDisappear { if inFlight { cancel() } }
            .alert(tr("发送到这个会话？", "Send to this session?"), isPresented: $confirm) {
                Button(tr("取消", "Cancel"), role: .cancel) {}
                Button(tr("确认发送", "Confirm and send")) {
                    let message = text
                    error = ""
                    inFlight = true
                    Task { @MainActor in
                        defer { inFlight = false }
                        do { output = try await submit(message) } catch { self.error = error.localizedDescription }
                    }
                }
            } message: {
                Text(
                    "\(event.agentName) · \(event.sessionID)\n\(event.cwd)\n\n\(text.prefix(360))\n\n"
                        + tr("将使用当前 CLI 账号，可能消耗额度。", "This uses your current CLI account and may consume quota."))
            }
    }
}
