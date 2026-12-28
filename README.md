<div align="center">
  <img src="Resources/Island.iconset/icon_128x128@2x.png" width="104" alt="Island 像素图标">
  <h1>Island</h1>
  <p><strong>在 Mac 屏幕顶部，看到哪个 AI 还在工作，哪个正在等你。</strong></p>
  <p>A native macOS dashboard for AI coding sessions, approvals and usage.</p>
  <p>
    <a href="https://github.com/LEquipier/Island/releases/latest/download/Island.dmg"><strong>下载 Island.dmg</strong></a>　·　
    <a href="#install">一键安装</a>　·　
    <a href="https://github.com/LEquipier/Island/releases/latest">最新版本与校验值</a>　·　
    <a href="#english">English quick start</a>
  </p>
  <p>macOS 14+　·　Apple Silicon 和 Intel　·　SwiftUI + AppKit　·　<a href="LICENSE">MIT</a></p>
</div>

![Island 展开的会话面板，显示一条待审批的文件改动和两个并行任务](Docs/Previews/overview.png)

比如你正让 Claude Code 调整前端样式，同时让 Codex 排查接口超时。Island 收起时显示任务状态和额度，展开后能看见谁改了哪个文件、谁在等确认。点会话回到对应窗口，或者直接在支持的会话里审阅改动、回答问题。

有刘海的 Mac 可以把面板贴在刘海两侧。无刘海屏幕和外接显示器也能使用。本文截图均来自应用内的模拟会话。

[安装](#install) · [首次使用](#start) · [快捷键与看板](#board) · [工具接入](#integrations) · [配额](#usage) · [远程与手机](#remote) · [隐私](#privacy) · [排错](#faq) · [更新与卸载](#remove) · [开发](#development)

<a id="install"></a>
## 安装

**直接下载**　打开 [Island.dmg](https://github.com/LEquipier/Island/releases/latest/download/Island.dmg)，双击里面的 **Install Island.command**。安装完成后 Island 会自动启动。也可以把 Island 拖入「应用程序」，再从访达打开。

**终端一键安装**　将下面这一行复制到 Mac 终端运行。无需 sudo、Homebrew 或 Xcode。运行前可以[查看脚本](install.sh)。

```bash
installer="$(curl -fsSL https://raw.githubusercontent.com/LEquipier/Island/main/install.sh)" && /bin/bash -c "$installer" island-install
```

| 安装方式 | 安装位置 | 会做什么 |
| --- | --- | --- |
| 镜像内双击脚本 | `~/Applications/Island.app` | 直接使用镜像里的应用，校验标识和签名后复制 |
| 终端命令 | `~/Applications/Island.app` | 从 GitHub 下载最新镜像，额外核对 SHA-256，挂载后执行同样的安装检查 |
| 访达拖放 | 自选，通常为 `/Applications` | 手动复制，首次启动也由你操作 |

两个脚本遇到个人或系统应用程序目录中已有的 `Island.app` 都会停止。安装只复制应用并启动，不会自动信任任何 Hook。已有旧版本请先看[更新说明](#remove)。

> [!IMPORTANT]
> 当前发布包采用本地临时签名，未经 Apple Developer ID 签名和公证。macOS 可能拦截首次打开。请确认来源并核对校验值，按系统提示决定是否继续。也可以选择[从源码构建](#development)。

<details>
<summary>手动校验下载的镜像</summary>

从[同一个 Release](https://github.com/LEquipier/Island/releases/latest) 下载 `Island.dmg` 和 `SHA256SUMS.txt`，放入同一文件夹。假设两者都在「下载」中，运行以下命令。

```bash
cd ~/Downloads
grep '  Island.dmg$' SHA256SUMS.txt | shasum -a 256 -c -
```

看到 `Island.dmg: OK` 表示镜像与该版本公布的摘要一致。如果失败，请停止安装，确认文件名和下载版本一致。

</details>

<a id="start"></a>
## 首次使用

1. **找到入口。** 启动后点菜单栏的像素图标，选择「交互预览」。试着展开一条文件改动、选择「允许一次」或回答问题。预览操作只影响示例。
2. **查看真实会话。** 打开 Codex 或 Claude Code，新建会话并发送一条消息。将鼠标停在屏幕顶部展开面板。默认会读取支持的本机会话记录，启动时按最近 2 小时的空闲范围恢复，历史完成事件不会重复提醒。
3. **选择审批方式。** 只想看进度，可以先保留默认设置。需要更及时的事件时，在「设置 → 集成」为一个工具开启「仅监控」。想直接在 Island 中回复，则为支持的工具启用交互接入，按宿主提示完成授权后新开会话。
4. **查看用量。** 按 `⌃⌥U` 打开用量面板。先查看本机已有读数，再按需到「设置 → 用量 → 来源」添加服务商。会话、Token 统计和订阅配额分别取数，出现会话时不一定有额度。

| 审阅文件改动 | 按供应商查看多个账号 |
| :---: | :---: |
| [![审批卡片中的文件差异与三个决策按钮](Docs/Previews/approval.png)](Docs/Previews/approval.png) | [![同一张 Codex 卡片列出两个账号，并展示 Claude 等来源](Docs/Previews/usage.png)](Docs/Previews/usage.png) |

<a id="board"></a>
## 快捷键与看板

| 默认操作 | 效果 |
| --- | --- |
| `⌃G`（Control + G） | 打开会话切换器，用 ↑ ↓ 选择，回车跳转 |
| 按住 Control，重复按 G | 循环选择会话，松开后跳转。在切换器中加按 Shift 可反向选择 |
| `⌃⌥U`（Control + Option + U） | 显示用量或循环切换用量来源 |
| 按住 Option 点面板顶部用量 | 切换来源 |
| 面板展开后按住 Control | 查看当前可用操作的键位提示 |
| `Esc` | 收起面板 |

快捷键冲突时到「设置 → 快捷键」更换组合。打开「设置 → 显示」可以选择主屏、固定显示器或跟随焦点，调整面板尺寸、简洁或详细模式、纯黑或 Liquid Glass 外观，以及收起时是否保留用量。

**整理会话。** 置顶常用项目，给难辨认的会话改名。按目录或首条提示词创建过滤规则时，可以先看命中数量。子任务默认归到父会话下，需要回复的请求可以单独出现。

**归档只影响 Island 看板。** 点击卡片的归档按钮即可隐藏该条目，原工具中的会话、项目文件和历史记录保持原样。有待处理请求时不能归档。可从面板的「已归档」菜单或「设置 → 会话过滤 → 已归档」恢复。新的对话回合或需要处理的请求也可能让卡片重新出现。

<a id="integrations"></a>
## 工具接入

Hook 是编程工具在特定事件发生时调用的小程序。例如，某次命令即将执行，工具可以先询问你是否允许。Island 能做什么，取决于宿主是否发送了可回复的请求。

| 方式 | 适合场景 | 审批地点 |
| --- | --- | --- |
| 读取本地日志 | 查看最近会话、任务、用量和已落盘的改动 | 原工具 |
| Hook 仅监控 | 希望及时收到开始、结束和等待提醒，或已经有其他审批工具 | 原工具 |
| 交互 Hook 或插件 | 在面板中处理支持的权限、问题或计划 | 能验证并回复的请求在 Island 处理，其他情况回到原工具 |

### 常用工具

| 工具 | 可用能力与限制 |
| --- | --- |
| Codex CLI | 会话、子任务、计划、文件差异和额度。`PermissionRequest` 可逐次允许或拒绝，普通 `PreToolUse` 只更新状态 |
| Claude Code | 项目日志、子任务、工具和改动。交互接入支持权限、提问、计划反馈及部分 MCP 表单 |
| Codex 桌面版、Orca、Claude Desktop | 按可用索引和会话标识合并记录。桌面交互默认关闭，只读卡片可以跳回宿主 |
| OpenCode | 读取本地数据库。插件在宿主提供回复接口时可处理权限、问题和简单表单 |
| Gemini CLI、Cursor、Antigravity、Trae | 以客户端提供的生命周期、工具事件和权限提醒为准 |
| Qwen Code、Qoder、CodeBuddy、ZCode、GitHub Copilot | 按宿主支持的请求类型处理。部分操作仍要求原生确认 |
| Kimi Code、DeepSeek Harness、Hermes、OpenClaw、Pi 等 | 通过本地记录、Hook 或插件查看活动。部分插件需要在宿主中另行启用 |

完整清单分为[本地记录与窗口跳转](Docs/Monitor.md)和[可安装的 Hook、插件与回滚方式](Docs/Integrations.md)。工具版本、运行方式和日志格式都会影响可用功能。

<details>
<summary><strong>接入 Codex 或 Claude Code，逐步检查</strong></summary>

1. 在「设置 → 集成」找到实际使用的 CLI 配置目录。使用独立配置时，先点「添加 CLI 分支」，避免把 Hook 安装到另一套环境。
2. 开启对应工具。Codex 用户可点「检查授权」，核对命令的实际路径、来源和事件，确认后再选择信任。也可以在 Codex 内使用 `/hooks` 检查。自动配置新 Agent 默认关闭。
3. 新开一个会话，发送一条普通消息，检查面板是否从工作中切换到完成。已有会话可能还在使用启动时的配置。
4. 需要 Claude 订阅窗口时，另行打开「设置 → 用量 → 连接 Claude Code 状态栏」。这项桥接保留已有状态栏的输出。

终端中可用以下命令查看接入状态。首次启动应用后才会有这个助手。

```bash
~/.island/bin/island --version
~/.island/bin/island hooks list
```

</details>

<a id="usage"></a>
## 配额、余额与用量

在「所有账号」中，同一供应商的账号排在同一张卡内。点击邮箱切换顶部显示的账号。无法可靠匹配登录身份时会显示短标识或来源名。屏幕共享前可开启「隐藏账号邮箱」。

- **刷新单个账号**　悬停在账号行上，点击该行的刷新按钮。
- **刷新同一供应商**　点卡片右上角的刷新按钮。
- **刷新全部来源**　点用量面板顶部的刷新按钮。面板隐藏了滚动条，仍可用触控板或滚轮上下查看。

| 想看什么 | 从哪里读取 |
| --- | --- |
| Codex 的 5 小时、每周窗口与积分 | 会话日志。可选用 Codex app-server 读取当前账号及重置卡 |
| Claude 的 5 小时和每周窗口 | Claude Code 状态栏桥接，或 Claude Desktop 的本地历史。已知支持 5 小时窗口但数据过期时，可能显示「暂无新读数」 |
| Cursor、Antigravity | 可用的本地桌面缓存。安装并登录 Antigravity CLI 后可手动刷新模型组 |
| DeepSeek 账户余额 | 在「添加来源」中选择 DeepSeek，安全输入自己的密钥，或明确选择 DSH 目录导入，再点「添加并查询」 |
| MiniMax、智谱、Z.ai、Kimi、Devin 等 | 通过各自的可选来源连接。团队账期、API 余额和个人订阅窗口分别展示 |
| 自建服务 | 配置 New API 或注册自定义脚本来源，推送窗口、余额和有效期 |

**怎样读懂缺失的数据？**「仅本地消耗」表示有 Token 记录，尚无服务商剩余额度。「暂无新读数」表示当前没有可用的新样本。两者都不能按额度耗尽处理。刷新本地缓存时，如果宿主没有写入新样本，采样时间仍会保留。费用由已有日志或模型标价估算，实际账单以服务商为准。

更多细节见[用量、预警和通知](Docs/Usage.md)及[各服务商所需权限与可用地区](Docs/AdditionalProviders.md)。

<a id="remote"></a>
## 远程开发与 iPhone

**SSH 和 Docker**　在「设置 → SSH 远程」添加已验证的主机。先检查系统和工具，再选中需要接入的 Agent 并点「配置」。这一步会把助手和选定的 Hook 部署到远端。只想在 Mac 看进度时，选择「只接收状态」。[远程配置与终端定位](Docs/Remote.md)

**iPhone**　配套客户端支持 iOS 17 及以上，需用 Xcode 自行签名安装。两台设备连接同一局域网，在 Mac 的「设置 → iPhone」中启用连接并显示二维码。用手机扫码，确认两边的六位数字完全一致后再允许。新设备默认只能看 Agent、项目名和状态，审批、追问、文件预览等权限可分别授予和撤回。[构建、配对和权限说明](Docs/Companion.md)

<details>
<summary>查看 iPhone 模拟会话、审批和提问</summary>

<p align="center">
  <img src="Docs/Previews/iPhone/Sessions.png" width="30%" alt="iPhone 会话列表">
  <img src="Docs/Previews/iPhone/Approval.png" width="30%" alt="iPhone 审批界面">
  <img src="Docs/Previews/iPhone/Question.png" width="30%" alt="iPhone 回答问题">
</p>

</details>

<a id="privacy"></a>
## 数据与权限

Island 默认从本机恢复会话。提示词、命令、项目路径、账号和文件差异可能出现在面板中。共享屏幕前，建议先隐藏邮箱并检查通知预览和会话过滤设置。

| 功能 | 访问范围 | 如何控制 |
| --- | --- | --- |
| 本地会话 | 当前用户可读的日志、会话索引与部分进程信息 | 「设置 → 通用 → 读取本机会话记录」。关闭后，已启用的 Hook 仍可独立上报 |
| 工具接入 | 选中工具的配置文件或插件目录 | 「设置 → 集成」逐项开启或移除。修改前会保留回滚备份 |
| 窗口跳转 | 部分应用需要辅助功能或自动化权限 | 按需要授予。无法定位唯一目标时，可能只激活原应用 |
| 在线配额 | 请求所选服务商的额度或账单接口，所需密钥保存在本机钥匙串 | 「设置 → 用量 → 来源」逐项添加、停用或移除 |
| SSH、iPhone、Bark | 按所选功能与远端主机、配对手机或通知服务器通信 | 分别开启。可撤销手机权限，限制文件目录，关闭通知中的对话预览 |

数据目录为 `~/.island`。其中 `bin/island` 是命令行助手，`hooks/state.json` 记录已接入的工具，`backups/` 可能含旧配置中的凭据。用量索引保存聚合统计和读取位置，不保存原始提示词或模型回复。**请勿公开整个数据目录、配对二维码、真实配置或带有账号的截图。**

<a id="faq"></a>
## 常见问题

<details>
<summary><strong>启动后看不到面板，或会话列表为空</strong></summary>

先从菜单栏打开「交互预览」。如果示例正常，检查「设置 → 显示」选择的显示器，再检查「全屏时隐藏」和「空闲时自动隐藏」。全屏隐藏默认开启。

如果只缺少真实会话，检查是否开启本机记录、是否命中过滤规则或已归档，并新发一条消息。工具使用了非默认目录时，可按[本地会话指南](Docs/Monitor.md)配置 `~/.island/monitor-roots.json`。这个文件用于补充读取目录，安装 Hook 需要另外在「集成」中指定对应配置。

</details>

<details>
<summary><strong>能看到会话，为什么不能直接审批？</strong></summary>

先确认当前会话是否只来自日志或「仅监控」Hook。只有宿主发送可回复的请求，Island 才能在面板中返回决策。检查是否安装到正确的配置目录，确认宿主信任状态并新开会话。过期、已取消或无法确认归属的请求请回原工具处理。

</details>

<details>
<summary><strong>点卡片只切换到应用，没有定位到具体标签页</strong></summary>

集成终端通常需要安装对应的编辑器扩展并重载窗口。多个标签指向同一目录、缺少会话标识或没有自动化权限时，Island 可能无法唯一定位。远程会话可参考 [SSH 终端定位](Docs/Remote.md) 建立本机与远端的对应关系。

</details>

<details>
<summary><strong>为什么只有 Codex 配额，或者 Claude 没有 5 小时窗口？</strong></summary>

每个服务商独立提供读数。先检查账号筛选和来源开关，再确认相应客户端近期是否写入数据。Claude Code 可接入状态栏后新开一次对话，Claude Desktop 则取决于可用的历史样本。如果服务商未提供该窗口，Island 无法从 Token 消耗推算剩余百分比。

</details>

<details>
<summary><strong>怎样减少展开和声音提醒？</strong></summary>

在「设置 → 通用」调整悬停延迟、鼠标离开时自动收起和提醒停留时间。开启「智能抑制」后，正在查看对应终端标签时会减少自动展开。也可以在「通知」和「声音」中分别调整提醒。

</details>

<a id="remove"></a>
## 更新与卸载

**更新**　退出 Island，将旧的 `Island.app` 暂时移出个人或系统的「应用程序」目录，保留 `~/.island`，再运行安装脚本。打开新版本并检查集成状态。若需要回退，先退出新版本并移走应用，再放回原版本。不要同时运行两份应用。

**卸载**　先移除接入，再移走应用，以免宿主继续调用已不存在的助手。

1. 在「设置 → 集成」关闭自动配置，移除已启用的 Hook 和编辑器扩展。如接入过 Claude 状态栏，也在「用量」中移除桥接。
2. 在对应设置中清理远端接入、取消手机配对、移除在线来源及密钥，关闭「登录时打开」。
3. 运行 `~/.island/bin/island hooks list` 复查。若配置曾被其他程序修改，按[回滚说明](Docs/Integrations.md)检查保留下来的片段。
4. 退出并移走 `Island.app`。确认无需回滚后，再决定是否删除 `~/.island` 中的本地索引与备份。

<a id="development"></a>
## 开发与扩展

### 从源码构建

准备 macOS 14+、Xcode（Swift 5.10+）、Go 1.23+ 和 Python 3。以下命令构建 Apple Silicon 与 Intel 通用应用，运行测试并检查打包后的应用。

```bash
git clone https://github.com/LEquipier/Island.git
cd Island
Scripts/build.sh
Scripts/test.sh
```

应用位于 `dist/Island.app`。如果已经安装 Island，先退出运行中的版本。希望隔离开发数据时，可在仓库根目录启动一个临时配置。

```bash
ISLAND_HOME="$(mktemp -d)" ./dist/Island.app/Contents/MacOS/Island
```

| 开发任务 | 命令或入口 |
| --- | --- |
| 构建当前架构的调试版 | `Scripts/build.sh debug`，输出 `.build/Island.app` |
| 单独运行 Swift 测试 | `swift test -j 4` |
| 验证已构建的通用包及 CLI 通信 | `python3 Scripts/verify-package.py` |
| 生成 DMG、源码压缩包和摘要 | 在干净的发布工作区先运行 `Scripts/build.sh`，再运行 `python3 Scripts/distribute.py` |
| 构建 iPhone 模拟器版 | `iPhone/build.sh simulator`，真机签名见 [iPhone 指南](Docs/Companion.md) |

### 接入自己的工具

无需改动 Swift 代码即可把自有工具的进度送到 Island。下面两条命令只用模拟数据做离线校验，不发送真实事件，也不需要服务商密钥。

```bash
printf '%s\n' '{"session_id":"demo-1","hook_event_name":"UserPromptSubmit","prompt":"Run tests"}' |
  ~/.island/bin/island --source demo-agent --validate
```

```bash
printf '%s\n' '{"account":"demo","windows":[{"label":"5h","used_percent":41}],"ttl_seconds":900}' |
  ~/.island/bin/island usage push --source custom.demo --validate
```

真实会话应使用稳定的 `session_id`。`Stop` 表示当前回合结束，`SessionEnd` 表示会话结束。真实用量推送需要先注册并启用脚本来源。详见[自定义 Agent](Docs/Integrations.md)、[内部事件模型](Docs/Contract.md)和[用量读数格式](Docs/Usage.md)。

### 反馈与贡献

欢迎通过 [Issues](https://github.com/LEquipier/Island/issues) 提交可复现的问题。请附上 macOS 和 Island 版本、芯片类型、工具版本、接入方式、最短复现步骤及预期结果。可以从「设置 → 关于 → 诊断报告」导出摘要，分享前请再次检查。复现涉及审批或余额时，请使用模拟请求和虚构账号。

提交代码前，请为行为变更补充回归测试，运行 `Scripts/test.sh`，确认没有加入个人路径、真实会话、密钥或本机构建产物。

<a id="english"></a>
## English quick start

Island brings AI coding sessions, approval requests and usage limits to the top of your Mac display. It works on macOS 14 or later, with or without a notch, on Apple Silicon and Intel.

1. [Download Island.dmg](https://github.com/LEquipier/Island/releases/latest/download/Island.dmg). Open the image and double-click **Install Island.command** or drag the app to Applications. The build is ad-hoc signed and has no Apple notarization. Check the [release checksums](https://github.com/LEquipier/Island/releases/latest) before opening.
2. Choose **Interactive preview** from the menu bar to explore sample sessions. Press **Control + G** to switch sessions or **Control + Option + U** to see usage.
3. Local logs provide a read-only view. Enable individual hooks in **Settings → Integrations** to respond to supported requests. Start a new session after setup. Archiving a card only hides it in Island.
4. Before uninstalling, remove hooks and optional integrations in Settings. Keep `~/.island` private because its backups may contain credentials.

## 许可

项目代码采用 [MIT](LICENSE)。随附的 Departure Mono 字体由 Helena Zhang 制作，按 [SIL Open Font License 1.1](Resources/Fonts/OFL.txt) 分发。文中工具名称归各自权利人所有。Island 为独立开源项目。
