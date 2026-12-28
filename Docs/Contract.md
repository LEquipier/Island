# 内部事件模型

`IslandCore/Events.swift` 定义 Swift 数据类型。外部工具宜使用 CLI 的 JSON 输入，参见[接入与回滚](Integrations.md)。Unix socket 的内部消息格式随本项目版本演进。

- 一个会话使用小写的工具 ID 与源会话 ID 组成唯一键。SSH 另外加入主机 UUID。CLI 和桌面端在能验证为同一条会话时合并。
- 增量事件携带当前阶段、时间、提示词、工具、命令和附加信息。工作与完成事件更新底层状态，可交互请求独立排队。子任务默认在父卡片下折叠，待处理请求可以单独出现。
- 同一条连接只允许处理自己的请求。回复依赖会话、请求 ID 和一次性回调。提问以问题 ID 为键传递选项文字数组。终止、取消、过滤、换回合、隐藏以及超时会清理相应等待状态。客户端收到空响应后继续其默认流程。
- 只读日志和缺少上下文的事件没有审批回调。自定义 Agent 通过命令行上报状态，不能通过同一入口批准其他会话。
- 会话卡片和历史留在内存。启动后从允许的本地来源恢复。持久偏好保存置顶、重命名、未读与归档记录。用量索引和安装回滚记录分别存储，见对应模块说明。

## 关键字段

| 用途 | 附加信息 |
|---|---|
| 来源 | `source`、`initial`、`remoteID`、`parentID`、`turnID` |
| 定位 | `hostBundleID`、`tty`、`pid`、`tmuxPane`、`itermSessionID`、`ext.*` |
| 卡片 | `project`、`branch`、`effort`、`contextPercent`、`files`、`tasks`、`diff`、`plan`、`goal` |
| 交互 | `requestID`、`resolvedRequestID`、`jumpOnly`、`allowSession` |
| 用量 | `account`、`usageJSON`、`inputTokens`、`outputTokens`、`outputSpeed` |

`ISLAND_HOME` 为测试或并行开发指定独立数据位置。命令行工具在非默认位置下默认使用内部的 `config-home` 作为配置根，不向真实 home 写 Hook。
