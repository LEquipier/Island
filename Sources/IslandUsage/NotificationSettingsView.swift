import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

public struct NotificationSettingsView: View {
    @ObservedObject var center: UsageCenter
    @State private var configure = false
    @State private var detailedWarning = false
    @State private var focusBlocked = false
    @State private var bannerBlocked = false

    public init(center: UsageCenter) { self.center = center }

    public var body: some View {
        VStack(alignment: .leading, spacing: 29) {
            VStack(alignment: .leading, spacing: 10) {
                panel
                banners
            }
            reminder
            mobile
            quiet
        }
        .sheet(isPresented: $configure) { BarkSetup(center: center) }
        .alert(uText("不加密发送详细内容？", "Send details without encryption?"), isPresented: $detailedWarning) {
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("不加密发送", "Send unencrypted")) { center.preferences.barkDetailed = true }
        } message: {
            Text(uText("会话标题和内容片段会以可读形式经过 Bark 服务器。服务器运营者可能看到这些内容。",
                       "Conversation titles and excerpts will pass through the Bark server in readable form and could be seen by its operator."))
        }
    }

    private var panel: some View {
        UsageGroup(uText("面板通知", "Panel notifications")) {
            UsageToggle(uText("收到完成通知时展开面板", "Expand when a task finishes"), $center.preferences.expandOnCompletion,
                        uText("关闭后仅在灵动岛上轻微发光。", "When off, the island glows briefly."))
            Divider()
            UsageToggle(uText("需要你处理时展开面板", "Expand when input is needed"), $center.preferences.expandOnAttention,
                        uText("包括审批和提问。关闭后仅在岛上亮起铃铛。", "Approvals and questions light the bell when the panel stays closed."))
            Divider()
            UsageToggle(uText("子 Agent 完成时也提醒", "Include subagent completions"), $center.preferences.notifyChildren)

        }
    }

    private var reminder: some View {
        UsageGroup(uText("后续提醒", "Follow-up reminder")) {
            UsageRow(uText("再次提醒", "Remind again"), uText("延迟后再提醒一次。状态变化会取消，已在对应会话前台时保持安静。", "Remind once, unless the state changes or the session is in front.")) {
                Picker("", selection: $center.preferences.reminderSeconds) {
                    Text(uText("关闭", "Off")).tag(0)
                    ForEach([1, 2, 3, 5, 10, 30], id: \.self) { m in
                        Text(uText("\(m) 分钟后", "In \(m) min")).tag(m * 60)
                    }
                    Text(uText("1 小时后", "In an hour")).tag(3600)
                }.labelsHidden().fixedSize().accessibilityLabel(uText("再次提醒", "Remind again"))
            }
            if center.preferences.reminderSeconds > 0 {
                Divider()
                UsageRow(uText("启用时包括", "Include")) {
                    VStack(alignment: .leading, spacing: 9) {
                        reminderItem(uText("需要你回应", "Needs a response"), uText("审批和问题", "Approvals and questions"), $center.preferences.remindPending)
                        reminderItem(uText("已完成任务", "Completed tasks"), uText("仅在结果仍未读时", "Only unread results"), $center.preferences.remindCompleted)
                    }
                    .frame(maxWidth: 260, alignment: .leading)
                }
            }
        }
    }

    private func reminderItem(_ name: String, _ detail: String, _ binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 12.5, weight: .medium))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
        }.toggleStyle(.checkbox).controlSize(.regular)
    }

    private var quiet: some View {
        UsageGroup(uText("场景自动静默", "Quiet scenes"), uText("这些场景下暂停声音与自动展开，包括审批。未读结果仍会标记。",
                                                         "Pause sounds and automatic expansion, including approvals. Unread markers remain visible.")) {
            UsageToggle(uText("锁屏或屏幕睡眠", "Locked or sleeping display"), $center.preferences.quietWhenLocked)
            Divider()
            UsageToggle(uText("屏幕录制或共享", "Screen recording or sharing"), $center.preferences.quietDuringScreenSharing,
                        uText("跟随系统能检测到的投屏和窗口共享状态。", "Follows mirroring and window-sharing activity visible to macOS."))
            Divider()
            UsageToggle(uText("全屏应用", "Full-screen applications"), $center.preferences.quietInFullscreen)
            Divider()
            UsageToggle(uText("专注模式", "Focus"), Binding(get: { center.preferences.quietDuringFocus }, set: { state in
                if !state { center.preferences.quietDuringFocus = false; return }
                guard !center.isPreview else { return }
                Task {
                    let approved = await NotificationEnvironment.requestFocus()
                    focusBlocked = !approved
                    center.preferences.quietDuringFocus = approved
                }
            }), focusBlocked ? uText("未获「专注状态」访问权限。可在系统设置的隐私与安全性中检查。", "Check Focus Status access under Privacy & Security.") : "")
        }
    }

    private var mobile: some View {
        UsageGroup(uText("移动通知", "Mobile notifications"), uText("可镜像到 Apple Watch。审批和回复仍在 Mac 上完成。",
                                                           "Your Apple Watch can mirror notifications. Approve and reply on your Mac.")) {
            UsageToggle(uText("通知我的 iPhone", "Notify my iPhone"), Binding(get: { center.preferences.barkEnabled }, set: { value in
                if value && !center.preferences.barkConfigured { configure = true }
                else { center.preferences.barkEnabled = value }
            }), uText("需要在 iPhone 上安装免费的 Bark App。", "Requires the free Bark app on your iPhone."))
            Divider()
            UsageRow(uText("连接", "Connection")) {
                if !center.preferences.barkConfigured {
                    Text(uText("未配置", "Not configured")).font(.system(size: 12)).foregroundStyle(.secondary)
                } else if !center.barkStatus.isEmpty {
                    Label(center.barkStatus, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 12)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else {
                    Label("Bark", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Button(uText("配置…", "Configure…")) { configure = true }
            }
            if center.preferences.barkEnabled {
                Divider()
                UsageToggle(uText("仅在离开这台 Mac 时通知", "Only when away from this Mac"), $center.preferences.barkAwayOnly,
                            uText("锁屏、熄屏或闲置约 2 分钟视为离开。", "Locked, display asleep or idle for about two minutes."))
                Divider()
                UsageToggle(uText("包含对话详情", "Include conversation details"), Binding(get: { center.preferences.barkDetailed }, set: { value in
                    if !value { center.preferences.barkDetailed = false; return }
                    if let bytes = try? center.vault.get("bark"), let config = try? JSONDecoder().decode(BarkConfiguration.self, from: bytes), config.encrypted {
                        center.preferences.barkDetailed = true
                    } else { detailedWarning = true }
                }), uText("加入经过清洗的标题和最多 240 个字符的内容。", "Send a cleaned title and up to 240 characters from the conversation."))
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text(uText("通知事件", "Notify me about")).font(.system(size: 13))
                    LazyVGrid(columns: [.init(.adaptive(minimum: 117), alignment: .leading)], alignment: .leading, spacing: 8) {
                        event("approval", uText("审批请求", "Approvals"))
                        event("question", uText("提问", "Questions"))
                        event("completed", uText("已完成任务", "Completed tasks"))
                        event("warning", uText("警告", "Warnings"))
                        event("usage", uText("用量", "Usage"))
                    }
                }.padding(.vertical, 11)
            }
        }
    }

    private func event(_ key: String, _ title: String) -> some View {
        Toggle(title, isOn: Binding(get: { center.preferences.barkEvents.contains(key) }, set: { enabled in
            if enabled { center.preferences.barkEvents.insert(key) } else { center.preferences.barkEvents.remove(key) }
        })).toggleStyle(.checkbox).font(.system(size: 12))
    }

    private var banners: some View {
        UsageGroup("") {
            UsageToggle(uText("系统横幅", "System banners"), Binding(get: { center.preferences.macBanners }, set: { enabled in
                if !enabled { center.preferences.macBanners = false; return }
                guard !center.isPreview else { return }
                Task {
                    let approved = await NotificationEnvironment.requestBanners()
                    center.preferences.macBanners = approved
                    bannerBlocked = !approved
                }
            }), uText("允许 Island 用 macOS 通知提示它自己的状态，例如 Agent 的 hook 配置发生变化或需要修复。", "Show Island status, including integrations that need attention."))
            if bannerBlocked {
                Divider()
                UsageRow(uText("系统通知尚未开启", "System notifications are off")) {
                    Button(uText("打开系统设置", "Open System Settings")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                    }
                }
            }
        }
    }
}

private struct BarkSetup: View {
    @ObservedObject var center: UsageCenter
    @Environment(\.dismiss) private var dismiss
    @State private var config = BarkConfiguration()
    @State private var message = ""
    @State private var testing = false
    @State private var success = false
    @State private var copied = ""
    @State private var forget = false
    @State private var showInstall = false
    @State private var saveAsPlain = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(uText("设置 Bark", "Set up Bark")).font(.title2.bold())
            Text(uText("连接设备、测试投递，并按需加密通知文字。", "Connect a device, test delivery and optionally encrypt the notification."))
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    UsageGroup(uText("发送目标", "Destination")) {
                        UsageRow(uText("服务器", "Server")) {
                            Picker("", selection: $config.selfHosted) {
                                Text(uText("Bark 公共服务", "Bark Public")).tag(false)
                                Text(uText("自托管", "Self-hosted")).tag(true)
                            }.labelsHidden().fixedSize()
                        }
                        if config.selfHosted {
                            Divider()
                            SecureField("https://push.example.com", text: $config.server).padding(.vertical, 9)
                            Text(uText("支持 HTTPS 和 user:pass@ 基本认证，向 /push 发送。", "Use HTTPS. Optional user:pass@ credentials are sent with Basic authentication to /push."))
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
                        }
                        Divider()
                        UsageRow(uText("设备密钥", "Device key")) {
                            SecureField(uText("首页测试链接中的密钥", "Key from the example URL"), text: $config.deviceKey).frame(width: 235)
                        }
                        Text(uText("复制 Bark 首页示例链接中域名后的第一段，请勿填写 Device Token。", "Copy the first segment after the domain on Bark’s home tab. Leave the Device Token alone."))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
                    }
                    UsageGroup(uText("隐私", "Privacy")) {
                        UsageToggle(uText("加密通知内容", "Encrypt notification content"), $config.encrypted,
                                    uText("标题、正文和分组在 Mac 加密。服务器仍可看到设备密钥和投递元数据。",
                                          "Titles, text and groups are encrypted on your Mac. The device key and delivery metadata remain visible."))
                        if config.encrypted {
                            Divider()
                            VStack(alignment: .leading, spacing: 9) {
                                Text(uText("在 Bark 首页向下滚动到「推送加密」，选择 AES256、GCM、NoPadding，再粘贴 Key 和 IV。",
                                           "On Bark’s home tab, scroll to Push Encryption and select AES256, GCM, NoPadding. Paste the Key and IV."))
                                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                                HStack {
                                    Button(uText("复制 Key", "Copy Key")) { copyUsageText(config.key, secret: true); copied = "Key" }
                                    Button(uText("复制 IV", "Copy IV")) { copyUsageText(config.iv, secret: true); copied = "IV" }
                                    if !copied.isEmpty { Text(copied + uText(" 已复制", " copied")).font(.caption).foregroundStyle(.secondary) }
                                }.controlSize(.small)
                            }.padding(.vertical, 10)
                        } else {
                            Text(uText("未加密时，服务器运营者可能读取通知文字。", "When encryption is off, your server operator may be able to read notifications."))
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
                        }
                    }
                    DisclosureGroup(uText("还没有 Bark App？", "Need the Bark app?"), isExpanded: $showInstall) {
                        HStack {
                            if showInstall, let qr = Self.code { Image(nsImage: qr).interpolation(.none).resizable().frame(width: 118, height: 118).padding(8).background(.white) }
                            Link(uText("在 App Store 查看 Bark", "View Bark on the App Store"), destination: Self.installationURL)
                        }
                        .padding(.top, 8)
                    }
                    if center.preferences.barkConfigured {
                        Button(uText("移除连接", "Disconnect"), role: .destructive) { forget = true }
                    }
                }
                .padding(2)
            }
            if !message.isEmpty { Text(message).foregroundStyle(success ? Color.secondary : Color.red).font(.caption) }
            HStack {
                Button(uText("发送测试", "Send test")) { sendTest() }.disabled(testing || center.isPreview)
                if testing { ProgressView().controlSize(.mini) }
                Spacer()
                Button(uText("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(uText("保存", "Save")) {
                    if center.preferences.barkDetailed && !config.encrypted { saveAsPlain = true } else { save() }
                }.keyboardShortcut(.defaultAction).disabled(testing || config.deviceKey.isEmpty || center.isPreview)
            }
        }
        .padding(22)
        .frame(width: 485, height: 583)
        .onAppear {
            if !center.isPreview && center.preferences.barkConfigured,
               let data = try? center.vault.get("bark"), let decoded = try? JSONDecoder().decode(BarkConfiguration.self, from: data) {
                config = decoded
            }
            config.prepareEncryption()
        }
        .alert(uText("移除 Bark 连接？", "Disconnect Bark?"), isPresented: $forget) {
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("移除", "Remove"), role: .destructive) {
                do {
                    try center.vault.remove("bark")
                    center.preferences.barkConfigured = false
                    center.preferences.barkEnabled = false
                    center.preferences.barkDetailed = false
                    dismiss()
                } catch { success = false; message = uText("无法移除密钥。", "Could not remove the key.") }
            }
        }
        .alert(uText("保存未加密的详细通知？", "Save detailed notifications without encryption?"), isPresented: $saveAsPlain) {
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("保存", "Save")) { save() }
        } message: {
            Text(uText("服务器运营者可能读取对话标题和内容片段。", "The server operator may be able to read conversation titles and excerpts."))
        }
    }

    private static let installationURL = URL(string: "https://apps.apple.com/app/id1403753865")!
    private static let code: NSImage? = {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(installationURL.absoluteString.utf8)
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 6, y: 6)) else { return nil }
        let result = NSImage(size: image.extent.size)
        result.addRepresentation(NSCIImageRep(ciImage: image))
        return result
    }()

    private func sendTest() {
        testing = true
        let snapshot = config
        Task {
            defer { testing = false }
            do {
                try await BarkMessage.test().send(config: snapshot)
                success = true
                message = uText("Bark 已接受，请检查设备。", "Accepted by Bark. Check your device.")
            } catch {
                success = false
                message = (error as? BarkError)?.message ?? uText("发送失败。", "Test failed.")
            }
        }
    }

    private func save() {
        do {
            _ = try config.connection()
            try center.vault.save(JSONEncoder().encode(config), for: "bark")
            center.preferences.barkConfigured = true
            center.preferences.barkEnabled = true
            dismiss()
        } catch {
            success = false
            message = (error as? BarkError)?.message ?? uText("无法保存，请检查地址和钥匙串权限。", "Check the server and Keychain access.")
        }
    }
}
