import IslandCore
import SwiftUI

struct InteractionCard: View {
    let model: IslandModel
    let revision: UInt64
    let session: IslandSession
    @FocusState private var inputFocused: Bool
    private var showSessionConfirmation: Bool { e.requestID != nil && model.confirmingSession == e.requestID }
    private var e: IslandEvent { session.current }
    private var font: CGFloat { model.settings.fontSize }
    private var allow: Bool { e.requestID != nil && !session.pending.isEmpty }
    private var hint: String { model.settings.modifierName }
    private var respondAt: String { e.hostName.nonempty ?? tr("终端", "Terminal") }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.pending.count > 1 { BatchReview(model: model, session: session) }
            switch e.phase {
            case .approval:
                if e.isWebRequest { webRequest } else { approval }
            case .question: question
            case .plan: plan
            default: EmptyView()
            }
            if !allow {
                Button {
                    model.jump(e)
                } label: {
                    HStack {
                        Image(systemName: "arrow.up.right.square")
                        Text(tr("前往\(respondAt)处理", "Review in \(respondAt)"))
                    }
                }.buttonStyle(IslandButtonStyle(fill: .white.opacity(0.90), text: .black))
            }
        }.font(.system(size: font))
            .onChange(of: inputFocused) { _, v in
                if let id = e.requestID { model.replyFocus(id, focused: v) }
            }
            .onDisappear { if let id = e.requestID { model.replyFocus(id, focused: false) } }
    }
    private func line(_ title: String, system: String, tint: Color = .tangerine) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: system)
            Text(title).fontWeight(.semibold)
            Spacer()
        }.foregroundStyle(tint).font(.system(size: font - 0.25, weight: .semibold))
    }
    @ViewBuilder private var webRequest: some View {
        if allow, let info = model.webInfo?(e) {
            line(tr("在浏览器中完成操作", "Continue in your browser"), system: "lock.shield.fill")
            VStack(alignment: .leading, spacing: 4) {
                Text(info.service).fontWeight(.semibold)
                Text(info.host).font(.system(size: font, design: .monospaced)).foregroundStyle(Color.sky)
                    .fixedSize(horizontal: false, vertical: true).environment(\.layoutDirection, .leftToRight)
                Text(
                    info.opened
                        ? tr("完成网页上的操作后，再通知 Codex 继续。", "Complete the web step before telling Codex to continue.")
                        : tr("先检查网址，再决定是否打开。", "Review the address before opening it.")
                )
                .foregroundStyle(Color.secondaryInk)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            HStack(spacing: 6) {
                Button(tr("拒绝", "Deny")) { model.answer(e, .init(.deny)) }.buttonStyle(IslandButtonStyle())
                if info.opened {
                    Button(tr("已完成，继续", "Done, continue")) { model.finishWebRequest(e) }
                        .buttonStyle(IslandButtonStyle(fill: .seafoam, text: .black))
                        .accessibilityIdentifier("island.web.continue")
                } else {
                    Button(tr("检查网址…", "Review address…")) { _ = model.openWebRequest(e) }
                        .buttonStyle(IslandButtonStyle(fill: .white.opacity(0.9), text: .black))
                        .accessibilityIdentifier("island.web.review")
                }
            }
        } else if allow {
            Text(tr("网页请求已失效", "Web request expired")).foregroundStyle(Color.secondaryInk)
            Button(tr("关闭", "Close")) { model.answer(e, .init(.passthrough)) }.buttonStyle(IslandButtonStyle())
        }
    }
    @ViewBuilder private var approval: some View {
        let path = e.command.oneLine
        let title = e.tool.nonempty ?? tr("权限请求", "Permission request")
        let diff = e.metadata["diff"] ?? ""
        line(title, system: "exclamationmark.triangle.fill")
        if !e.message.isEmpty && e.message != e.command && e.message != e.prompt && e.message != title {
            Text(e.message).foregroundStyle(.white.opacity(0.85)).textSelection(.enabled).fixedSize(
                horizontal: false, vertical: true)
        }
        if !diff.isEmpty {
            if e.command.hasPrefix("***") == false && e.command != path {
                Text(e.command).font(.system(size: font, design: .monospaced)).textSelection(.enabled)
            }
            DiffBlock(path: path.hasPrefix("***") ? "" : path, diff: diff, size: font)
        } else if !e.command.isEmpty {
            Text(e.command).font(.system(size: font, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
        } else if e.message.isEmpty {
            Text(tr("详情仅在原会话中可用", "Details are available in the original session.")).foregroundStyle(.secondary)
        }
        if allow {
            if showSessionConfirmation {
                Text(tr("仅在这次会话中允许同类请求。", "Allow similar requests for this session only."))
                    .font(.system(size: font)).foregroundStyle(Color.tangerine)
                HStack(spacing: 6) {
                    Button(tr("返回", "Back")) { model.confirmingSession = nil }.buttonStyle(IslandButtonStyle())
                    Button(tr("确认允许", "Confirm")) { model.answer(e, .init(.allowSession)) }
                        .buttonStyle(IslandButtonStyle(fill: Color.red.opacity(0.75)))
                }
            } else {
                HStack(spacing: 6) {
                    Button {
                        model.answer(e, .init(.deny))
                    } label: {
                        keyLabel(tr("拒绝", "Deny"), "N")
                    }.accessibilityIdentifier("island.decision.deny")
                        .buttonStyle(IslandButtonStyle())
                    Button {
                        model.answer(e, .init(.allow))
                    } label: {
                        keyLabel(tr("允许一次", "Allow Once"), "Y")
                    }.accessibilityIdentifier("island.decision.allow")
                        .buttonStyle(IslandButtonStyle(fill: .white.opacity(0.92), text: .black))
                    if e.metadata["allowSession"] == "true" {
                        Button(tr("本会话允许", "Allow in Session")) { model.confirmingSession = e.requestID }
                            .buttonStyle(IslandButtonStyle(fill: Color.tangerine.opacity(0.18), text: .tangerine))
                    }
                }.keyboardTarget(e.requestID.map { .decision($0) })
            }
        }
    }
    private func keyLabel(_ text: String, _ key: String) -> some View {
        HStack(spacing: 5) {
            Text(text)
            if model.revealKeys {
                Text(model.settings.hint(key == "Y" ? .approve : (key == "N" ? .deny : .submit))).font(
                    .system(size: 10, weight: .regular)
                ).opacity(0.7)
            }
        }
    }
    @ViewBuilder private var plan: some View {
        line(tr("退出计划模式", "Review plan"), system: "text.document.fill")
        RichBody(content: e.metadata["plan"]?.nonempty ?? e.message, size: font) { path in model.fileAction?(path, e) }
            .padding(9).background(.white.opacity(0.064), in: RoundedRectangle(cornerRadius: 7))
        if let permissions = e.metadata["permissions"]?.nonempty {
            Text(tr("请求的权限", "Requested permissions")).fontWeight(.semibold)
            Text(permissions).textSelection(.enabled)
        }
        if allow {
            input(
                placeholder: tr("告诉 \(e.agentName) 需要修改什么…", "Tell \(e.agentName) what to change…"),
                text: Binding(get: { model.feedback }, set: { model.feedback = $0 }),
                canSend: !model.feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ) {
                model.answer(e, .init(.feedback, text: model.feedback))
            }.keyboardTarget(e.requestID.map { .feedback($0) })
            HStack(spacing: 6) {
                Button {
                    model.answer(e, .init(.deny))
                } label: {
                    keyLabel(tr("拒绝", "Deny"), "N")
                }.buttonStyle(IslandButtonStyle())
                Button {
                    model.answer(e, .init(.allow))
                } label: {
                    keyLabel(tr("批准计划", "Approve Plan"), "Y")
                }.accessibilityIdentifier("island.plan.approve")
                    .buttonStyle(IslandButtonStyle(fill: .white.opacity(0.9), text: .black))
            }.keyboardTarget(e.requestID.map { .decision($0) })
        }
    }
    @ViewBuilder private var question: some View {
        let interactive = allow && model.currentRequestID == e.requestID
        let draft = interactive ? model.draft : QuestionDraft(questions: e.questions)
        HStack {
            line(tr("\(e.agentName) 的提问", "\(e.agentName)’s Question"), system: "bubble.left.and.bubble.right.fill")
            if draft.questions.count > 1 {
                Text("\(draft.index + 1) / \(draft.questions.count)").monospacedDigit().foregroundStyle(.secondary)
            }
        }
        if let q = draft.question {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if !q.header.isEmpty { Text("[\(q.header)]").foregroundStyle(Color.tangerine).fontWeight(.medium) }
                Text(q.question).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true).textSelection(
                    .enabled)
                if q.multiSelect { AgentBadge(text: tr("多选", "Multiple"), color: .tangerine) }
            }.font(.system(size: font + 0.6))
            VStack(spacing: 6) {
                ForEach(Array(q.options.enumerated()), id: \.offset) { n, option in
                    OptionLine(
                        item: option, number: n + 1, size: font,
                        chosen: draft.selected[q.id]?.contains(option.label) ?? false, multiple: q.multiSelect,
                        prefix: model.revealKeys ? hint : "", isInteractive: interactive
                    ) {
                        model.choose(n, for: e)
                    }.keyboardTarget(e.requestID.map { .option($0, draft.index, n) })
                }
            }
            if interactive && q.allowText {
                let text = Binding<String>(get: { model.draft.text[q.id] ?? "" }, set: { model.draft.text[q.id] = $0 })
                input(placeholder: tr("输入或粘贴回答…", "Type or paste an answer…"), text: text, canSend: draft.canAdvance) {
                    model.submit(for: e)
                }.keyboardTarget(e.requestID.map { .submit($0, draft.index) }, inEditor: true)
            }
            if interactive && (q.multiSelect || draft.index > 0 || !q.allowText && q.options.isEmpty) {
                HStack(spacing: 6) {
                    if draft.index > 0 {
                        Button(tr("上一题", "Previous")) { model.draft.previous() }.buttonStyle(IslandButtonStyle())
                    }
                    if q.multiSelect || q.options.isEmpty {
                        let label = draft.index + 1 < draft.questions.count ? tr("下一题", "Next") : tr("确认选择", "Submit")
                        Button {
                            model.submit(for: e)
                        } label: {
                            keyLabel("\(label) (\(draft.values(for:q).count))", "↩")
                        }
                        .buttonStyle(IslandButtonStyle(fill: .tangerine, text: .black)).disabled(!draft.canAdvance)
                        .keyboardTarget(e.requestID.map { .submit($0, draft.index) })
                    }
                }
            }
        } else {
            Text(e.message.nonempty ?? e.prompt).textSelection(.enabled)
        }
    }
    private func input(placeholder: String, text: Binding<String>, canSend: Bool, submit: @escaping () -> Void)
        -> some View
    {
        HStack(spacing: 6) {
            TextField(placeholder, text: text, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .frame(minHeight: 34)
                .focused($inputFocused)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7).strokeBorder(
                        inputFocused ? Color.tangerine.opacity(0.55) : Color.white.opacity(0.10))
                )
                .onSubmit { if canSend { submit() } }
                .onTapGesture { model.keyboardFocus?(true) }
            Button(action: submit) { Image(systemName: "paperplane.fill").frame(width: 18) }
                .buttonStyle(
                    IslandButtonStyle(
                        fill: canSend ? .tangerine : .white.opacity(0.12),
                        text: canSend ? .black : .white.opacity(0.55), height: 34, stretch: false)
                )
                .disabled(!canSend)
                .help(tr("提交回答", "Submit reply"))
        }
    }
}

private struct OptionLine: View {
    let item: IslandOption
    var number: Int, size: CGFloat, chosen: Bool, multiple: Bool, prefix: String, isInteractive: Bool
    let action: () -> Void
    @State private var over = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        Button(action: { if isInteractive { action() } }) {
            HStack(alignment: .top, spacing: 8) {
                Text(prefix + String(number)).font(.system(size: size - 1, weight: .bold))
                    .padding(.horizontal, 4).frame(minWidth: 18, minHeight: 18)
                    .foregroundStyle(chosen ? Color.black : Color.white)
                    .background(Color.tangerine.opacity(chosen ? 0.96 : 0.54), in: RoundedRectangle(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.label).foregroundStyle(.white).font(.system(size: size, weight: .semibold))
                    if !item.description.isEmpty {
                        Text(item.description).font(.system(size: size - 1)).foregroundStyle(.white.opacity(0.69))
                    }
                }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Image(systemName: multiple ? (chosen ? "checkmark.square.fill" : "square") : "chevron.right")
                    .font(.system(size: multiple ? size + 2 : size - 2)).foregroundStyle(
                        chosen ? Color.tangerine : Color.tertiaryInk
                    )
                    .padding(.top, 4)
            }
            .padding(.horizontal, 10).padding(.vertical, 8).frame(minHeight: 37)
            .background(
                Color.tangerine.opacity(chosen ? 0.28 : over && isInteractive ? 0.23 : 0.15),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.tangerine.opacity(chosen ? 0.7 : 0)))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("island.question.option.\(number)").onHover { over = $0 }
            .disabled(!isInteractive)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .animation(reduce ? nil : .smooth(duration: 0.16), value: chosen)
            .animation(reduce ? nil : .easeOut(duration: 0.10), value: over)
            .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

extension IslandEvent {
    var turnDurationLabel: String? {
        guard let seconds = metadata["turnElapsed"].flatMap(Double.init),
              seconds.isFinite, seconds > 0, seconds < 365 * 86400 else { return nil }
        let prefix = metadata["turnEstimated"] == "true" ? "≈" : ""
        if seconds < 1 { return prefix + "<1s" }
        let n = Int(seconds)
        if n >= 3600 { return prefix + "\(n / 3600)h \(n / 60 % 60)m" }
        if n >= 60 { return prefix + "\(n / 60)m \(n % 60)s" }
        return prefix + "\(n)s"
    }
}

private struct CompletionStamp: View {
    let event: IslandEvent
    let animated: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var drawn = false

    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                Circle().fill(Color.seafoam.opacity(0.18))
                Path { path in
                    path.move(to: CGPoint(x: 3.5, y: 7.3))
                    path.addLine(to: CGPoint(x: 6.2, y: 10))
                    path.addLine(to: CGPoint(x: 11.6, y: 4.7))
                }
                .trim(from: 0, to: drawn || !animated || reduce ? 1 : 0)
                .stroke(Color.seafoam, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 15, height: 15)
            .onAppear {
                guard animated, !reduce else { return }
                withAnimation(.easeOut(duration: 0.30).delay(0.12)) { drawn = true }
            }
            Text(event.phase.action)
            if let elapsed = event.turnDurationLabel {
                Text("· " + elapsed).monospacedDigit()
            }
        }
        .fixedSize()
        .foregroundStyle(Color.seafoam)
        .accessibilityElement(children: .combine)
    }
}

struct CompletionCard: View {
    let model: IslandModel
    let revision: UInt64
    var session: IslandSession
    private var items: [IslandEvent] { session.history.isEmpty ? [session.current] : session.history }
    var body: some View {
        let n = min(items.count - 1, max(0, model.pageIndex[session.id] ?? items.count - 1))
        let e = items[n]
        let size = model.settings.fontSize
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if !e.prompt.isEmpty {
                    Text(tr("你：", "You:")).foregroundStyle(.secondary)
                    Text(e.prompt.oneLine).lineLimit(1).truncationMode(.tail)
                } else {
                    Text(session.title).lineLimit(1)
                }
                Spacer()
                if items.count > 1 {
                    Button {
                        model.pageIndex[session.id] = n - 1
                    } label: {
                        Image(systemName: "chevron.left")
                    }.disabled(n == 0)
                    Text("\(n+1) / \(items.count)").monospacedDigit()
                    Button {
                        model.pageIndex[session.id] = n + 1
                    } label: {
                        Image(systemName: "chevron.right")
                    }.disabled(n == items.count - 1)
                }
                if model.canFollowUp?(session.event) == true && n == items.count - 1 {
                    Button {
                        model.followUp?(session.event)
                    } label: {
                        Image(systemName: "arrowshape.turn.up.left")
                    }
                    .help(tr("继续追问…", "Send follow-up…"))
                }
                if e.phase == .completed {
                    CompletionStamp(event: e, animated: model.allowsMotion && model.mode == .completion)
                        .id(e.metadata["turnID"] ?? String(e.timestamp.timeIntervalSince1970))
                } else {
                    Text(e.phase.action).foregroundStyle(e.phase == .failed ? Color.rose : Color.tertiaryInk)
                }
            }
            .buttonStyle(.plain).font(.system(size: size - 0.3, weight: .medium)).padding(.horizontal, 8).padding(
                .vertical, 6
            )
            .background(.white.opacity(0.029))
            LimitedColumn(maximum: model.settings.completionHeight, minimum: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    RichBody(content: e.message.nonempty ?? e.command.nonempty ?? e.phase.action, size: size) { path in
                        model.fileAction?(path, e)
                    }
                    if let files = e.metadata["files"],
                        let list = try? JSONDecoder().decode([String].self, from: Data(files.utf8))
                    {
                        ForEach(Array(list.prefix(40).enumerated()), id: \.offset) { _, path in
                            Button {
                                model.fileAction?(path, e)
                            } label: {
                                Label(path, systemImage: "doc").font(.system(size: size - 0.3)).lineLimit(1)
                                    .truncationMode(.middle)
                            }.buttonStyle(.plain).foregroundStyle(Color.sky)
                        }
                    }
                }.padding(8)
            }
        }.frame(maxWidth: .infinity).background(.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 7))
            .clipShape(RoundedRectangle(cornerRadius: 7))
    }
}
