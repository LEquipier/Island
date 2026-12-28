# iPhone 配套应用

Island Phone 通过扫码配对，在局域网内查看会话、处理一次性审批、回答问题和追问。

## 使用

1. 在 iPhone 上打开 Island，轻点「查看示例会话」可离线体验。示例中的所有操作只改变示例界面。
2. 在 Mac 上打开 Island 的「设置 → iPhone」，开启「允许 iPhone 连接」。若有多个地址，选择与 iPhone 同一局域网的 Wi-Fi 或以太网地址。
3. 轻点「显示二维码」。在 iPhone 版中选「连接 Mac」并扫码，核对 Mac 名称与地址，再核对两台设备上的六位数字。只有数字完全一致时才在 Mac 上允许。
4. 新设备默认仅看 Agent、项目名和状态。展开设备旁的「管理」，按需开启会话详情、审批和提问、追问、文件预览。每台设备单独设置。
5. Mac 地址变更后，在手机的设备列表更新地址。取消配对可在 Mac 上立即断开该设备并移除配对密钥。手机的「忘记」只删除本机保存的密钥。

仅支持同一局域网的私有 IPv4 地址。应使用自己信任的网络。公司 Wi-Fi 的客户端隔离、系统防火墙或拒绝局域网权限可能使连接失败。iPhone 在前台同步，进入后台后断开并清空屏幕会话。此通道不提供 APNs 推送。单独配置的 Bark 提醒走 Mac 的通知设置。

## 操作边界

- 手机端仅显示当前在 Mac 上可见的会话。会话 ID、进程和终端定位字段、回调标识不作为远程操作凭据发送。共享详情后，提示词、命令、回复、计划和差异本身仍可能包含隐私或项目路径。常见密钥格式会过滤，无法保证检测全部敏感内容。
- 仅本地、仍在等待回复、可双向交互且上下文完整的 Hook 可以从手机回答。支持单次允许、拒绝、计划反馈、单选、多选及自定义文本。没有「永久允许」或全权限入口。桌面辅助功能、日志发现、无回调或远程会话需要回到对应应用。
- 追问仅在 Mac 声明当前本机 Claude 或 Codex 会话可安全恢复时显示。发出前手机再次展示目标和正文，收到请求时 Mac 再检查可用性。确认中断时不会自动重放操作。
- 文件默认关闭。先在 Mac 上选取特定项目文件夹，再为对应手机打开预览。只处理会话明确引用且同时位于工作目录和获准文件夹内的文件。手机只能请求 Mac 提供的临时文件标识，不能搜索目录或指定路径。
- 纯文本预览上限 192 KiB，图像和 PDF 原文件上限 8 MiB。图像只发送重新编码的缩略图，PDF 只发送首页像素。跳过隐藏项、链接、常见密钥文件及检测到密钥特征的文本。图片、PDF 或任意项目文案中仍可能出现敏感信息，请只授权适合共享的文件夹。

## 构建与验证

在仓库根目录运行。最低版本为 iOS 17。

```sh
iPhone/build.sh simulator
iPhone/build.sh device
swift test --filter IslandCompanionTests -j 3
```

- 模拟器产物位于 `.build-phone/Products/Debug-iphonesimulator/IslandPhone.app`。
- 真机验证产物位于 `.build-phone/Products/Release-iphoneos/IslandPhone.app`。这是未签名构建。真机安装需在 [Xcode 工程](../iPhone/IslandPhone.xcodeproj/project.pbxproj) 的 Signing & Capabilities 选择可用开发团队和唯一应用标识。仓库不包含签名证书或描述文件。
- 若 Xcode 的 SDK 与已安装的模拟器运行时不同，构建脚本会使用同一图标的独立尺寸文件，避免资源目录工具要求同版运行时。未下载系统运行时。Xcode 正常构建仍使用 AppIcon 资源目录。
- 测试使用临时目录、内存密钥存储、仅绑定 127.0.0.1 的测试监听和合成会话。测试覆盖二维码编解码、TLS 接入、配对确认、逐设备权限、过期或重复提交、撤销及只读文件范围。未连接真实手机或代用户授权真实请求。

## 连接实现

连接默认关闭。用户开启后，仅绑定选定的私有地址，使用 [Network.framework 的本地链路限制](https://developer.apple.com/documentation/network/nwparameters/acceptlocalonly) 和 [TLS 预共享密钥](https://developer.apple.com/documentation/security/sec_protocol_options_add_pre_shared_key(_:_:_:))。配对码 120 秒有效，每个已配对设备获得独立随机密钥，保存在系统钥匙串。敏感操作需要设备权限、当前请求和短时有效的会话标识同时匹配。发送后由 Mac 的会话协调器最终确认。

| 会话列表 | 审批 | 提问 |
| --- | --- | --- |
| [查看示例](Previews/iPhone/Sessions.png) | [查看示例](Previews/iPhone/Approval.png) | [查看示例](Previews/iPhone/Question.png) |
