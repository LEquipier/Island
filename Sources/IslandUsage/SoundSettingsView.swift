import SwiftUI
import AppKit
import UniformTypeIdentifiers

public struct SoundSettingsView: View {
    @ObservedObject var center: UsageCenter
    @State private var assets: [SoundAsset] = []
    @State private var packs: [SoundPack] = []
    @State private var showRegistry = false
    @State private var importError = ""
    @State private var importing = false
    @State private var removeAsset: SoundAsset?
    @State private var removePack: SoundPack?
    @State private var selectedEvent: SoundEvent?

    public init(center: UsageCenter) { self.center = center }

    private let systemSounds = ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"]

    public var body: some View {
        VStack(alignment: .leading, spacing: 29) {
            general
            categories(uText("会话", "Sessions"), [.sessionStart, .taskComplete, .taskError])
            categories(uText("交互", "Interactions"), [.inputRequired, .taskAcknowledge])
            categories(uText("系统", "System"), [.resourceLimit, .idleReminder, .usageWarning, .usageReset, .userSpam])
            quietHours
            theme
            custom
        }
        .onAppear(perform: reload)
        .onChange(of: center.soundRevision) { _, _ in reload() }
        .sheet(isPresented: $showRegistry, onDismiss: reload) { RegistryView(center: center) }
        .alert(uText("无法导入音效", "Could not import sound"), isPresented: Binding(get: { !importError.isEmpty }, set: { if !$0 { importError = "" } })) {
            Button(uText("好", "OK")) { importError = "" }
        } message: { Text(importError) }
        .alert(uText("删除音效？", "Remove sound?"), isPresented: Binding(get: { removeAsset != nil }, set: { if !$0 { removeAsset = nil } }), presenting: removeAsset) { item in
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("删除", "Remove"), role: .destructive) {
                do {
                    try center.library.remove(item)
                    center.preferences.eventSounds = center.preferences.eventSounds.filter { $0.value != item.id }
                    reload()
                } catch { importError = uText("文件不可用。", "File unavailable.") }
            }
        } message: { item in Text(item.label) }
        .alert(uText("卸载声音包？", "Remove sound pack?"), isPresented: Binding(get: { removePack != nil }, set: { if !$0 { removePack = nil } }), presenting: removePack) { pack in
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("卸载", "Remove"), role: .destructive) {
                do {
                    try center.library.remove(pack)
                    if center.preferences.soundTheme == pack.id { center.preferences.soundTheme = "builtin" }
                    reload()
                } catch { importError = uText("声音包不可用。", "The sound pack is unavailable.") }
            }
        } message: { pack in Text(pack.title) }
    }

    private var general: some View {
        UsageGroup("") {
            UsageToggle(uText("启用音效", "Enable sounds"), $center.preferences.soundsEnabled)
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(uText("音量", "Volume")).font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Text("\(Int((center.preferences.volume * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded)).monospacedDigit()
                        .frame(width: 45, height: 22)
                        .overlay(Capsule().stroke(.primary.opacity(0.14)))
                }
                Slider(value: $center.preferences.volume, in: 0...1, step: 0.01)
                    .controlSize(.small).accessibilityLabel(uText("音量", "Volume"))
            }.padding(.top, 9).padding(.bottom, 17)
        }
    }

    private var quietHours: some View {
        let isQuiet = center.preferences.quietHours && center.preferences.soundsEnabled && center.preferences.volume > 0 && center.preferences.soundMuted()
        return UsageGroup(uText("静音时段", "Quiet hours"),
                          isQuiet ? uText("当前处于静音时段，所有声音已静音。", "Quiet hours are active. Sounds are muted.") :
                            uText("结束时间早于开始时间时，静音会延续到第二天。", "An earlier end time carries quiet hours into the next day.")) {
            UsageToggle(uText("在指定时段内静音", "Mute during selected hours"), $center.preferences.quietHours)
            if center.preferences.quietHours {
                Divider()
                UsageRow(uText("时间范围", "Time range")) {
                    HStack(spacing: 8) {
                        DatePicker(uText("开始", "Start"), selection: clock($center.preferences.quietStartMinutes), displayedComponents: [.hourAndMinute])
                        Text("–").foregroundStyle(.secondary)
                        DatePicker(uText("结束", "End"), selection: clock($center.preferences.quietEndMinutes), displayedComponents: [.hourAndMinute])
                    }.fixedSize()
                }
            }
        }
    }

    private func clock(_ minutes: Binding<Int>) -> Binding<Date> {
        let calendar = Calendar.current
        return Binding(get: {
            calendar.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: .now) ?? .now
        }, set: { value in
            minutes.wrappedValue = calendar.component(.hour, from: value) * 60 + calendar.component(.minute, from: value)
        })
    }

    private var theme: some View {
        UsageGroup(uText("声音主题", "Sound theme")) {
            UsageRow(uText("主题", "Theme")) {
                Picker("", selection: $center.preferences.soundTheme) {
                    Text(uText("内置 8-bit", "Built-in 8-bit")).tag("builtin")
                    ForEach(packs) { pack in Text(pack.title).tag(pack.id) }
                }.labelsHidden().accessibilityLabel(uText("主题", "Theme")).frame(maxWidth: 205)
                if let pack = packs.first(where: { $0.id == center.preferences.soundTheme }) {
                    Button { removePack = pack } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help(uText("卸载声音包", "Remove pack"))
                }
            }
            Divider()
            HStack {
                if importing { ProgressView().controlSize(.mini) }
                Button(uText("导入声音包…", "Import a pack…")) { choosePack() }.disabled(importing || center.isPreview)
                Spacer()
                Button(uText("浏览声音包…", "Browse sound packs…")) { showRegistry = true }.disabled(center.isPreview)
            }.controlSize(.small).padding(.vertical, 10)
        }
    }

    private func categories(_ title: String, _ cases: [SoundEvent]) -> some View {
        UsageGroup(title) {
            ForEach(cases, id: \.self) { event in
                let labels = event.labels
                if cases.first != event { Divider() }
                HStack(spacing: 6) {
                    Text(labels.title).font(.system(size: 12.5, weight: .medium))
                    Image(systemName: "info.circle.fill").font(.system(size: 11.5)).foregroundStyle(.secondary.opacity(0.6)).help(labels.detail)
                    Spacer(minLength: 4)
                    HStack(spacing: 10) {
                        Menu {
                            Button(uText("关闭", "Off")) { center.preferences.eventSounds[event.rawValue] = "off" }
                            Button(uText("使用当前主题", "Current theme")) { center.preferences.eventSounds[event.rawValue] = "theme" }
                            Button(uText("内置 8-bit", "Built-in 8-bit")) { center.preferences.eventSounds[event.rawValue] = "builtin" }
                            Divider()
                            Menu(uText("Apple 系统", "Apple system")) {
                                ForEach(systemSounds, id: \.self) { name in
                                    Button(name) { center.preferences.eventSounds[event.rawValue] = "system:" + name }
                                }
                            }
                            if !assets.isEmpty {
                                Menu(uText("我的音效", "My sounds")) {
                                    ForEach(assets) { asset in Button(asset.label) { center.preferences.eventSounds[event.rawValue] = asset.id } }
                                }
                            }
                            Divider()
                            Button(uText("导入音效…", "Import sound…")) { chooseAudio(event) }.disabled(center.isPreview)
                        } label: {
                            Text(choice(event)).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(maxWidth: 151, alignment: .trailing)
                            .padding(.trailing, 28)
                            .overlay(alignment: .trailing) {
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                                    .frame(width: 20, height: 20).background(.primary.opacity(0.1), in: Circle()).allowsHitTesting(false)
                            }
                        Button {
                            preview(event)
                        } label: { Image(systemName: selectedEvent == event ? "speaker.wave.2.circle.fill" : "play.circle.fill").font(.system(size: 16)).frame(width: 18, height: 18) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .disabled(center.preferences.eventSounds[event.rawValue] == "off" || center.isPreview)
                        .help(uText("试听", "Preview")).accessibilityLabel(uText("试听", "Preview") + " " + labels.title)
                    }
                }.frame(minHeight: 44)
            }
        }
    }

    private func choice(_ event: SoundEvent) -> String {
        let id = center.preferences.eventSounds[event.rawValue] ?? "theme"
        if id == "off" { return uText("关闭", "Off") }
        if id.hasPrefix("system:") { return String(id.dropFirst(7)) }
        if id.hasPrefix("custom:") { return assets.first { $0.id == id }?.label ?? uText("自定义 · 文件缺失", "Custom · missing") }
        if id == "theme", let pack = packs.first(where: { $0.id == center.preferences.soundTheme }), pack.sounds[event.cesp] != nil { return pack.title }
        return id == "theme" ? "Island" : uText("内置 8-bit", "Built-in 8-bit")
    }

    private var custom: some View {
        UsageGroup(uText("我的音效", "My sounds")) {
            if assets.isEmpty {
                Text(uText("还没有导入的音效。", "No custom sounds yet.")).font(.system(size: 12)).foregroundStyle(.secondary).padding(.vertical, 12)
                Divider()
            }
            ForEach(assets) { asset in
                UsageRow(asset.label) {
                    Button {
                        var value = center.preferences
                        value.eventSounds[SoundEvent.taskComplete.rawValue] = asset.id
                        center.audio.play(.taskComplete, preferences: value, preview: true)
                    } label: { Image(systemName: "play.fill") }.buttonStyle(.plain).help(uText("试听", "Preview"))
                    Button { removeAsset = asset } label: { Image(systemName: "trash") }.buttonStyle(.plain).help(uText("删除音效", "Remove sound"))
                }
                Divider()
            }
            Button(uText("添加音效…", "Add sound…")) { chooseAudio(nil) }.controlSize(.small).padding(.vertical, 10).disabled(center.isPreview)
        }
    }

    private func preview(_ event: SoundEvent) {
        if center.audio.play(event, preferences: center.preferences, preview: true) {
            selectedEvent = event
            Task {
                try? await Task.sleep(for: .milliseconds(550))
                if selectedEvent == event { selectedEvent = nil }
            }
        }
    }

    private func reload() {
        assets = center.library.assets()
        packs = center.library.packs()
    }

    private func chooseAudio(_ event: SoundEvent?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = event == nil
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        defer { reload() }
        do {
            for url in panel.urls {
                let value = try center.library.addFile(url)
                if let event { center.preferences.eventSounds[event.rawValue] = value.id }
            }
        } catch { importError = uText("请选择 20 MB 以内的 WAV、AIFF、MP3、AAC、FLAC 或 M4A。", "Choose a WAV, AIFF, MP3, AAC, FLAC or M4A file up to 20 MB.") }
    }

    private func choosePack() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.zip, .folder]
        panel.message = uText("选择 CESP 声音包文件夹或 .zip 文件", "Select a CESP sound pack folder or .zip file.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                let library = center.library
                let pack = try await Task.detached(priority: .utility) { try library.importPack(url) }.value
                reload()
                center.preferences.soundTheme = pack.id
            } catch { importError = uText("无法读取声音包，请检查 openpeon.json 和 sounds 文件夹。", "Check the pack's openpeon.json and sounds directory.") }
        }
    }
}

private struct RegistryView: View {
    @ObservedObject var center: UsageCenter
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var packs: [PackRegistryItem] = []
    @State private var installed: Set<String> = []
    @State private var downloading = ""
    @State private var loading = false
    @State private var error = ""
    @State private var page = 50

    private var filtered: [PackRegistryItem] {
        if search.isEmpty { return packs }
        return packs.filter { [$0.name, $0.display_name, $0.language ?? "", $0.description ?? ""].joined(separator: " ").localizedCaseInsensitiveContains(search) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(uText("声音包", "Sound packs")).font(.title2.bold())
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button(uText("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction).disabled(!downloading.isEmpty)
            }
            TextField(uText("搜索…", "Search…"), text: $search).textFieldStyle(.roundedBorder)
            if !error.isEmpty {
                HStack {
                    Text(error).foregroundStyle(.red).font(.caption)
                    Button(uText("重试", "Retry")) { Task { await load() } }
                }
            }
            let results = filtered
            HStack {
                Text(uText("共 \(results.count) 个声音包", "\(results.count) sound packs")).foregroundStyle(.secondary)
                Spacer()
                Link("PeonPing Registry", destination: URL(string: "https://github.com/PeonPing/registry")!)
            }.font(.caption)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(results.prefix(page))) { entry in
                        UsageRow(entry.display_name, [entry.language, entry.license].compactMap { $0 }.joined(separator: " · ")) {
                            if installed.contains(entry.id) {
                                Button(uText("使用", "Use")) { center.preferences.soundTheme = entry.id; dismiss() }
                            } else if entry.id == downloading {
                                ProgressView().controlSize(.mini)
                            } else if entry.canInstall {
                                Button(uText("安装", "Install")) { install(entry) }.disabled(!downloading.isEmpty)
                            } else { Link(uText("查看来源", "Source"), destination: entry.webLink) }
                        }
                        Divider()
                    }
                    if results.count > page { Button(uText("显示更多", "Show more")) { page += 50 }.padding(.top, 8) }
                    if results.isEmpty && !loading { Text(uText("没有匹配的声音包。", "No matching sound packs.")).foregroundStyle(.secondary) }
                }.padding(.trailing, 5)
            }
        }
        .padding(22).frame(width: 478, height: 520)
        .task { await load() }
        .interactiveDismissDisabled(!downloading.isEmpty)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        error = ""
        installed = Set(center.library.packs().map(\.id))
        do { packs = try await PackRegistryItem.index() }
        catch { self.error = uText("无法加载声音包索引。", "The registry could not be loaded.") }
    }
    private func install(_ entry: PackRegistryItem) {
        downloading = entry.id
        error = ""
        Task {
            defer { downloading = "" }
            do {
                let result = try await entry.install(to: center.library)
                installed.insert(result.id)
                center.preferences.soundTheme = result.id
                center.soundRevision += 1
            } catch { self.error = uText("下载或校验失败。", "Download or verification failed.") }
        }
    }
}
