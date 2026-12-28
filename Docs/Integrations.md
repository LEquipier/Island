# Island 接入与回滚

## 本机使用

启动 macOS 应用后，命令行助手位于 `~/.island/bin/island`。首次发布助手只写入 Island 自己的目录。打开「设置 → 集成」可以检查各 Agent 的连接状态，按需开启 CLI Hook 和编辑器扩展。已有审批工具时，选择「仅监控」可避免两个面板一起等待输入。新增 Hook 后从新会话开始验证。

- 「自动配置新 Agent」默认关闭。用户开启后，现有和新检测到的工具会被检查。手动关闭的集成、被手动删除的单个事件、文件冲突和其他阻塞式审批均不会被后台强制覆盖。
- 「添加 CLI 分支」可指定另一份 Claude、Codex、Grok、Kimi Code、Hermes、Qoder、Qwen 或 CodeBuddy 配置目录。只有再开启对应开关才会向其写入。
- Codex 用户可点「检查授权」核对每条命令。点击「信任以上命令」后，Island 调用 Codex 自身的 `hooks/list` 和 `config/batchWrite`，核对路径、事件、已安装助手与命令内容并验证写入结果。也可在 Codex 内运行 `/hooks` 自行检查。无人值守的配置流程不会写入信任。
- Hermes、OpenClaw 的插件还需要宿主启用。安装后可点「启用」，确认后才运行宿主 CLI。重启 OpenClaw Gateway 单独确认，连接会短暂中断。Trae 还需在全局 Hooks 设置中启用 Configured Hooks。
- IDE 设置用于内置终端跳转。用本机编辑器提供的 CLI 注册本地 VSIX，安装后重载窗口。扩展只显示匹配的终端。进程父链优先，其次匹配 TTY 和工作目录。有相同优先级的多个候选时不执行。

### 常用命令

~~~sh
~/.island/bin/island hooks list
~/.island/bin/island hooks list --json
~/.island/bin/island hooks install claude --observe-only
~/.island/bin/island hooks install dsh --profile desktop
~/.island/bin/island hooks install codex
~/.island/bin/island hooks repair codex
~/.island/bin/island hooks remove codex
~/.island/bin/island hooks add claude /absolute/path/to/another-claude-config
~~~

DSH 支持单独指定 `desktop`、`dsh-tui`、`acp` 或 `headless`。只需桌面版时，使用上面的 `--profile desktop`。修复会沿用所选配置，其他配置保持原样。DSH 接入仅上报状态。

`hooks add` 返回用于 `install`、`remove` 和 `forget` 的配置 ID。`hooks remove-all --yes` 会关闭自动配置并尝试移除本地登记的接入。命令行不会接受外部传入的「批准某请求」或「向某会话发送文字」命令。

### 回滚

配置文件变更前会在 `~/.island/backups/` 留下仅当前用户可读写的备份。备份可能含旧配置中的私密信息，请勿上传。接入记录保存在 `~/.island/hooks/state.json`。如配置没有被再次修改，移除时可按原始字节和文件模式恢复。若其他工具后来修改了同一个 JSON 文件，将只移除 Island 登记且仍然一致的命令，保留其他命令和属性。对 TOML、YAML 只撤销登记的片段。已被编辑的插件会保留并提示检查。

卸载 Codex Hook 时会尽量撤销由本应用授予、仍与当前记录完全匹配的信任。若 CLI 已删除、记录失效或授权来自用户手动操作，需在 Codex 内另行检查。其他工具的配置、登录信息和 SSH 连接不属于本地 Hook 清理范围。

## 接入范围

| 客户端 | 写入位置或接入方式 | 交互范围 |
|---|---|---|
| [Claude Code](https://code.claude.com/docs/en/hooks) | `~/.claude/settings.json` | 权限、逐题选择与自由文本、计划审核和反馈、简单 MCP 表单 |
| [Codex](https://learn.chatgpt.com/docs/hooks) | `~/.codex/hooks.json` | PermissionRequest 逐次允许或拒绝。普通 PreToolUse 只更新状态 |
| [ZCode](https://zcode.z.ai/en/docs/hooks)、[Qoder](https://docs.qoder.com/cli/hooks)、[Qoder CN](https://docs.qoder.cn/en/cli/hooks)、[Qwen Code](https://qwenlm.github.io/qwen-code-docs/en/users/features/hooks/)、[CodeBuddy](https://www.codebuddy.ai/docs/cli/hooks) | 各自用户级 JSON 的事件列表 | 按相应版本提供的 PermissionRequest 响应。缺少工具内容时交还宿主 |
| [GitHub Copilot](https://docs.github.com/en/copilot/reference/hooks-reference) | `~/.copilot/hooks/island.json` | 使用独立的顶层决策格式。沙箱外请求保留原生确认 |
| [OpenCode](https://opencode.ai/docs/build/plugins/migrate-v1) | `~/.config/opencode/plugins/island.js` | V1.18.29+ 的 server 入口和 V2 的 setup 入口。宿主提供回复方法时支持权限、问题和简单表单 |
| [Gemini CLI](https://geminicli.com/docs/reference/configuration/)、[Antigravity](https://antigravity.google/docs/hooks/?tab=cli)、Cursor、Trae、Trae CN | Agent 的全局设置、Hook 文件或独立插件 | 生命周期、工具与完成事件。权限提醒按客户端提供的数据展示 |
| [Factory Droid](https://docs.factory.com/harness/hooks)、[Devin](https://docs.devin.ai/desktop/devin-local/customizations)、[QoderWork](https://docs.qoder.com/qoderwork/hooks)、[QwenWork](https://www.alibabacloud.com/help/en/qwenwork/qw-hooks)、[Grok Build](https://docs.grok.com/build/features/hooks)、[Kiro CLI V3](https://kiro.dev/docs/cli/hooks/) | 专用 Hook 文件或用户设置 | 会话观察。Droid 使用顶层事件表，Kiro 使用版本化触发器 |
| [Kimi Code](https://www.kimi.com/code/docs/en/kimi-code-cli/customization/hooks.html)、旧 Kimi 目录、[CodeWhale](https://www.codewhale.ai/docs.html)、[Mistral Vibe](https://docs.mistral.ai/vibe/code/cli/hooks) | 当前用户 TOML 中独立标记的区块 | 各宿主支持的生命周期事件 |
| [Hermes](https://hermes-agent.nousresearch.com/docs/developer-guide/plugins)、[OpenClaw](https://docs.openclaw.ai/automation/hooks)、[Amp](https://ampcode.com/docs/plugin-api)、Pi、Oh My Pi、Gajae Code、MiMoCode、[DeepSeek Harness](https://github.com/deepseek-ai/DeepSeek-Harness/blob/master/docs/user/develop/basic/publish.md) | 原生宿主插件目录或 DSH 的 Cordis 配置层 | 只报告状态。部分版本仍需由宿主启用插件或确认信任 |
| WorkBuddy 与豆包工作 | 同源 CodeBuddy 会话识别或自定义事件输入，桌面状态由监控模块单独处理 | 没有独立可验证的通用 Hook 安装器 |
| VS Code、Insiders、Cursor、Antigravity IDE、Windsurf、Trae、Trae CN、VSCodium | 用编辑器命令行注册 `island.terminal-focus` | 通过已注册 URI 处理器跳转，不向终端写入命令 |

表格表示实现方式。不同宿主和版本的事件字段、审批顺序、插件启用要求会变化。生成配置成功只表示文件已正确处理。首次使用还需确认当前版本的宿主加载了对应配置。尤其要关注旧版 MiMoCode、Gajae Code、Kimi 和自定义配置目录的发现规则。无人值守的应用启动不会尝试接管已有审批服务。

## 自定义 Agent

每次把一个 JSON 对象写到助手标准输入。来源 ID 使用 `[a-z][a-z0-9_-]{0,63}`，不能占用内建名称和 `_custom_`。每个会话使用稳定且不重复的 `session_id`。

~~~sh
printf '%s\n' '{"hook_event_name":"SessionStart","session_id":"demo-1","cwd":"/tmp"}' | ~/.island/bin/island --source demo-agent
printf '%s\n' '{"hook_event_name":"UserPromptSubmit","session_id":"demo-1","prompt":"Check build"}' | ~/.island/bin/island --source demo-agent
printf '%s\n' '{"hook_event_name":"Stop","session_id":"demo-1","last_assistant_message":"Done"}' | ~/.island/bin/island --source demo-agent
printf '%s\n' '{"hook_event_name":"SessionEnd","session_id":"demo-1"}' | ~/.island/bin/island --source demo-agent
~~~

`Stop` 结束一个回合，`SessionEnd` 移除会话。`Notification` 携带 `notification_type=permission_prompt` 时只提醒，不向自定义 Agent 返回决策。工具调用可以发 `PreToolUse`、`PostToolUse` 或 `PostToolUseFailure`。默认打印空 JSON 对象并尽力送达。断开连接、超时、数据缺失或不支持的审批均回到宿主原有流程。

标准事件无需单独清单。可在「设置 → 扩展 → 自定义 Agent」添加、校验、编辑和删除 `~/.island/integrations/demo-agent.json`。清单按事件读取，支持显示名、字段别名、事件名、终止工具、默认输出及自定义跳转规则。

~~~json
{
  "displayName": "Build Desk",
  "fieldMap": {"workID": "session_id", "kind": "hook_event_name"},
  "eventMap": {"open": "SessionStart", "finished": "Stop"},
  "stdoutResponse": "",
  "terminatingTools": [{"name": "Deliver", "when": {"final": true}}]
}
~~~

脚本可以通过 `island` 传递 `title`、`project`、`fallback_title`、`model`、`effort`、`host_label` 和最多 16 个 `jump` 字符串变量。跳转模板的 `{session_id}` 对自定义来源加上来源前缀，`{raw_session_id}` 保留原值，`{ext.task_id}` 使用扩展变量。使用 `ISLAND_CUSTOM_HOOK=1` 或 `--island-custom` 标记自定义包装器，避免修复时追加重复命令。交互式事件需原样转发回复且避免后台运行。

~~~sh
printf '%s\n' '{"session_id":"demo-1","hook_event_name":"Stop","island":{"version":1,"project":"Site","jump":{"task_id":"7"}}}' | ~/.island/bin/island --validate --source demo-agent
~~~

`--validate` 只校验，不连接应用、不写日志。结果包括 `ok`、`errors`、`warnings` 与 `resolved`。实际运行时 `~/.island/logs/bridge.log` 记录时间、来源和事件状态，不记录具体消息、命令及答案。交互进程会通过同一用户权限校验的 Unix socket 等待当前请求的一次性回复。断线、重复回复和请求过期均不会产生新的允许决策。

## 本地会话追问

`SessionFollowUp.send(_:to:confirmed:onEvent:onCancel:)` 只接受界面逐条确认后的本机 Codex 或 Claude CLI 消息。检查原始会话 UUID、目录所有者、日志路径和最新终态、进程占用、文件变更及独立的并发锁。当前支持默认账户目录内 24 小时以内的未压缩 JSONL。子 Agent、桌面应用、SSH、未核实来源、已过期或处于活动状态的回合会被拒绝。

- [Codex app-server](https://learn.chatgpt.com/docs/app-server) 先读取并恢复原线程，再确认用户审批和只读沙箱，最后通过标准输入的 JSON 帧开始单次回合。需要更大网络或文件授权的请求不会获得额外权限。
- Codex 追问中出现[网页操作请求](https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation#safe-url-handling)时，先核对服务名、域名和完整网址，再决定是否打开浏览器。完成操作后，回到 Island 单独点按继续。请自行判断网站是否可信。普通审批、批量操作和手机回复均不能替代该确认。完整网址仅在本次请求存续期间保存在本机内存中，不写入会话记录或推送。
- [Claude Code CLI](https://code.claude.com/docs/en/cli-reference) 只在项目已被 Claude 信任时使用原会话 ID，以计划模式和受限工具集处理问题。只允许读取、搜索和提问。
- 用户文字不拼入 Shell 命令。答复通过已有审批面板传回，关闭、超时和取消会释放尚未处理的请求。取消后请先查看原会话结果。实际发送会使用本机相应 CLI 的登录状态和用量。

## 开发与验证

~~~sh
swift build --product IslandBridgeCLI
swift test --filter IslandIntegrationsTests
.build/debug/IslandBridgeCLI hooks templates
~~~

`ISLAND_HOME` 可指向绝对路径，隔离运行时文件和套接字。此时助手按 `$ISLAND_HOME/config-home` 解析测试用的用户配置。应用打包时将 `IslandBridgeCLI` 放到 `Contents/Helpers/island`。远程模板导出只包含占位符 `__ISLAND_HELPER__` 和 `__ISLAND_ROOT__`，由远程模块在已验证的目录中替换。

测试覆盖并发 socket、一次性应答、主机离线回退、命令行子进程、JSON/TOML 合并、外部修改保留、权限冲突、手动删除、插件语法与清单编辑。已安装的 VS Code 和 Codex CLI 可在临时目录中分别验证 VSIX 的注册与卸载，以及官方 Hook 信任 API。OpenCode、Hermes、真实消息发送和模型回复使用模拟宿主测试。测试不向真实供应商发送追问，也不会写入日常 Agent 配置。
