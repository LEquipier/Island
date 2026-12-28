<div align="center">
  <img src="Resources/Island.iconset/icon_128x128@2x.png" width="108" alt="Island">
  <h1>Island</h1>
  <p>在 Mac 刘海和菜单栏看进度、处理审批、查看 AI 编程额度。</p>
  <p>A native macOS dashboard for AI coding sessions, approvals and usage.</p>
  <p><a href="https://github.com/LEquipier/Island/releases/latest/download/Island.dmg"><strong>⬇ 下载 Island for Mac</strong></a>　·　<a href="https://github.com/LEquipier/Island/releases/latest">版本与校验值</a>　·　<a href="LICENSE">MIT</a></p>
  <p>macOS 14+ · Apple Silicon &amp; Intel · 无刘海屏幕也可使用</p>
</div>

![Island 会话看板，使用模拟数据](Docs/Previews/overview.png)

## 安装

**图形安装**　打开 [Island.dmg](https://github.com/LEquipier/Island/releases/latest/download/Island.dmg)，双击 `Install Island.command`。也可以把 Island 拖进「应用程序」。

**终端一键安装**　复制整行运行，无需 sudo、Xcode 或 Homebrew。可先[查看脚本](install.sh)。

```bash
installer="$(curl -fsSL https://raw.githubusercontent.com/LEquipier/Island/main/install.sh)" && /bin/bash -c "$installer" island-install
```

脚本下载当前 Release，核对 SHA-256、应用标识和代码签名，安装到 `~/Applications/Island.app` 后启动。镜像内的脚本直接使用随附应用。若个人或系统应用程序目录已有同名应用，脚本会退出。升级前请先退出 Island 并移走旧应用，保留数据目录。

当前构建采用本地临时签名，未经 Apple 公证。macOS 可能阻止首次打开。请先核对发布来源和校验值，再按系统提示决定是否打开。也可以按下方步骤在本机编译。

## 第一次使用

1. 点菜单栏的像素图标，选择「交互预览」。演示使用模拟会话，可以试着回答问题或批准命令。
2. 启动 Codex、Claude Code 等工具。Island 从支持的本地日志恢复会话，点卡片回到对应窗口。按 **⌃G** 切换会话。归档只从 Island 看板隐藏会话，可在设置中恢复。
3. 想在面板中处理审批时，打开「设置 → 集成」，选择需要接入的工具，按宿主提示授权并新开会话。已有审批工具可选择「仅监控」。安装脚本不会代为信任 Hook。
4. 打开用量面板查看账号和额度。同一供应商的多个账号归在一起。限额窗口按实际读数展示，未返回的数据不会推算。其他余额接口可在「设置 → 用量 → 来源」按需添加。

| 会话与审批 | 用量与额度 |
| :---: | :---: |
| ![模拟审批](Docs/Previews/approval.png) | ![模拟用量](Docs/Previews/usage.png) |

## 接入与隐私

- [本机会话与窗口跳转](Docs/Monitor.md) · [Hook 安装、移除和自定义 Agent](Docs/Integrations.md) · [事件模型](Docs/Contract.md)
- [用量、通知与声音](Docs/Usage.md) · [可选服务商及数据范围](Docs/AdditionalProviders.md)
- [SSH 和 Docker](Docs/Remote.md) · [iPhone 局域网配对及权限](Docs/Companion.md)

会话可能包含代码、路径、账号和命令。请只启用需要的来源。远程接入、手机配对、在线用量查询和通知可能向所选设备或服务传输数据。提交问题时请使用模拟数据，避免上传日志、凭据、二维码、真实对话截图或 `~/.island` 中的文件。

卸载前，先在设置中移除已装 Hook 和扩展，关闭远程接入并移除已保存的服务商密钥，再退出并移走应用。按需保留 `~/.island` 中的配置与回滚备份。

## 从源码构建

在 macOS 上安装带 Swift 5.10 或更高版本的 Xcode、Go 1.23+ 和 Python 3，然后在项目根目录运行以下命令。

```bash
Scripts/build.sh
Scripts/test.sh
open dist/Island.app
```

默认生成通用应用及远程助手。测试使用临时配置和模拟数据。打包可运行 `python3 Scripts/distribute.py`。iPhone 客户端可单独打开 `iPhone/IslandPhone.xcodeproj` 编译，真机安装需配置自己的签名。

## 许可

项目代码采用 [MIT](LICENSE)。随附的 Departure Mono 字体由 Helena Zhang 制作，按 [SIL Open Font License 1.1](Resources/Fonts/OFL.txt) 分发。文中工具名称归各自权利人所有。Island 为独立开源项目。
