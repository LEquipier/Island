import SwiftUI
import IslandCore

struct SessionDetail: View {
    @ObservedObject var model: PhoneModel
    let id: UUID
    @State private var request: PhoneAction?
    @State private var text = ""
    @State private var draft = QuestionDraft(questions:[])
    @State private var showHistory = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let item = model.current(id) {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        header(item)
                        if !item.history.isEmpty {
                            DisclosureGroup(isExpanded:$showHistory) {
                                VStack(alignment:.leading,spacing:14) {
                                    ForEach(item.history.indices,id:\.self) { index in
                                        let entry = item.history[index]
                                        if !entry.prompt.isEmpty { message(entry.prompt,outgoing:true) }
                                        if !entry.message.isEmpty { message(entry.message,outgoing:false) }
                                    }
                                }.padding(.top,12)
                            } label: {
                                Text(words("之前的对话","Earlier turns")).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                            }
                        }
                        if !item.prompt.isEmpty { message(item.prompt,outgoing:true) }
                        if !item.message.isEmpty && item.phase != .question { message(item.message,outgoing:false) }
                        if !item.command.isEmpty {
                            infoPanel(item.tool.isEmpty ? words("命令","Command") : item.tool,icon:"terminal") {
                                Text(item.command).font(.system(.subheadline,design:.monospaced)).textSelection(.enabled)
                                    .frame(maxWidth:.infinity,alignment:.leading).lineSpacing(4)
                            }
                        }
                        if !item.questions.isEmpty { questions(item) }
                        if !item.plan.isEmpty {
                            infoPanel(words("执行计划","Plan"),icon:"list.bullet.clipboard") {
                                MarkdownBody(text:item.plan)
                            }
                        }
                        if !item.tasks.isEmpty { taskList(item.tasks) }
                        if !item.diff.isEmpty {
                            infoPanel(words("代码变更","Changes"),icon:"arrow.triangle.branch") {
                                DiffBlock(text:item.diff)
                            }
                        }
                        if !item.documents.isEmpty { documents(item) }
                        if let answer = model.lastAnswer[id] { message(answer,outgoing:false) }
                        if item.needsAttention && !item.canReply {
                            Label(words("请返回 Mac 处理这条请求。","Complete this request on your Mac."),systemImage:"macbook")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if model.snapshot?.detailsEnabled == false {
                            Label(words("在 Mac 上允许共享会话内容后，可查看详情。", "Enable session details for this phone on the Mac."),systemImage:"lock.fill")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if item.canReply && item.phase == .plan {
                            TextField(words("希望调整的地方（可选）","Optional feedback"),text:$text,axis:.vertical)
                                .lineLimit(2...5).padding(14).phoneCard(radius:16)
                        }
                    }.padding(18)
                }
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge:.bottom,spacing:0) {
                    if model.pending?.session == item.id {
                        HStack { ProgressView();Text(words("正在等待 Mac…","Waiting for your Mac…")) }
                            .font(.subheadline).foregroundStyle(.secondary).frame(maxWidth:.infinity).padding(.vertical,20)
                            .background(.ultraThinMaterial)
                    } else if item.canReply || item.canFollowUp {
                        controls(item)
                    }
                }
                .onChange(of:item.questions,initial:true) { _, value in draft = QuestionDraft(questions:value) }
                .onChange(of:item.permit) { _, token in
                    if let request, token != request.permit { self.request = nil; model.failure(CompanionFailure.changed) }
                }
                .sheet(item:$request) { action in
                    ConfirmAction(item:item,action:action,demo:model.isDemo) {
                        request = nil
                        model.send(action)
                        text = ""
                    }
                }
            } else {
                ContentUnavailableView(words("会话已结束","Session ended"),systemImage:"checkmark.circle")
            }
        }
        .background(Ink.background.ignoresSafeArea())
        .toolbar(.visible,for:.navigationBar)
        .navigationTitle(model.isDemo ? words("示例会话","Demo session") : model.snapshot?.deviceName ?? "Island")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                if !model.isDemo {
                    Button { model.refresh() } label:{ Image(systemName:"arrow.clockwise") }
                        .accessibilityLabel(words("刷新","Refresh"))
                }
            }
        }
    }

    private func header(_ item:PhoneSession) -> some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:9) {
                AgentBadge(agent:item.agent,size:31)
                Text(item.agentName).font(.subheadline.weight(.semibold)).lineLimit(1)
                if !item.project.isEmpty {
                    Text("·").foregroundStyle(Ink.subtle)
                    Text(item.project).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength:2)
                PhaseLabel(phase:item.phase)
            }
            Text(item.title).font(.title2.bold()).fixedSize(horizontal:false,vertical:true)
            HStack(spacing:7) {
                if !item.model.isEmpty { Text(item.model).lineLimit(1) }
                if let percent = item.contextPercent {
                    if !item.model.isEmpty { Text("·") }
                    Image(systemName:"circle.dotted")
                    Text(words("上下文 \(percent)%", "Context \(percent)%"))
                }
                Spacer()
                RelativeAge(date:item.updated)
            }.font(.caption).foregroundStyle(Ink.subtle)
        }
    }

    private func infoPanel<Content:View>(_ title:String,icon:String,@ViewBuilder content:()->Content) -> some View {
        VStack(alignment:.leading,spacing:12) {
            Label(title,systemImage:icon).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            content()
        }.frame(maxWidth:.infinity,alignment:.leading).padding(16).phoneCard()
    }

    private func message(_ value:String,outgoing:Bool) -> some View {
        HStack(alignment:.top,spacing:0) {
            if outgoing { Spacer(minLength:20) }
            Text(value).font(.body).lineSpacing(4).textSelection(.enabled)
                .padding(outgoing ? 14 : 0).foregroundStyle(.white.opacity(0.93))
                .background(outgoing ? Ink.blue.opacity(0.15) : .clear,in:RoundedRectangle(cornerRadius:18))
            if !outgoing { Spacer(minLength:8) }
        }.frame(maxWidth:.infinity,alignment:outgoing ? .trailing : .leading)
    }

    @ViewBuilder private func questions(_ item:PhoneSession) -> some View {
        if let current = draft.question {
            VStack(alignment:.leading,spacing:13) {
                HStack {
                    Label(current.header.isEmpty ? words("问题","Question") : current.header,systemImage:"questionmark.bubble")
                        .foregroundStyle(Ink.violet).font(.subheadline.weight(.semibold))
                    Spacer()
                    if draft.questions.count > 1 {
                        Text("\(draft.index+1) / \(draft.questions.count)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(current.question).font(.headline).fixedSize(horizontal:false,vertical:true)
                if current.multiSelect { Text(words("可多选","Choose one or more")).font(.caption).foregroundStyle(Ink.subtle) }
                ForEach(current.options.indices,id:\.self) { i in
                    let option = current.options[i]
                    let selected = draft.values(for:current).contains(option.label)
                    Button {
                        if let reply = draft.choose(i) { stage(reply,item) }
                    } label:{
                        HStack(alignment:.top,spacing:10) {
                            Image(systemName:selected ? "checkmark.circle.fill" : (current.multiSelect ? "square" : "circle"))
                                .foregroundStyle(selected ? Ink.blue : Ink.subtle)
                            VStack(alignment:.leading,spacing:5) {
                                Text(option.label).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                                if !option.description.isEmpty {
                                    Text(option.description).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                                }
                            }
                            Spacer(minLength:0)
                        }
                        .padding(14)
                        .background(selected ? Ink.blue.opacity(0.12) : Ink.card,in:RoundedRectangle(cornerRadius:15))
                        .overlay(RoundedRectangle(cornerRadius:15).strokeBorder(selected ? Ink.blue.opacity(0.65) : .white.opacity(0.045)))
                    }.buttonStyle(.plain).disabled(!item.canReply)
                }
                if current.allowText && item.canReply {
                    TextField(current.options.isEmpty ? words("输入回答","Your answer") : words("其他回答","Other answer"),
                              text:Binding(get:{draft.text[current.id] ?? ""},set:{draft.text[current.id] = $0}),axis:.vertical)
                        .lineLimit(1...5).padding(14).phoneCard(radius:15)
                }
            }
        }
    }

    private func taskList(_ tasks:[PhoneTask]) -> some View {
        infoPanel(words("任务","Tasks"),icon:"checklist") {
            VStack(alignment:.leading,spacing:10) {
                ForEach(tasks.indices,id:\.self) { index in
                    let item = tasks[index]
                    let completed = item.status == "completed"
                    let running = item.status == "in_progress"
                    HStack(alignment:.firstTextBaseline,spacing:10) {
                        Image(systemName:completed ? "checkmark.circle.fill" : (running ? "circle.dotted":"circle"))
                            .foregroundStyle(completed ? Ink.green : (running ? Ink.blue : Ink.subtle))
                        Text(item.title).font(.subheadline).foregroundStyle(completed ? .secondary : .primary)
                    }
                }
            }
        }
    }

    private func documents(_ item:PhoneSession) -> some View {
        infoPanel(words("文件预览","File previews"),icon:"folder") {
            VStack(spacing:12) {
                ForEach(item.documents) { file in
                    Button {
                        guard let grant = item.permit else { return }
                        model.send(.init(kind:.preview,session:item.id,permit:grant,document:file.id))
                    } label:{
                        HStack(spacing:10) {
                            Image(systemName:file.kind == .image ? "photo" : "doc.text").foregroundStyle(Ink.blue)
                            Text(file.name).lineLimit(1).truncationMode(.middle).foregroundStyle(.white)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount:Int64(file.size),countStyle:.file)).font(.caption).foregroundStyle(.secondary)
                            Image(systemName:"chevron.right").font(.caption).foregroundStyle(Ink.subtle)
                        }
                    }.disabled(model.pending != nil)
                }
            }
        }
    }

    private func controls(_ item:PhoneSession) -> some View {
        VStack(spacing:8) {
            if item.canFollowUp {
                HStack(alignment:.bottom,spacing:9) {
                    TextField(words("发送追问","Send a follow-up"),text:$text,axis:.vertical)
                        .lineLimit(1...5).padding(.horizontal,16).padding(.vertical,13).phoneCard(radius:22)
                    Button {
                        if let permit = item.permit { request = .init(kind:.followUp,session:item.id,permit:permit,text:text.trimmingCharacters(in:.whitespacesAndNewlines)) }
                    } label: {
                        Image(systemName:"arrow.up").font(.title3.weight(.semibold)).foregroundStyle(.black)
                            .frame(width:44,height:44).background(Ink.blue,in:Circle())
                    }.accessibilityLabel(words("发送","Send"))
                     .disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || text.utf8.count > 8192)
                }
            } else if item.phase == .question {
                HStack(spacing:10) {
                    if draft.index > 0 {
                        Button(words("上一步","Back")) { draft.previous() }.buttonStyle(PhoneButtonStyle(color:.white,primary:false))
                    }
                    let last = draft.index + 1 == draft.questions.count
                    Button(last ? words("提交回答","Submit answer") : words("下一个","Next")) {
                        if let reply = draft.advance() { stage(reply,item) }
                    }.buttonStyle(PhoneButtonStyle()).opacity(draft.canAdvance ? 1 : 0.38).disabled(!draft.canAdvance)
                }
            } else {
                HStack(spacing:10) {
                    Button(words("拒绝","Deny")) { stage(.init(.deny),item) }
                        .buttonStyle(PhoneButtonStyle(color:Ink.red,primary:false))
                    if item.phase == .plan && !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                        Button(words("发送反馈","Send feedback")) { stage(.init(.feedback,text:text),item) }
                            .buttonStyle(PhoneButtonStyle())
                    } else {
                        Button(item.phase == .plan ? words("批准计划","Approve plan") : words("允许一次","Allow once")) {
                            stage(.init(.allow),item)
                        }.buttonStyle(PhoneButtonStyle())
                    }
                }
            }
        }.disabled(model.pending != nil)
            .padding(.horizontal,18).padding(.top,12).padding(.bottom,8).background(.ultraThinMaterial)
    }

    private func stage(_ reply:IslandReply,_ item:PhoneSession) {
        guard let permit = item.permit else { return }
        request = .init(kind:.reply,session:item.id,permit:permit,reply:reply)
    }
}

private struct ConfirmAction: View {
    let item: PhoneSession
    let action: PhoneAction
    let demo: Bool
    let submit: () -> Void
    @Environment(\.dismiss) private var dismiss
    private var title: String {
        switch action.reply?.action {
        case .allow: return item.phase == .plan ? words("批准这份计划？","Approve this plan?") : words("仅允许这一次？","Allow just this once?")
        case .deny: return words("拒绝这条请求？","Deny this request?")
        case .feedback: return words("发送修改建议？","Send feedback?")
        case .answer: return words("提交这份回答？","Submit this answer?")
        default: return words("发送追问？","Send this follow-up?")
        }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    Text(title).font(.title2.bold())
                    Text(item.agentName + " · " + item.project).font(.subheadline).foregroundStyle(.secondary)
                    Text(item.title).font(.headline)
                    if let reply = action.reply, reply.action == .answer {
                        ForEach(item.questions,id:\.id) { question in
                            Text(question.question).foregroundStyle(.secondary)
                            Text((reply.answers[question.id] ?? []).joined(separator:", ")).fontWeight(.medium)
                        }
                    } else {
                        let bodyText = action.kind == .followUp ? action.text :
                            (action.reply?.action == .feedback ? action.reply?.text ?? "" : [item.command,item.diff,item.plan,item.message].filter{!$0.isEmpty}.joined(separator:"\n\n"))
                        Text(bodyText).font(.system(.subheadline,design:.monospaced)).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(14).phoneCard()
                    }
                    if demo {
                        Text(words("示例操作不会发往 Mac。","Demo actions never leave this phone.")).font(.footnote).foregroundStyle(Ink.orange)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(22)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button(words("取消","Cancel")) { dismiss() } } }
            .safeAreaInset(edge:.bottom) {
                Button(words("确认并提交","Confirm and submit")) { submit();dismiss() }
                    .buttonStyle(PhoneButtonStyle(color:action.reply?.action == .deny ? Ink.red : Ink.blue)).padding(.horizontal,20).padding(.vertical,10)
            }.background(Ink.background.ignoresSafeArea())
        }.presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
    }
}

private struct MarkdownBody: View {
    let text:String
    var body: some View {
        let lines = text.components(separatedBy:"\n")
        VStack(alignment:.leading,spacing:6) {
            ForEach(lines.indices,id:\.self) { index in
                let line = lines[index]
                if line.hasPrefix("#") {
                    Text(String(line.drop(while:{$0 == "#" || $0 == " "}))).font(.headline).padding(.top,index == 0 ? 0 : 5)
                } else if line.isEmpty { Color.clear.frame(height:2) }
                else {
                    let inline = (try? AttributedString(markdown:line,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
                    Text(inline).font(.subheadline).lineSpacing(4)
                }
            }
        }.textSelection(.enabled).environment(\.openURL,OpenURLAction { _ in .discarded })
    }
}

private struct DiffBlock: View {
    let text:String
    var body: some View {
        let lines = text.components(separatedBy:"\n")
        ScrollView(.horizontal) {
            LazyVStack(alignment:.leading,spacing:4) {
                ForEach(lines.indices,id:\.self) { index in
                    let line = lines[index]
                    Text(line).foregroundStyle(line.hasPrefix("+") ? Ink.green : (line.hasPrefix("-") ? Ink.red : Ink.subtle))
                        .fixedSize(horizontal:true,vertical:true)
                }
            }.font(.system(.footnote,design:.monospaced)).textSelection(.enabled)
        }
    }
}

struct PreviewWindow: View {
    let preview: PhonePreview
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1
    var body: some View {
        NavigationStack {
            Group {
                if preview.file.kind == .text, let text = String(data:preview.bytes,encoding:.utf8) {
                    ScrollView([.vertical,.horizontal]) {
                        Text(text).font(.system(.footnote,design:.monospaced)).fixedSize().textSelection(.enabled).padding(18)
                    }
                } else if let image = UIImage(data:preview.bytes) {
                    VStack {
                        ScrollView([.vertical,.horizontal]) {
                            Image(uiImage:image).resizable().scaledToFit()
                                .frame(width:max(1,UIScreen.main.bounds.width-32) * zoom).padding(16)
                                .onTapGesture(count:2) { withAnimation { zoom = zoom > 1 ? 1 : 2 } }
                        }
                        Slider(value:$zoom,in:1...4).padding(.horizontal,24).accessibilityLabel(words("缩放","Zoom"))
                        if preview.file.kind == .pdf { Text(words("仅预览 PDF 首页","First page only")).font(.footnote).foregroundStyle(.secondary) }
                    }
                } else { ContentUnavailableView(words("无法预览","Preview unavailable"),systemImage:"doc") }
            }
            .navigationTitle(preview.file.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button(words("完成","Done")) { dismiss() } } }
        }
    }
}
