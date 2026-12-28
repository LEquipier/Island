import SwiftUI
import AVFoundation
import VisionKit
import IslandCore

struct ConnectionHome: View {
    @ObservedObject var model: PhoneModel
    private var pending: Bool { model.state == .pairing || model.state == .joining }
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing:0) {
                    HStack {
                        PhoneIslandMark(width:48)
                        Text("Island").font(.system(size:21,weight:.semibold,design:.rounded))
                        Spacer()
                        if !model.macs.isEmpty {
                            Button { model.deviceListVisible = true } label: {
                                Image(systemName:"slider.horizontal.3").font(.system(size:17,weight:.semibold))
                                    .foregroundStyle(.white).frame(width:42,height:42).background(.white.opacity(0.09),in:Circle())
                            }.accessibilityLabel(words("管理设备","Manage devices"))
                        }
                    }.frame(height:46)
                    Spacer(minLength:32)
                    if model.state == .pairing && !model.confirmation.isEmpty {
                        VStack(spacing:20) {
                            Image(systemName:"lock.shield").font(.system(size:56,weight:.light)).foregroundStyle(Ink.blue)
                            Text(model.pairingName).font(.title2.bold()).lineLimit(2)
                            Text(model.confirmation).font(.system(size:44,weight:.semibold,design:.monospaced))
                                .tracking(7).foregroundStyle(.white).padding(.vertical,20).frame(maxWidth:.infinity).phoneCard()
                                .privacySensitive()
                            Text(words("核对 Mac 上的六位数字。\n完全一致后，在 Mac 上允许连接。",
                                       "Compare the six digits on your Mac.\nIf they match, approve the connection there."))
                                .font(.body).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        }
                    } else {
                        MacIllustration().frame(maxWidth:335).frame(height:min(285,max(208,geometry.size.height*0.36)))
                        if let selected = model.selectedMac {
                            Text(selected.name).font(.largeTitle.bold()).multilineTextAlignment(.center).padding(.top,20)
                            Text(model.statusText.isEmpty ? words("连接后可查看这台 Mac 上的会话。", "Connect to see sessions on this Mac.") : model.statusText)
                                .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top,12)
                        } else {
                            Text(words("随时跟进 Mac 上的工作","Stay close to your Mac"))
                                .font(.system(size:29,weight:.bold)).minimumScaleFactor(0.8).multilineTextAlignment(.center)
                                .padding(.top,18)
                            Text(words("查看 Agent 进度，处理审批，\n直接从手机回答问题。", "Follow progress, review tool requests and answer questions on your iPhone."))
                                .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5).padding(.top,12)
                            if !model.statusText.isEmpty {
                                Text(model.statusText).font(.footnote).foregroundStyle(Ink.orange).multilineTextAlignment(.center).padding(.top,12)
                            }
                        }
                    }
                    Spacer(minLength:34)
                    if pending {
                        HStack(spacing:10) {
                            ProgressView().tint(Ink.blue)
                            Text(model.state == .joining ? words("正在连接","Connecting") : words("等待 Mac 确认","Waiting for approval"))
                        }.font(.subheadline).foregroundStyle(.secondary).padding(.bottom,18)
                        Button(words("取消","Cancel")) { model.manualClose() }
                            .buttonStyle(PhoneButtonStyle(color:.white,primary:false))
                    } else {
                        if let selected = model.selectedMac {
                            Button { model.connect(selected) } label: {
                                Label(words("重新连接","Reconnect"),systemImage:"arrow.clockwise")
                            }.buttonStyle(PhoneButtonStyle())
                            Button(words("配对另一台 Mac","Pair another Mac")) { model.scannerVisible = true }
                                .font(.body.weight(.medium)).padding(.top,18)
                        } else {
                            HStack(spacing:6) {
                                Image(systemName:"lock.fill").font(.caption2)
                                Text(words("局域网加密直连","Encrypted over your local network"))
                            }.font(.footnote).foregroundStyle(Ink.subtle).padding(.bottom,16)
                            Button { model.scannerVisible = true } label: {
                                Label(words("连接 Mac","Connect Mac"),systemImage:"qrcode.viewfinder")
                            }.buttonStyle(PhoneButtonStyle())
                            Button(words("查看示例会话","Explore demo sessions")) { model.sample() }
                                .font(.body.weight(.medium)).padding(.top,18)
                        }
                    }
                }
                .frame(minHeight:max(340,geometry.size.height-42))
                .padding(.horizontal,26).padding(.top,10).padding(.bottom,32)
            }
        }.background(Ink.background.ignoresSafeArea())
    }
}

private struct MacIllustration: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animating = false
    var body: some View {
        GeometryReader { geometry in
            let w = min(330,geometry.size.width)
            let scale = w / 320
            ZStack {
                Ellipse()
                    .fill(RadialGradient(colors:[Ink.blue.opacity(0.23),Ink.blue.opacity(0.05),.clear],center:.center,startRadius:8,endRadius:w*0.53))
                    .frame(width:w*1.20,height:w*0.95).blur(radius:22)
                ZStack(alignment:.top) {
                    RoundedRectangle(cornerRadius:15*scale).fill(.black)
                        .overlay(RoundedRectangle(cornerRadius:15*scale).strokeBorder(LinearGradient(colors:[.white.opacity(0.73),.white.opacity(0.2)],startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:1.7))
                        .frame(width:266*scale,height:175*scale)
                    RoundedRectangle(cornerRadius:10*scale).fill(
                        LinearGradient(colors:[Color(red:0.17,green:0.25,blue:0.42),Color(red:0.09,green:0.16,blue:0.29),Color(red:0.08,green:0.09,blue:0.14)],
                                       startPoint:.topLeading,endPoint:.bottomTrailing))
                        .frame(width:252*scale,height:160*scale).padding(.top,7*scale)
                    RoundedRectangle(cornerRadius:5*scale).fill(.black).frame(width:55*scale,height:14*scale).padding(.top,4*scale)
                    VStack(alignment:.leading,spacing:7*scale) {
                        HStack {
                            PhoneIslandMark(width:33*scale)
                            Spacer()
                            Image(systemName:"gearshape").font(.system(size:10*scale)).foregroundStyle(Ink.subtle)
                        }
                        miniature(agent:"codex",text:"Tide",symbol:"hand.raised.fill",tint:Ink.orange,scale:scale)
                        miniature(agent:"claude",text:"Atlas",symbol:"questionmark.bubble.fill",tint:Ink.violet,scale:scale)
                        miniature(agent:"gemini",text:"Lumen",symbol:"waveform",tint:Ink.blue,scale:scale)
                    }
                    .padding(10*scale).frame(width:169*scale)
                    .background(Color.black,in:RoundedRectangle(cornerRadius:14*scale)).shadow(color:.black.opacity(0.42),radius:10,y:6)
                    .offset(y:8*scale)
                    ZStack(alignment:.top) {
                        RoundedRectangle(cornerRadius:7*scale).fill(
                            LinearGradient(colors:[.white.opacity(0.95),.gray,.white.opacity(0.3)],startPoint:.top,endPoint:.bottom))
                            .frame(width:310*scale,height:10*scale)
                        Capsule().fill(Color(white:0.35)).frame(width:44*scale,height:4*scale)
                    }.offset(y:171*scale)
                }
                .offset(y:-7*scale)
                HStack(spacing:9*scale) {
                    Image(systemName:"checkmark").font(.system(size:12*scale,weight:.bold))
                        .foregroundStyle(.black).frame(width:24*scale,height:24*scale).background(Ink.green,in:Circle())
                    VStack(alignment:.leading,spacing:5*scale) {
                        RoundedRectangle(cornerRadius:2*scale).fill(.white.opacity(0.84)).frame(width:68*scale,height:5*scale)
                        RoundedRectangle(cornerRadius:2*scale).fill(.white.opacity(0.28)).frame(width:46*scale,height:4*scale)
                    }
                }.padding(12*scale).background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:16*scale))
                    .overlay(RoundedRectangle(cornerRadius:16*scale).strokeBorder(.white.opacity(0.2),lineWidth:1))
                    .shadow(color:.black.opacity(0.3),radius:9,y:5)
                    .offset(x:85*scale,y:(animating ? 54 : 59)*scale)
            }
            .position(x:geometry.size.width/2,y:geometry.size.height/2)
        }
        .onAppear {
            if !reduceMotion { withAnimation(.easeInOut(duration:2.6).repeatForever(autoreverses:true)) { animating = true } }
        }.accessibilityHidden(true)
    }

    private func miniature(agent: String,text: String,symbol: String,tint: Color,scale: CGFloat) -> some View {
        HStack(spacing:6*scale) {
            AgentBadge(agent:agent,size:15*scale)
            Text(text).font(.system(size:9.5*scale,weight:.semibold))
            Spacer()
            Image(systemName:symbol).font(.system(size:9.5*scale,weight:.medium)).foregroundStyle(tint)
        }.padding(.vertical,5*scale).padding(.horizontal,7*scale).background(.white.opacity(0.085),in:RoundedRectangle(cornerRadius:7*scale))
    }
}

struct MacList: View {
    @ObservedObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var removing: SavedMac?
    @State private var editing: SavedMac?
    @State private var host = ""

    var body: some View {
        NavigationStack {
            List {
                if model.isDemo {
                    Section {
                        Button(words("退出示例","Leave demo")) { dismiss();model.manualClose() }
                    } footer: {
                        Text(words("这里的会话和操作只用于演示。","These sessions and actions are local examples."))
                    }
                }
                if !model.macs.isEmpty {
                    Section(words("已配对的 Mac","Paired Macs")) {
                        ForEach(model.macs) { mac in
                            HStack {
                                Image(systemName:"laptopcomputer").foregroundStyle(Ink.blue)
                                VStack(alignment:.leading,spacing:4) {
                                    Text(mac.name).font(.headline)
                                    Text(mac.host).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if mac.id == model.selectedID && model.state == .connected {
                                    Circle().fill(Ink.green).frame(width:8,height:8)
                                }
                                Menu {
                                    Button(words("连接","Connect")) { dismiss();model.connect(mac) }
                                    Button(words("更新局域网地址","Update local address")) { host = mac.host;editing = mac }
                                    Button(words("忘记此 Mac","Forget this Mac"),role:.destructive) { removing = mac }
                                } label:{ Image(systemName:"ellipsis.circle").font(.title3) }
                            }
                        }
                    }
                }
                Section {
                    Button { dismiss();Task { try? await Task.sleep(for:.milliseconds(350));model.scannerVisible = true } } label: {
                        Label(words("配对另一台 Mac","Pair another Mac"),systemImage:"qrcode.viewfinder")
                    }
                    if model.live && !model.isDemo {
                        Button(words("断开连接","Disconnect"),role:.destructive) { dismiss();model.manualClose() }
                    }
                } footer: {
                    Text(words("仅在 Island 位于前台时同步。对话内容不会写入手机的会话历史。更换 Wi-Fi 后，可在 Mac 的 iPhone 设置中查看最新地址。",
                               "Island syncs while open. It doesn't save a conversation history on this phone. If Wi-Fi changes, find the new address in Island’s iPhone settings on the Mac."))
                }
            }
            .navigationTitle(words("连接与设备","Connections")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button(words("完成","Done")) { dismiss() } } }
            .alert(words("忘记此 Mac？","Forget this Mac?"),isPresented:Binding(get:{removing != nil},set:{if !$0 {removing = nil}}),
                   presenting:removing) { mac in
                Button(words("忘记","Forget"),role:.destructive) { model.forget(mac.id) }
                Button(words("取消","Cancel"),role:.cancel) {}
            } message:{ _ in Text(words("本机将删除配对密钥。也可以在 Mac 上移除此设备。","This phone will delete its pairing key. You may also remove this phone on the Mac.")) }
            .alert(words("更新局域网地址","Update local address"),isPresented:Binding(get:{editing != nil},set:{if !$0 {editing = nil}}),
                   presenting:editing) { mac in
                TextField("192.168.1.10",text:$host).keyboardType(.decimalPad)
                Button(words("连接","Connect")) { dismiss();model.updateAddress(host,for:mac) }
                Button(words("取消","Cancel"),role:.cancel) {}
            } message:{mac in Text(mac.name)}
        }
    }
}

struct PairScanner: View {
    @ObservedObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var allowed = false
    @State private var checked = false
    @State private var failed = false
    @State private var captured = false

    var body: some View {
        NavigationStack {
            ZStack {
                Ink.background.ignoresSafeArea()
                if allowed && !failed {
                    CameraScanner { value in
                        guard !captured else { return }
                        captured = true
                        model.scanned(value)
                    } failure: { failed = true }
                    .ignoresSafeArea()
                    VStack {
                        Spacer()
                        Text(words("在 Mac 上打开 Island → 设置 → iPhone，\n轻点「显示二维码」。",
                                   "Open Island → Settings → iPhone on your Mac and choose Show QR Code."))
                            .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                            .padding(18).frame(maxWidth:.infinity)
                            .background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:20)).padding(.horizontal,20).padding(.bottom,24)
                    }
                } else if checked {
                    VStack(spacing:16) {
                        Image(systemName:"camera.fill").font(.largeTitle).foregroundStyle(Ink.blue)
                        Text(words("需要使用相机","Camera required")).font(.title2.bold())
                        Text(words("请允许相机访问，并在支持扫码的 iPhone 上配对。","Allow camera access and use an iPhone that supports QR scanning."))
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button(words("打开设置","Open Settings")) {
                            if let url = URL(string:UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }.padding(.horizontal,32)
                } else { ProgressView() }
            }
            .navigationTitle(words("连接 Mac","Connect Mac")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button(words("取消","Cancel")) { dismiss() } } }
            .task {
                guard DataScannerViewController.isSupported else { checked = true;return }
                let granted = await AVCaptureDevice.requestAccess(for:.video)
                allowed = granted && DataScannerViewController.isAvailable
                checked = true
            }
        }
    }
}

private struct CameraScanner: UIViewControllerRepresentable {
    let scanned: (String) -> Void
    let failure: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context:Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes:[.barcode(symbologies:[.qr])],qualityLevel:.balanced,
                                                recognizesMultipleItems:false,isHighFrameRateTrackingEnabled:false,
                                                isPinchToZoomEnabled:true,isGuidanceEnabled:true,isHighlightingEnabled:true)
        scanner.delegate = context.coordinator
        DispatchQueue.main.async {
            do { try scanner.startScanning() }
            catch { failure() }
        }
        return scanner
    }
    func updateUIViewController(_ uiViewController:DataScannerViewController,context:Context) {}
    static func dismantleUIViewController(_ controller:DataScannerViewController,coordinator:Coordinator) { controller.stopScanning() }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let view: CameraScanner
        init(_ view:CameraScanner) { self.view = view }
        func dataScanner(_ scanner:DataScannerViewController,didAdd addedItems:[RecognizedItem],allItems:[RecognizedItem]) {
            for item in addedItems {
                if case .barcode(let barcode) = item, let string = barcode.payloadStringValue {
                    scanner.stopScanning()
                    view.scanned(string)
                    break
                }
            }
        }
        func dataScanner(_ scanner:DataScannerViewController,becameUnavailableWithError error:DataScannerViewController.ScanningUnavailable) { view.failure() }
    }
}
