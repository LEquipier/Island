# Island 用量与通知

## 接入和验证

在主线程创建 `UsageCenter(root:home:defaults:)`，调用 `start()` 和 `stop()`。默认根目录是 `~/.island`，设置 `ISLAND_HOME` 可以隔离通信目录。测试同时传入临时 home、root 和独立的 UserDefaults。预览调用 `UsageCenter.preview()`，只展示样例。

- `UsageHeader(center:compact:)` 分别适配约 199 pt 和 92 pt 的宽度，父级处理跳转。
- `UsageDashboard(center:)` 自带滚动，展示按账号筛选的额度、余额、重置卡、会话和消息统计、分时及每日或每月趋势、年度活动图、模型与技能。点击金额可将趋势切换到费用。
- `UsageSettingsView(center:)`、`NotificationSettingsView(center:)` 和 `SoundSettingsView(center:)` 放在外层 ScrollView 内。`UsageGlanceSettingsView(center:)` 放在显示设置菜单栏开关下。
- `setActiveAgent(_:account:)`、`cycleProvider()`、`preferredReading`、`preferences`、`refresh()` 用于同步顶部条及菜单栏。`onSettings` 与 `onDisplaySettings` 打开用量和显示设置。
- 会话状态变化时调用 `notify(_:muted:)`。`shouldPresent(_:muted:)` 判断是否自动展开。已处理的手机提醒调用 `withdraw(_:)`。宿主控制再次提醒及面板停留状态。单独的远程额度调用 `ingestUsage(_:)`，读数保存在 `metadata["usageJSON"]` 中，账号取 `account` 或 `remote`。`onAlert` 接收额度和重置卡提醒，`postSystemBanner(id:title:message:)` 仅用于用户已授权的应用状态横幅。

在「设置 → 通用 → 自动提醒停留时长」选择「手动收起」后，完成提醒不会自行超时。重启后保留这个选择。鼠标移开仍会保留该提醒，点击面板外是否收起由下方独立开关决定。

用量、恢复、重置卡到账与到期提醒会显示在刘海两侧。点提醒打开用量，点右侧关闭。若正在审阅请求、编辑或使用面板，短时保留提醒，超过 90 秒或已过期则丢弃。静默场景或锁屏时也会清除等待的提醒。可在「设置 → 本机状态」用示例预览，不会兑换重置卡。

「隐藏账号邮箱」会用本次运行期间稳定的编号代替邮箱。Codex 积分可选估算美元，仅影响界面显示，余额、提醒阈值和判断仍用积分。换算与用量估价均不能替代供应商账单。刷新失败时会标出上次有效读数。

## 配额卡操作

面板隐藏右侧滚动条，仍可使用滚轮或触控板上下滚动。每个供应商共用一张卡。点卡片右上角刷新该卡所有可见账号，悬停某个账号可单独刷新。点邮箱可切换顶栏账号。Claude 曾报告过 5 小时窗口或明确标识为 Pro、Max 时，过期后用「暂无新读数」保留该行，不将旧数据或未知额度当作 0%。Codex 可通过 Orca 的本机账号清单匹配托管或系统登录，向匹配的 Codex 实例只读查询，并再次核对身份。没有匹配时重新检查本机数据。Antigravity 可通过已登录的 CLI 刷新。Claude 和 Cursor 本地读数取决于各自的缓存更新时间。没有新读数时保留原来的采样时间。面板顶部的刷新仍用于刷新所有来源。

配额页按需在后台匹配账号。Claude 使用本地登录资料和组织标识，Cursor 默认来源使用本机保存的登录邮箱，悬停可见缓存提示。工具无法提供对应账号、多个账号冲突或身份有变化时回退到原标识或来源名。新匹配的邮箱仅在内存中用于显示，不写入配额账本。打开「隐藏账号邮箱」会清除该显示映射。

## 配额来源与时效

“所有账号”优先展示当前固定账号所在的供应商，同一供应商的其他账号按行列在这张卡内。5 小时或每周窗口超过重置时间后移除。旧 Codex 记录如果没有活动窗口、有效重置卡或明确有效期，且只剩 24 小时以前的零积分，就不再占用配额卡。历史消耗仍可查看。

- Island 只读取本机 Orca 的 `orca-usage-readings.json` 里可识别的 Antigravity 与 Cursor 配额序列，以及 Claude Desktop 的 `plan-usage-history.json`。使用每个窗口的采样时刻，不用整个文件的修改时间。不同的来源账号分别处理。关闭相应供应商的开关后不展示这些读数。
- Claude Desktop 历史没有给出实际重置时间时，只标示上次读数。5 小时和 7 天样本分别限制展示时长，已知的实际重置时间优先。不要据过往记录推断当前剩余量。
- 点配额页刷新时，若已安装并登录 [Antigravity CLI](https://antigravity.google/docs/cli/commands/usage/)，Island 可通过 `agy usage --json` 获取可用模型组。未额外配置自动来源时，只在手动刷新时调用。Antigravity 内 Claude 与 GPT 的共享限额属于该服务，与独立 Claude 账号分开。
- “仅本地消耗”表示有 token 记录，但缺少对应服务商的剩余额度。DeepSeek 官方余额需要单独接入，可在「用量设置 → 添加来源」安全输入。不会自动读取 DSH 密钥。

## 本机用量

解析 Codex 和 Orca 各账号的会话与归档、Claude Code、DSH、Gemini、Pi、Oh My Pi，以及 Hermes 和 OpenCode 的本地数据库。扫描器按文件身份、大小、修改时间和读取位置更新，归档和共享目录去重。压缩历史使用已安装的 zstd，缺少工具或文件暂不可读时提示跳过。SQL 使用只读连接，数据库结构不兼容时保留上次成功数据。

本地索引只保存聚合与游标，不保存提示词、命令、模型回复和原始会话路径。账号按会话标识生成本机短标签，支持备注。Codex 详细记录优先，兼容旧的累计读数，缓存和推理 token 不重复计费。Claude 同一响应的流式分片按最后用量合并。

本地费用采用日志给出的估算或已知模型的标准 API 标价，缺价会显示部分成本或不可用。模型别名、加速档、套餐、地区、工具费用、缓存保留策略和渠道折扣都可能导致差异。统计不能用来核对账单。规则参见 [OpenAI 定价](https://developers.openai.com/api/docs/pricing/) 和 [Claude 定价](https://platform.claude.com/docs/en/about-claude/pricing)。

Codex 直接从会话日志读取配额。用户可单独开启 [Codex app-server](https://developers.openai.com/codex/app-server/) 查询当前 CLI 账号的读数及重置卡。手动兑换需要确认，自动使用默认关闭，开启时确认账号并绑定指纹。兑换前会再次查询并校验账号、具体卡片和窗口，使用同一张卡时复用幂等键。无法核验的卡片只展示读数。Claude 用户可选择安装 [状态栏桥接](https://code.claude.com/docs/en/statusline)，接收五小时、每周和网关额度，保留既有状态栏逻辑。若用户手动更改配置，移除操作会停止以保护现有内容。

## 脚本和服务连接

在用量设置添加来源，可选脚本、New API 中转站、[DeepSeek 余额](https://api-docs.deepseek.com/api/get-user-balance/) 或 [Devin 企业 ACU](https://docs.devin.ai/api-reference/v3/consumption/organizations-consumption-daily)。服务密钥由用户主动填写并保存在本应用的钥匙串项内。Devin 只会在能核实当前账期、独立组织预算和组织消耗时显示限额。

另外可按需添加 MiniMax 国际和国内的 M Plan / Token Plan、智谱和 Z.ai Coding Plan、Cursor 或 Grok Build 的团队账期、xAI 团队预付 API 余额、Kimi Code 本机 Web 服务以及已登录的 Antigravity CLI。具体权限、区域和验证范围见[额外服务商接入](AdditionalProviders.md)。这些连接仅由用户主动添加。测试使用模拟数据，未登录真实账户查询额度。

脚本推送遵循公开读数格式。在设置页复制命令可获得实际助手路径和来源 ID。以下只做校验，无需注册或启动桌面应用。

```sh
printf '%s\n' '{"account":"demo","windows":[{"label":"5h","used_percent":41}],"balances":[{"value":"18.50","currency":"USD"}],"ttl_seconds":900}' |
  island usage push --source custom.demo --validate
```

实际推送需要正在运行的 Island、已注册且启用的脚本来源。应用只接收读数，不代为运行脚本。每次推送一个完整 UTF-8 JSON 对象，最大 16 KiB，最多 8 个窗口和 4 个余额。默认有效 1800 秒，可设 300 至 86400 秒。错误报告保留上次成功读数及其原本的有效期。New API 使用每美元 500000 单位的换算。刷新间隔留空时默认 5 分钟，0 表示仅手动。

## 通知与声音

用量按账号及窗口记录预警线，预警和用尽提醒在同一周期内去重。余额跌破阈值提醒一次，恢复后重新启用。支持恢复、新重置卡和按提前小时数的到期提醒。设备离开时暂缓本机提醒，历史启动数据不会触发旧的会话通知。

手机使用用户主动连接的 Bark 服务器。默认关闭，启用后默认仅离开电脑时通知。默认只提供 Agent、项目和事件类型。打开对话预览后允许有限的清洗片段，用户应自行判断内容是否适合外发。支持 HTTPS、自托管、Basic 认证及 [Bark 推送加密](https://github.com/Finb/Bark/blob/master/docs/encryption.md)。AES-256-GCM 使用 CryptoKit，每次发送生成独立的 IV。设备密钥等投递元数据仍会被服务器看到。

声音来自独立生成的 8-bit 提示音、Apple 系统音效、用户导入的本地文件和 [CESP 声音包](https://github.com/PeonPing/openpeon)。录入文件夹和 ZIP 时仅提取清单列出的音频，并检查路径、数据量及声明的校验值。用户主动打开浏览器后加载 [PeonPing 元数据](https://github.com/PeonPing/registry)。仅提供许可和校验信息符合条件的音效包直接安装，其他条目可查看来源。静音时段支持跨午夜。

## 验收边界

`swift test --filter IslandUsageTests` 可运行隔离测试。覆盖脚本合法与异常输入、应用锁、TTL、重载、窗口去重、账号切换、累积与分片、zstd、SQLite、Claude 桥接安装移除、Codex 模拟进程和重置条件、Bark 本地加解密、静音时段以及声音包导入。测试不访问真实凭据，不向手机推送，不消耗实际重置卡，不改用户 CLI 配置。

- 仅通过有可靠来源的本地数据或显式连接获取额度。不会抓取其他应用的登录令牌。额外来源需要用户配置，个人 Cursor、Grok 订阅不支持非公开限额查询。没有接入外部重置公告、Claude 自动兑换和真实计费后台。
- 共享静音依据 macOS 可观察的镜像和窗口共享状态，第三方录屏工具不一定可检测。专注模式需系统授权，系统拒绝时会提示。
- 系统权限、真实服务商、手机和各个声音包的兼容性需要在对应设备授权后验证。不同服务器、CLI 版本和编解码器可能影响可用性。


## 多语言验收

`IslandCore/IslandText.swift` 保留原有简体中文、繁体中文和英文处理，`Translations.swift` 提供日语、韩语、法语、巴西葡萄牙语、俄语、德语、希伯来语、拉丁美洲西班牙语。动态文本检查中英文是否表达同一组变量，再按目标语言顺序插入原值。未支持的语言、找不到译文或无法核对变量时回退英文。

- 运行 `swift test --filter IslandLocalizationTests` 检查区域语言选择、简繁中文和英文回退，以及包含引号、百分号、反斜杠、花括号和多语种字符的动态名称。
- 本轮最后一次扫描纳入 macOS 和 iPhone 端可静态提取的 1,452 个双语调用点，共 1,195 种不同英文键，包含 46 种动态模板。八语共 11,616 次运行时查找，未发现缺项或占位符丢失。用量设置中由字符串拼接产生的四种开关组合另行覆盖。用量、通知、声音及本地化模块在独立 SwiftPM 测试包下通过 38 个用例。
- 这是代码调用点和变量校验。未逐句进行母语审校，也未穷尽所有设备尺寸、系统控件、希伯来语布局和动态长文本。未经翻译函数的硬编码内容、第三方名称、工具输出、用户消息与原始命令不计入覆盖率。部分日期、时间及数字使用系统区域格式，可能与单独选择的界面语言不同。所有新增译文均独立编写。

## 配额颜色

每个账号的每个限额窗口独立计算。绿色表示当前余量充足，黄色表示余量不超过 25% 或按近期速度预计在重置前消耗至少八成剩余额度，红色表示余量不超过 5% 或预计提前用完。预计提前用完时，配额面板会显示三角提示。悬停可以查看判断依据。切换「已用」与「剩余」只改变数值方向。

推算使用最近一小时内、同一窗口和重置周期的实际采样，首尾至少相隔一分钟。样本只在内存中保留。余量回升、更换账号或周期切换会重新积累样本。缺少重置时间、刷新失败、最新样本超过 30 分钟或没有可用速度时，颜色只按剩余比例计算。近期速度会随任务变化，颜色仅作参考，不影响原有提醒阈值和重置卡设置。
