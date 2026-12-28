import SwiftUI
import IslandCore

@main struct IslandPhoneApp: App {
    @StateObject private var model = PhoneModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PhoneRoot(model:model)
                .preferredColorScheme(.dark).tint(Ink.blue)
                .onChange(of:phase,initial:true) { _, value in
                    if value == .active { model.resume() }
                    else if value == .background { model.suspend() }
                }
                .overlay {
                    if phase == .background {
                        ZStack { Ink.background.ignoresSafeArea(); PhoneIslandMark() }
                    }
                }
        }
    }
}

struct PhoneRoot: View {
    @ObservedObject var model: PhoneModel
    var body: some View {
        NavigationStack(path:$model.path) {
            Group {
                if model.live {
                    PhoneList(model:model)
                } else {
                    ConnectionHome(model:model)
                }
            }
            .toolbar(.hidden,for:.navigationBar)
            .navigationDestination(for:UUID.self) { id in
                SessionDetail(model:model,id:id)
            }
        }
        .sheet(isPresented:$model.deviceListVisible) { MacList(model:model) }
        .fullScreenCover(isPresented:$model.scannerVisible) { PairScanner(model:model) }
        .sheet(item:$model.preview) { file in PreviewWindow(preview:file) }
        .alert(words("连接这台 Mac？","Connect to this Mac?"),
               isPresented:Binding(get:{model.invite != nil && !model.scannerVisible},set:{if !$0 {model.invite = nil}}),
               presenting:model.invite) { invite in
            Button(words("连接","Connect")) { model.pair(invite) }
            Button(words("取消","Cancel"),role:.cancel) {}
        } message: { invite in Text(invite.name + " · " + invite.host) }
        .alert(item:$model.notice) { info in
            Alert(title:Text(info.title),message:Text(info.message),dismissButton:.default(Text(words("知道了","OK"))))
        }
    }
}

enum SessionScope: String, CaseIterable, Identifiable {
    case all, pending, active, finished
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return words("全部","All")
        case .pending: return words("待处理","Pending")
        case .active: return words("运行中","Working")
        case .finished: return words("已结束","Finished")
        }
    }
    func accepts(_ item: PhoneSession) -> Bool {
        switch self {
        case .all: return true
        case .pending: return item.needsAttention
        case .active: return item.phase.active
        case .finished: return item.phase.finished || item.phase == .idle
        }
    }
}

struct PhoneList: View {
    @ObservedObject var model: PhoneModel
    @State private var scope: SessionScope = .all
    @State private var searching = false
    @State private var query = ""
    @FocusState private var focused: Bool
    private var filtered: [PhoneSession] {
        model.sessions.filter { item in
            scope.accepts(item) && (query.isEmpty || [item.title,item.project,item.agentName,item.model,item.message]
                .contains(where:{$0.localizedCaseInsensitiveContains(query)}))
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                title
                if searching {
                    HStack {
                        Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                        TextField(words("搜索项目或会话","Search projects and sessions"),text:$query)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focused)
                        if !query.isEmpty { Button { query = "" } label:{Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)} }
                    }.padding(13).phoneCard(radius:14).onAppear { focused = true }
                }
                filters
                if model.snapshot?.detailsEnabled == false {
                    HStack(alignment:.top,spacing:10) {
                        Image(systemName:"lock").foregroundStyle(Ink.blue)
                        Text(words("Mac 只共享了状态。要查看对话或处理请求，请在 Mac 上管理这台手机的权限。",
                                   "This Mac only shares status. Manage permissions on your Mac to see details or answer requests."))
                    }.font(.footnote).foregroundStyle(.secondary).padding(15).phoneCard()
                }
                if filtered.isEmpty {
                    VStack(spacing:12) {
                        Image(systemName:query.isEmpty ? "checkmark.circle" : "magnifyingglass").font(.largeTitle).foregroundStyle(Ink.subtle)
                        Text(query.isEmpty ? words("暂无会话","No sessions yet") : words("未找到匹配的会话","No matches"))
                            .font(.headline)
                        Text(query.isEmpty ? words("在 Mac 上启动一个 Agent，活动会自动出现在这里。", "Start an agent on your Mac. Sessions appear automatically.") :
                             words("试试项目名或 Agent 名称。","Try searching for a project or agent name."))
                            .multilineTextAlignment(.center).font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.horizontal,20).padding(.vertical,60).frame(maxWidth:.infinity)
                } else {
                    LazyVStack(spacing:12) {
                        ForEach(filtered) { item in
                            NavigationLink(value:item.id) { SessionCard(item:item) }.buttonStyle(.plain)
                                .accessibilityHint(words("查看会话详情","View session details"))
                        }
                    }
                }
                if let snapshot = model.snapshot, snapshot.totalCount > snapshot.sessions.count {
                    Text(words("手机显示最近 \(snapshot.sessions.count) 个会话。","Showing the latest \(snapshot.sessions.count) sessions."))
                        .font(.footnote).foregroundStyle(.secondary).frame(maxWidth:.infinity)
                }
                if model.isDemo {
                    Button(words("退出示例","Leave demo")) { model.manualClose() }
                        .font(.subheadline.weight(.medium)).frame(maxWidth:.infinity).padding(.vertical,8)
                }
            }.padding(.horizontal,18).padding(.top,8).padding(.bottom,28)
        }
        .background(Ink.background.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .refreshable { model.refresh();try? await Task.sleep(for:.milliseconds(350)) }
    }

    private var title: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack(spacing:10) {
                Image(systemName:"laptopcomputer").font(.system(size:18,weight:.medium)).foregroundStyle(.white.opacity(0.82))
                Text(model.snapshot?.deviceName ?? "Mac").font(.subheadline.weight(.semibold)).lineLimit(1)
                if model.isDemo {
                    Text(words("示例","Demo")).font(.caption2.bold()).foregroundStyle(Ink.orange)
                        .padding(.horizontal,7).padding(.vertical,4).background(Ink.orange.opacity(0.12),in:Capsule())
                } else {
                    Circle().fill(Ink.green).frame(width:7,height:7).accessibilityLabel(words("已连接","Connected"))
                }
                Spacer()
                Button { model.deviceListVisible = true } label: {
                    Image(systemName:"ellipsis").font(.system(size:18,weight:.medium)).frame(width:36,height:36)
                        .background(.white.opacity(0.08),in:Circle())
                }.foregroundStyle(.white).accessibilityLabel(words("管理设备","Manage devices"))
            }
            HStack(alignment:.center) {
                Text(words("会话","Sessions")).font(.largeTitle.bold())
                Text(String(model.sessions.count)).font(.title2.weight(.medium)).monospacedDigit().foregroundStyle(Ink.subtle)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration:0.18)) {
                        searching.toggle()
                        if !searching { query = "" }
                    }
                } label:{
                    Image(systemName:searching ? "xmark" : "magnifyingglass")
                        .font(.system(size:18,weight:.medium)).foregroundStyle(.white.opacity(0.78)).frame(width:36,height:36)
                }.accessibilityLabel(words("搜索","Search"))
            }
        }
    }

    private var filters: some View {
        Picker("",selection:$scope) {
            ForEach(SessionScope.allCases) { item in
                let count = model.sessions.filter(item.accepts).count
                Text(item == .pending && count > 0 ? item.label + " " + String(count) : item.label).tag(item)
            }
        }
        .labelsHidden().pickerStyle(.segmented)
    }
}

struct SessionCard: View {
    let item: PhoneSession
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:8) {
                AgentBadge(agent:item.agent,size:26)
                Text(item.agentName).font(.subheadline.weight(.semibold)).lineLimit(1)
                if !item.project.isEmpty {
                    Text("·").foregroundStyle(Ink.subtle)
                    Text(item.project).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if item.pinned { Image(systemName:"pin.fill").font(.caption).foregroundStyle(Ink.subtle) }
                Spacer(minLength:4)
                PhaseLabel(phase:item.phase).fixedSize()
            }
            HStack(alignment:.firstTextBaseline,spacing:6) {
                if item.unread { Circle().fill(Ink.blue).frame(width:7,height:7).offset(y:-2) }
                Text(item.title).font(.headline).lineLimit(2).frame(maxWidth:.infinity,alignment:.leading)
                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.27))
            }
            if item.phase == .approval && !item.command.isEmpty {
                HStack(spacing:7) {
                    Text("$").foregroundStyle(Ink.orange)
                    Text(item.command).foregroundStyle(.white.opacity(0.82)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength:0)
                }.font(.system(.footnote,design:.monospaced)).padding(10).background(.black.opacity(0.30),in:RoundedRectangle(cornerRadius:10))
            } else if let question = item.questions.first?.question, !question.isEmpty {
                Text(question).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            } else if !item.message.isEmpty || !item.plan.isEmpty {
                Text(!item.message.isEmpty ? item.message : item.plan.replacingOccurrences(of:"## ",with:"").replacingOccurrences(of:"\n",with:" "))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing:7) {
                if item.remote { Image(systemName:"network").font(.caption) }
                if !item.model.isEmpty { Text(item.model).font(.caption).lineLimit(1) }
                if let percent = item.contextPercent {
                    Text("·").font(.caption)
                    Image(systemName:"circle.dotted").font(.caption2)
                    Text("\(percent)%").font(.caption.monospacedDigit())
                }
                Spacer()
                RelativeAge(date:item.updated)
            }.foregroundStyle(Ink.subtle)
        }
        .padding(16).frame(maxWidth:.infinity,alignment:.leading).phoneCard()
        .contentShape(RoundedRectangle(cornerRadius:19))
    }
}
