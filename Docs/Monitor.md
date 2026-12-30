# 本地会话与跳转

在「设置 → 通用」开启「读取本机会话记录」后，Island 在后台读取当前用户的会话文件、会话索引和进程元数据。启动时默认恢复最近 2 小时的会话。看板保留时间达到或超过历史清理时长时，扫描会额外回溯相应时长。选择不自动清理时，首次扫描最多追溯 14 天，Orca 进行中的原生对话单独保留。首次恢复静默，不重复提醒已完成的工作。关闭后，已连接的主动 Hook 可以独立工作。

## 看板与历史

收起时的数字只统计看板上正在运行或等待处理的会话。已完成的置顶项仍显示在列表中，不占用活跃计数。未读结果以小圆点提示，待处理请求优先显示铃铛。

在「设置 → 通用 → 看板保留时间」按秒调整。未读完成默认保留 600 秒，查看后改为从查看时起保留 30 秒，未读失败默认一直保留。填 0 关闭该类倒计时。运行中、待处理和置顶会话不受倒计时影响。

到期后点面板上的时钟图标进入「历史会话」，点「恢复」可重新放回看板并开始新的保留周期。历史默认按最近活动清理，手动归档另有恢复入口。两者都只整理 Island 本地视图。退出应用后，历史依赖可重新读取的本地记录，Island 不额外保存对话正文。

## Codex 后台任务

「设置 → 会话过滤 → 内置过滤」中的 Codex 记忆任务规则会检查专用目录、内部角色和记忆整理指令的开头。匹配的任务不会占用看板或唤醒空闲面板。过滤只改变 Island 的显示，不会终止后台进程、删除历史或更改 Codex 的记忆设置。

## 来源与边界

| 来源 | 可读取的内容 |
| --- | --- |
| Codex CLI、ChatGPT/Codex 桌面版 | 按日期保存的 rollout、线程索引、模型和用量、子会话、工具调用、计划及差异 |
| Orca | 打开的原生标签、当前轮状态、标题及会话标识。用 provider thread ID 合并对应的 CLI 记录，多个账号指向同一目录时去重 |
| [Claude Code](https://code.claude.com/docs/en/how-claude-code-works) | 项目日志、子任务、提问、计划、写入和编辑、结束与错误 |
| Claude Desktop | Code、Cowork 的本机索引。按 CLI ID 合并已有日志。Chat 仅在前台已授权、可见窗口明确提供 Claude 对话 UUID 时读取标题和状态，不读取浏览器配置、聊天正文或账户记录 |
| [Kimi Code](https://github.com/MoonshotAI/kimi-code/blob/main/docs/en/guides/sessions.md)、[旧版 Kimi](https://moonshotai.github.io/kimi-cli/en/configuration/data-locations.html) | 新旧 Wire 消息、子任务、会话元数据、模型可用时的上下文和用量 |
| [WorkBuddy](https://github.com/vastsa/PI-Desktop/issues/132)、CodeBuddy | 项目 JSONL、独立工具事件、可识别的桌面会话索引 |
| [QwenWork](https://github.com/stevensilu/ai-project-finder)、QoderWork | 旧版项目记录、chats 和 sub_chats 元数据。QwenWork 也读取兼容 OpenCode 的本地运行库 |
| [豆包工作](https://github.com/hiraeth1992/agent-trajectory) | 仅处理 agent 工作区中已落盘的明文 trajectory.jsonl。没有时间和用量时不估算。飞书中的云端聊天未接入 |
| [Windsurf](https://docs.windsurf.com/windsurf/cascade/hooks)、[Trae](https://forum.trae.cn/t/topic/184064) | 仅处理已有的 Cascade 导出、Trae 明文会话摘要和兼容 Codex 的 CLI 日志。不主动开启转录，不读取受保护的聊天库 |
| Antigravity、[MiMoCode](https://www.hansard.dev/imports/mimo-code/) | Antigravity 读取本机会话摘要中的标题、状态、项目和子会话标识。MiMoCode 支持兼容 OpenCode 的 SQLite 记录 |
| OpenCode | 系统 SQLite 只读访问 v1 和 v2 会话、消息、待办，优先保留 v2 |
| Hermes | 根目录和各个 profile 的会话表、消息、模型、用量。无法识别或已隐藏的会话不展示 |
| DeepSeek Harness | 本机与 profile 中的 JSONL 或 Zstandard 会话。压缩记录需要系统或 Homebrew 提供 zstd |
| Gemini、Qwen、Cursor、Copilot、Pi、Oh My Pi、OpenClaw 等 | 各自可识别的 JSON 或 JSONL 消息。未写入文件的内容需要对应的 Hook 或插件 |
| 终端进程 | 用户、PID、进程启动时间、父链、终端设备、项目目录和监听端口。不采集整行进程参数或环境变量 |

日志解析不能代替等待响应的 Hook。只读问题或审批会引导回原应用。大型历史文件首次读取有大小上限，靠前的旧消息和过大的单行可能不显示。文件更改通过 FSEvents 合并通知。JSONL 追加读取，保留半写的 UTF-8 行，轮换后重新定位。JSON 和压缩记录发生变化时做有界重读。不同宿主升级后可能调整存储格式。

可在 `~/.island/monitor-roots.json` 追加配置目录，根目录里应当有相应的 sessions、projects 或会话数据库。下一次重新扫描自动生效。

```json
{
  "codex": ["~/example-codex-home"],
  "claude": ["~/example-claude-home"]
}
```

## 上下文、速度与目标

- 只有实际记录提供上下文比例、窗口大小和使用量时，才显示百分比。累计账单 token 和当前上下文是不同的统计值。
- 输出速度优先使用宿主报告的值或生成耗时。否则以本轮已观察的输出 token 与经过时间估算，界面以约等号标明。等待工具执行的时间可能影响估算。没有充分信息时不显示。
- 支持 [Codex 的目标](https://developers.openai.com/cookbook/examples/codex/using_goals_in_codex)、[Claude 的目标命令](https://code.claude.com/docs/en/commands)、DSH 的会话进度和兼容的目标事件。可区分继续、暂停、阻塞、预算或用量受限、完成和清除。预算百分比表示已用 token 占比，不能推算任务完成率。

## 跳转

Island 优先查找与应用完整 Bundle ID 匹配的自定义规则，保存在 `~/.island/integrations/*.json`。当前用户应拥有规则目录和文件，且不允许组用户或其他用户修改。跳转模板仅接受已在目标应用注册的 scheme。替换变量按 URL 查询值编码，空值替换为空字符串。可用变量包括 `session_id`、`raw_session_id`、`cwd`、`tty`、`pid`、`bundle_id`、`tmux_pane` 和 `ext.*`。

| 宿主 | 定位方式 |
| --- | --- |
| Terminal、iTerm2 | TTY 和 iTerm session ID，首次点击时可能申请自动化权限 |
| Ghostty | [AppleScript](https://ghostty.org/docs/features/applescript) surface ID、可选标题短标记，或唯一匹配的工作目录 |
| [WezTerm](https://wezterm.org/cli/cli/activate-pane.html)、[kitty](https://sw.kovidgoyal.net/kitty/remote-control)、[cmux](https://cmux.com/docs/api) | 宿主 CLI 与对应的 pane、window 或 surface。kitty 需已开启本地 socket |
| [Warp](https://github.com/warpdotdev/warp/issues/8611)、[Otty](https://docs.otty.sh/workflows/cli-usage) | 精确 session UUID 或 pane ID 对应的应用链接 |
| tmux、[Zellij](https://zellij.dev/documentation/cli-actions)、[Herdr](https://herdr.dev/tui/docs/cli-reference/) | 仅使用经过验证的 pane 或会话标识。tmux 校验 client、session、window 和 pane |
| [Rex](https://www.superlogical.com/rex/docs/reference/cli) | 已提供 Rex block UUID 且 CLI 和 Remote Control 可用时定位分屏 |
| [Kimi Code](https://github.com/MoonshotAI/kimi-code/pull/5388)、[WorkBuddy](https://github.com/fatedawn/agent-session-center/blob/main/CHANGELOG.md) | 用已注册的会话链接选中明确的会话，缺少标识时只尝试匹配已有窗口或标签 |
| VS Code、Cursor、Antigravity IDE、Windsurf、Trae 等 | 用户安装 Island 编辑器扩展后传入 PID、TTY、工作目录和会话标识 |
| Orca | 已连接的终端用 terminal switch。原生对话通过辅助功能查找会话标识或唯一匹配的标签 |
| [ChatGPT/Codex](https://developers.openai.com/codex/app/commands/#deep-links)、[Claude](https://support.claude.com/en/articles/14729294-open-claude-desktop-with-a-link) | 已有桌面对话的应用链接或辅助功能匹配。Claude CLI ID 与桌面对话 ID 可能不同 |
| Safari、Chrome、Edge、Brave 等 | 查找与已有会话 URL 完全匹配的标签，需自动化权限 |

在「设置 → 扩展 → 自定义跳转规则」中可关闭 Warp 标签切换，也可单独检查 [Kitty 本地套接字](https://sw.kovidgoyal.net/kitty/conf/#opt-kitty.allow_remote_control)配置。只有明确确认后才会向现有标准配置追加内容。遇到自定义路径、冲突、引用其他配置或文件已变更时会保留原状。更改后请重启 Kitty。撤销只移除仍与写入时一致的末尾片段。

Cursor 桌面对话优先按[客户端维护者介绍的会话链接](https://forum.cursor.com/t/open-an-existing-desktop-chat-from-the-command-line-by-id/181284)分派，终端会话继续使用终端定位。此链接的可用性随客户端版本变化。Codex 和 Claude 的日志支持区分上下文压缩开始、完成，不将内部摘要当成新的用户问题。

缺少权限、未提供目标标识或存在歧义时，只尝试激活已识别且仍运行的应用。URL 已派发不能证明目标应用完成了选择。智能抑制仅在能确认当前窗口或标签时生效。SSH 的远端 PID、TTY 和 pane 不会用作本机目标。

## 桌面审批与后台命令

桌面交互默认关闭。开启后仅对前台、签名匹配的 Codex、Claude、Antigravity 处理用户可见的弹窗，要求本地日志、会话标识或唯一标题、完整命令或单选项一致。点击后会再校验窗口、正文、按钮和原控件身份。不能确认时交还原界面。不会自动同意、永久授权、模拟键盘输入或更改系统权限。嵌入聊天正文的卡片、没有可访问对话框的版本、多选和自由文本需要原应用或主动 Hook。

「显示后台任务」控制卡片内的任务列表，关闭后仍可从菜单栏单独打开「后台任务」。打开后台任务时，面板内的会话每轮共用一份进程列表。面板收起、切换到用量页或切换器时停止刷新。多个会话使用同一目录时，单凭目录无法归属的任务不会出现在卡片中。

后台任务展示当前用户项目下的命令与本地 TCP 监听端口。打开前复查端口归属，地址限本机回环。仅目录相同的服务只读。可停止的命令还需明确的 agent 进程和启动时间、完整父链及匹配的工作目录。用户确认后复核身份，单独请求目标进程正常终止，不会杀掉进程组或升级强制终止。

## 回归验证

```sh
swift build --target IslandMonitor -j 3
swift test --filter IslandMonitorTests -j 3
```

测试使用临时会话、SQLite 数据库、合成进程树、独立回环端口和合成对话框。真实按钮、真实进程停止、第三方终端跳转与各应用的授权流程没有在测试中执行。桌面来源按当前可识别的本地格式适配，多数以脱敏样本验证，不能据此认定每个版本都能回到指定标签。

## 像素状态与完成计时

左侧角色代表模型系列。GPT 和 Codex 共用薄荷绿像素花结，白色亮点沿外圈逐格移动，Claude 是挥钳的小蟹，Gemini 是双星，DeepSeek 是喷水鲸。跨模型工具以上报的模型名为准，无法识别时显示工具角色。未知的自定义工具使用通用角色。进入「设置 → 显示 → 像素角色 → 预览动效」可翻页查看角色、切换动作，预览不会调用模型。

右侧图标代表任务状态。蓝色跳点表示思考或等待工具事件，紫色逐行书写表示编辑，青色终端光标表示命令执行，橙色沙漏表示等待审批。状态来自工具名称与事件类型。系统开启「减少动态效果」时使用静态帧。

成功完成时，结果卡显示绿色对勾和本轮耗时，包括等待回复的时间。优先使用同一轮的开始记录。只观察到中途工作事件时用「≈」表示观测时长，无法确定起点时省略耗时。自动收起沿用「设置 → 通用 → 自动提醒停留时长」，选择手动收起时保留卡片。
