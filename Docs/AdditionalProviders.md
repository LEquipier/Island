# 额外服务商接入

在「设置 → 用量 → 来源 → 添加来源」选择一种类型。点击「添加并查询」后，Island 才会按该类型访问固定接口或运行只读 CLI 命令。可以为同一种类型添加多份来源，再通过「Agent 绑定」指定跟随哪个来源。

新配置默认显示剩余额度，已有的显示偏好保持不变。需要密钥时，由用户主动填写或选择导入，保存后存入 Island 自己的本机钥匙串项。网络请求禁用重定向、Cookie 和凭据缓存，国内外接口之间不会自动切换。

添加 DeepSeek 余额时，可以手动填密钥，也可以选择自己的 [DSH 目录](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/credentials/credentials-local/README.md)并点击「导入密钥」。仅读取指定目录的 `.credentials.yaml` 中对应的 API Key，必要时查看 `.env` 的同名字段。保存后不保留目录访问。相同的密钥只添加一次。使用备注区分多个来源，不要把密钥写在备注中。点击「添加并查询」后才会使用[官方余额接口](https://api-docs.deepseek.com/api/get-user-balance/)。

## 支持的读数

| 来源 | 用户提供 | 显示范围 |
|---|---|---|
| [MiniMax 国际](https://platform.minimax.io/docs/m-plan/usage-rules) | M Plan 或 Token Plan 订阅 Key | 实际存在的 5 小时和每周窗口、重置时间 |
| [MiniMax 国内](https://platform.minimax.cn/docs/m-plan/usage-rules) | 国内站订阅 Key | 同上，使用国内 API 域名 |
| [智谱 GLM Coding Plan](https://github.com/zai-org/ZCode/blob/main/docs/bigmodel-coding-plan-usage-quota.md) | 智谱编程套餐密钥 | 5 小时、周、MCP 月度额度和可用的重置时间 |
| [Z.ai Coding Plan](https://github.com/zai-org/ZCode/blob/main/docs/coding-plan-quota-remaining-api.md) | 国际编程套餐密钥 | 按接口实际返回的窗口和套餐等级显示 |
| [Kimi Code 本机服务](https://www.kimi.com/code/docs/en/kimi-code-cli/reference/kimi-command) | 用户自己启动的 Kimi Web 服务地址和本次运行的短期令牌 | 5 小时、可选周限额、月总额度、编程月额度，以及额外消费余额和月上限 |
| [Antigravity CLI](https://antigravity.google/docs/cli/commands/usage/) | 已安装、已登录且支持独立用量命令的 agy | 按模型组显示剩余比例、数量及重置时间 |
| [Cursor / Grok Build 团队](https://docs.grok.com/build/agents-window/account/teams/admin-api) | 有权限的团队管理密钥与完整成员邮箱 | 选定成员在当前账期的套餐内用量、Auto/API 额度和按需消费上限。响应中的产品范围由官方团队统计决定 |
| [Grok · xAI API 余额](https://docs.grok.com/developers/rest-api-reference/management/billing) | 有账单读取权限的 xAI 管理密钥与团队 ID | 团队 API 预付余额，美元计价 |

Cursor 团队、Grok Build 团队和 xAI API 的计费数据不能用来推断个人订阅额度。个人限额请以服务商客户端或控制台为准。没有已验证的非交互式读取方式时，也可绑定自定义脚本主动推送自有数据。

## 连接细节

**Kimi Code** 使用官方本机服务。在可信任的本机终端运行 `kimi web --json`，将这一行输出中的 `origin` 和 `token` 分别填入来源编辑器，终端保持运行。只接受 `http://127.0.0.1:<端口>`，并对该主机禁用 HTTP、HTTPS、SOCKS 和自动代理。令牌可以访问整个本机服务，请勿将它发给他人。服务重启后需要用新的令牌更新来源。Island 只请求 [Kimi 发布的 OpenAPI](https://github.com/MoonshotAI/kimi-code/blob/main/packages/kap-server/schema/openapi.json) 中的 `GET /api/v1/oauth/usage`，按其 [官方测试](https://github.com/MoonshotAI/kimi-code/blob/main/packages/kap-server/test/oauthUsage.test.ts) 的响应结构处理。不会自动启动服务、读取其凭据文件、执行模型回合、兑换或查询重置卡。

**Antigravity CLI** 使用固定参数 `agy usage --json`。它通过 CLI 自己的登录状态查询，Island 不请求用户的 Google 登录凭据。Gemini API Key 模式或未提供账号额度的版本可能返回不可用。解析命令结果中的分组和额度桶，按[官方状态栏字段](https://antigravity.google/docs/cli/statusline/)处理剩余比例、剩余数量和重置时间。CLI 输出结构有版本差异，无法识别时会保留上次仍有效的读数。

**MiniMax** 两地分别向 `api.minimax.io` 和 `api.minimax.cn` 上的 `GET /backend/account/token_plan/remains_percent` 发送订阅 Key。只处理通用池，忽略无限制的窗口。服务端毫秒时间戳优先，缺少绝对时间时使用接口提供的剩余毫秒数。普通按量付费密钥与订阅 Key 用途不同。

**智谱和 Z.ai** 分别向 `open.bigmodel.cn` 和 `api.z.ai` 上的 `GET /api/monitor/usage/quota/limit` 发送请求。域名与鉴权方式依据 [GLM 官方用量插件](https://github.com/zai-org/zai-coding-plugins/blob/main/plugins/glm-plan-usage/skills/usage-query-skill/scripts/query-usage.mjs)。使用完整 API Key 作为 Authorization，按类型、单位及窗口长度识别额度。缺失或未知窗口不显示。

**Cursor / Grok Build 团队** 使用 `POST https://api.cursor.com/teams/spend` 的当前账期查询。按完整邮箱搜索，只接受唯一的精确匹配。查询不会修改预算。按需消费金额从美分换算，按成员生效的美元限额计算占比。没有有效限额时不会从消费额虚构百分比。

**xAI** 使用 `GET /v1/billing/teams/{team_id}/prepaid/balance`。按官方充值示例的负数贷记格式处理 `total.val`，用负号反转后除以 100 得到预付美元余额。遇到无法解释的正数借记会报告读数异常。不会逐笔累计交易、执行充值或改动支出上限。

## 刷新、停用与验证

刷新间隔留空使用 5 分钟，填 0 为手动。Kimi 和 Antigravity 新连接预填 0。点击添加、保存或主动刷新会查询一次。关闭来源可停止后续刷新，移除时清理本应用保存的密钥和绑定。接口错误时保留上次成功的未失效快照，各窗口在重置时独立隐藏。自动刷新连续缺失时，快照有效期为 3 个刷新周期，至少 15 分钟，手动刷新来源的快照上限为 24 小时。

~~~sh
swift test --filter AdditionalProvidersTests
~~~

测试使用合成 JSON、带固定返回值的传输函数，以及临时目录中的模拟 CLI。它们验证两地路由和鉴权、无效输入、过期处理、成员筛选、金额单位、用户偏好迁移和来源停用。没有执行真实额度查询、访问真实凭据、消耗额度或使用重置卡。真实账号权限和各服务商当前返回的数据仍需在用户主动连接后确认。
