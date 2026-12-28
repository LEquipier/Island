#if os(macOS)
import AppKit
import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import IslandCore

private struct PhonePolicyChange: Identifiable {
    let id = UUID()
    let phone: PairedPhone
    let next: PhoneAccess
    let title: String
    let explanation: String
}

@MainActor public struct CompanionSettingsView: View {
    @ObservedObject private var center: CompanionCenter
    @State private var expandedID: UUID?
    @State private var revoke: PairedPhone?
    @State private var permission: PhonePolicyChange?
    @State private var image: CGImage?

    public init(center: CompanionCenter) { _center = ObservedObject(wrappedValue: center) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 21) {
            group(IslandText.t("手机连接", "Phone connection"), foot: IslandText.t(
                "安装 Island 配套应用后，用 iPhone 扫码。两台设备需要连接到同一局域网。连接和配对信息仅保存在设备上。",
                "Install Island on your iPhone, then scan a code on the same local network. Pairing information stays on your devices.")) {
                line(IslandText.t("允许 iPhone 连接", "Allow iPhone connections"),
                     subtitle: IslandText.t("仅向你确认配对的设备提供会话状态。", "Share session status only with phones you approve."), icon: "iphone") {
                    Toggle("", isOn: Binding(get: { center.enabled }, set: { center.setEnabled($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel(IslandText.t("允许 iPhone 连接", "Allow iPhone connections"))
                }
                if center.enabled {
                    Divider()
                    networkRow
                    if !center.selectedAddress.isEmpty {
                        Divider()
                        line(IslandText.t("配对新设备", "Pair a device"),
                             subtitle: IslandText.t("二维码为一次性凭证，2 分钟内有效。", "A one-time code is valid for two minutes."), icon: "qrcode") {
                            if center.pendingConnection {
                                ProgressView().controlSize(.small)
                            } else if center.invitation != nil {
                                Button(IslandText.t("取消配对", "Cancel")) { center.cancelPairing() }
                            } else {
                                Button(IslandText.t("显示二维码", "Show QR Code")) { center.beginPairing() }.buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
            }

            if let invitation = center.invitation {
                pairing(invitation)
            }
            if !center.errorText.isEmpty {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(center.errorText).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { center.clearError() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel(IslandText.t("关闭", "Close"))
                }
            }
            group(IslandText.t("已配对的 iPhone", "Paired iPhones"), foot: center.preferences.devices.isEmpty ? "" : IslandText.t(
                "每台设备单独授权。取消配对会立即断开连接并删除本机保存的配对密钥。",
                "Each phone has separate permissions. Removing it closes its connection and deletes its local pairing key.")) {
                if center.preferences.devices.isEmpty {
                    line(IslandText.t("尚未配对", "No paired devices"), icon: "iphone.slash") {
                        Image(systemName: "lock.shield").foregroundStyle(.secondary)
                    }
                }
                ForEach(center.preferences.devices) { device in
                    if center.preferences.devices.first?.id != device.id { Divider() }
                    devicePanel(device)
                }
            }
            projectSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if center.enabled { center.refreshAddresses() } }
        .onDisappear { center.cancelPairing(); image = nil }
        .onChange(of: center.invitation, initial: true) { _, invite in
            image = invite.flatMap(Self.qr)
        }
        .alert(IslandText.t("取消配对？", "Remove pairing?"), isPresented: Binding(get: { revoke != nil }, set: { if !$0 { revoke = nil } }),
               presenting: revoke) { phone in
            Button(IslandText.t("取消配对", "Remove"), role: .destructive) { center.revoke(phone.id) }
            Button(IslandText.t("保留", "Keep"), role: .cancel) {}
        } message: { phone in
            Text(IslandText.t("\(phone.name) 需要重新扫码才能连接。", "\(phone.name) will need to scan a new code to reconnect."))
        }
        .alert(permission?.title ?? "", isPresented: Binding(get: { permission != nil }, set: { if !$0 { permission = nil } }),
               presenting: permission) { change in
            Button(IslandText.t("允许", "Allow")) { center.setAccess(change.next, id: change.phone.id) }
            Button(IslandText.t("取消", "Cancel"), role: .cancel) {}
        } message: { change in Text(change.explanation) }
    }

    private var networkRow: some View {
        line(IslandText.t("局域网地址", "Local network"), subtitle: center.selectedAddress.isEmpty ?
             IslandText.t("未找到可用的 Wi-Fi 或以太网。", "No private Wi-Fi or Ethernet address found.") : center.computerName,
             icon: "network") {
            HStack(spacing: 8) {
                if !center.addresses.isEmpty {
                    Picker("", selection: Binding(get: { center.selectedAddress }, set: { center.refreshAddresses(preferred: $0) })) {
                        ForEach(center.addresses) { address in Text("\(address.ip) · \(address.interface)").tag(address.ip) }
                    }.labelsHidden().frame(width: 180).font(.system(size: 12, design: .monospaced))
                }
                Button { center.refreshAddresses() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel(IslandText.t("刷新网络", "Refresh network"))
            }
        }
    }

    private func pairing(_ invitation: CompanionInvite) -> some View {
        VStack(spacing: 11) {
            if let proposal = center.proposal {
                Image(systemName: "iphone.and.arrow.forward").font(.system(size: 28)).foregroundStyle(.tint)
                Text(IslandText.t("确认连接 \(proposal.name)", "Connect \(proposal.name)?")).font(.headline).lineLimit(2)
                Text(proposal.confirmation).font(.system(size: 31, weight: .medium, design: .monospaced)).tracking(5)
                    .privacySensitive()
                Text(IslandText.t("请核对手机上的六位数字。只有完全一致时才允许连接。",
                                  "Check your iPhone. Allow the connection only when the six digits match."))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button(IslandText.t("拒绝", "Deny"), role: .destructive) { center.cancelPairing() }
                    Button(IslandText.t("数字一致，允许连接", "Codes Match, Allow")) { center.approvePairing() }
                        .buttonStyle(.borderedProminent).disabled(center.pendingConnection)
                }
            } else {
                if let image {
                    Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit().frame(width: 213, height: 213)
                        .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 15)).privacySensitive()
                        .accessibilityLabel(IslandText.t("一次性配对二维码", "One-time pairing QR code"))
                }
                Text(IslandText.t("在 iPhone 的 Island 中轻点「连接 Mac」", "Tap Connect Mac in Island on your iPhone"))
                    .font(.system(size: 13, weight: .medium))
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    let seconds = max(0, Int(invitation.expiresAt.timeIntervalSince(clock.date).rounded(.up)))
                    Text(IslandText.t("\(seconds) 秒后过期，请勿分享二维码。", "Expires in \(seconds)s. Keep this code private."))
                        .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 15))
    }

    private func devicePanel(_ device: PairedPhone) -> some View {
        let isOnline = center.activeIDs.contains(device.id)
        let failure = center.unavailable.contains(device.id)
        let state = failure ? IslandText.t("无法连接", "Unavailable") :
            (isOnline ? IslandText.t("已连接", "Connected") : IslandText.t("未连接", "Disconnected"))
        return VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "iphone").font(.system(size: 18)).frame(width: 22).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(device.name).lineLimit(1).font(.system(size: 13, weight: .medium))
                    HStack(spacing: 5) {
                        Circle().fill(isOnline ? Color.green : (failure ? Color.orange : Color.secondary.opacity(0.5))).frame(width: 6, height: 6)
                        Text(state + " · " + device.pairedAt.formatted(date: .abbreviated, time: .omitted))
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(expandedID == device.id ? IslandText.t("收起", "Done") : IslandText.t("管理…", "Manage…")) {
                    expandedID = expandedID == device.id ? nil : device.id
                }
            }.padding(.vertical, 11)
            if expandedID == device.id {
                Divider()
                access(device, key: \.details, title: IslandText.t("共享会话内容", "Share session details"),
                       explanation: IslandText.t("手机将收到提示词、回复、计划和命令摘要，可能包含项目内容。",
                                                 "Prompts, replies, plans and commands can include project information."))
                if device.access.details {
                    Divider()
                    access(device, key: \.replies, title: IslandText.t("处理审批和提问", "Approvals and questions"),
                           explanation: IslandText.t("允许这台手机确认一次性工具请求、审阅计划和回答提问。",
                                                     "This phone can approve one-time tool requests, review plans and answer questions."))
                    Divider()
                    access(device, key: \.followUps, title: IslandText.t("发送追问", "Send follow-ups"),
                           explanation: IslandText.t("允许在受支持的本机 Claude 和 Codex 会话中继续工作。",
                                                     "This phone can continue supported local Claude and Codex sessions."))
                    Divider()
                    access(device, key: \.files, title: IslandText.t("预览项目文件", "Preview project files"),
                           explanation: IslandText.t("仅显示已授权目录中由会话明确引用的文件。图像可能含敏感信息。",
                                                     "Only referenced files in authorized folders are available. Images may contain sensitive information."))
                }
                Divider()
                HStack {
                    Spacer()
                    Button(IslandText.t("取消配对", "Remove Pairing"), role: .destructive) { revoke = device }
                }.padding(.vertical, 10)
            }
        }
    }

    private func access(_ device: PairedPhone, key: WritableKeyPath<PhoneAccess, Bool>, title: String, explanation: String) -> some View {
        line(title, subtitle: explanation) {
            Toggle("", isOn: Binding(get: { device.access[keyPath: key] }, set: { value in
                var next = device.access
                next[keyPath: key] = value
                if value {
                    permission = .init(phone: device, next: next, title: device.name + " · " + title, explanation: explanation)
                } else { center.setAccess(next, id: device.id) }
            })).labelsHidden().toggleStyle(.switch).controlSize(.small).accessibilityLabel(title)
        }
    }

    private var projectSection: some View {
        group(IslandText.t("允许读取的项目目录", "Shared project folders"), foot: IslandText.t(
            "默认不提供文件。启用设备的文件预览后，仅可只读查看会话引用的小型文本、图片或 PDF 首页。隐藏文件、符号链接和常见密钥文件已排除。",
            "Off by default. Enable previews for each phone to share referenced text files, images or the first page of a PDF. Hidden files, links and common key files are excluded.")) {
            ForEach(center.preferences.projects) { project in
                line(project.name, subtitle: project.path, icon: "folder") {
                    Button(IslandText.t("移除", "Remove")) { center.removeFolder(project.id) }
                }
                Divider()
            }
            HStack {
                Button { chooseProject() } label: {
                    Label(IslandText.t("添加文件夹…", "Add Folder…"), systemImage: "plus")
                }
                Spacer()
            }.padding(.vertical, 10)
        }
    }

    private func group<Content: View>(_ title: String, foot: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 13, weight: .semibold))
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 13)
                .background(.primary.opacity(0.033), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.085)))
            if !foot.isEmpty {
                Text(foot).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func line<Content: View>(_ title: String, subtitle: String = "", icon: String = "", @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            if !icon.isEmpty { Image(systemName: icon).font(.system(size: 15)).frame(width: 22).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13)).lineLimit(2)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 3)
            content().fixedSize(horizontal: true, vertical: false)
        }.frame(minHeight: 24).padding(.vertical, 9)
    }

    private func chooseProject() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        picker.message = IslandText.t("选取允许在手机上只读预览的项目目录。", "Choose a project folder for read-only previews on your iPhone.")
        if picker.runModal() == .OK, let folder = picker.url { center.addFolder(folder) }
    }

    static func qr(_ invite: CompanionInvite) -> CGImage? {
        guard let payload = try? invite.encode() else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        let scaled = image.transformed(by: CGAffineTransform(scaleX: 5, y: 5))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }
}
#endif
