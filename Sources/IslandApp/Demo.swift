import Foundation
import IslandCore

enum DemoScene: String, CaseIterable, Identifiable {
    case overview, team, approval, queue, question, plan, completion, switcher, empty, compact, usage, failed, multi,
        tasks, quotaWarning, cardArrival, cardExpiry
    var id: Self { self }
    var label: String {
        switch self {
        case .queue: return tr("批量审批", "Review queue")
        case .team: return tr("子 Agent", "Subagents")
        case .overview: return tr("运行中", "Working")
        case .approval: return tr("审批", "Approve")
        case .question: return tr("提问", "Question")
        case .plan: return tr("计划", "Plan")
        case .completion: return tr("完成", "Done")
        case .switcher: return tr("切换器", "Switcher")
        case .empty: return tr("等待", "Waiting")
        case .compact: return tr("收起", "Collapsed")
        case .usage: return tr("用量", "Usage")
        case .failed: return tr("警告", "Warning")
        case .multi: return tr("多选", "Multiple")
        case .tasks: return tr("任务清单", "Tasks")
        case .quotaWarning: return tr("用量预警", "Usage warning")
        case .cardArrival: return tr("重置卡到账", "Reset card received")
        case .cardExpiry: return tr("重置卡即将过期", "Reset card expiring")
        }
    }
    @MainActor func seed(_ model: IslandModel, localized: Bool = true) {
        func l(_ zh: String, _ en: String) -> String { localized ? tr(zh, en) : en }
        model.pendingReplay = nil
        model.demoScene = self
        if !model.settings.enabled { model.settings.enabled = true }
        if !model.settings.showIsland { model.settings.showIsland = true }
        model.coordinator.reset()
        model.collapse()
        model.headerHasUsage = true
        model.now = Date()
        let now = model.now
        if self == .empty {
            model.expand()
            return
        }
        if self == .quotaWarning {
            model.showGlance(.init(kind: .warning, provider: "Codex", window: "5h", value: 85))
            return
        }
        if self == .cardArrival {
            model.showGlance(
                .init(kind: .cardsAdded, provider: "Codex", cardCount: 1, message: l("可用 2 张", "2 available")))
            return
        }
        if self == .cardExpiry {
            model.showGlance(
                .init(
                    kind: .cardsExpiring, provider: "Codex", cardCount: 2,
                    date: now.addingTimeInterval(5 * 3600 + 38 * 60 + 30)))
            return
        }
        let option = IslandQuestion(
            id: "theme", header: l("主题", "Theme"), question: l("默认使用哪个主题？", "Which theme should be the default?"),
            options: [
                IslandOption(l("跟随系统", "System"), description: l("跟随 macOS 设置", "Follow macOS")),
                IslandOption(l("深色", "Dark"), description: l("始终使用深色", "Always dark")),
                IslandOption(l("浅色", "Light"), description: l("始终使用浅色", "Always light")),
            ])
        let multi = IslandQuestion(
            id: "views", header: l("范围", "Scope"), question: l("在哪些页面上生效？", "Which views should use the new theme?"),
            options: [.init(l("总览", "Overview")), .init(l("偏好设置", "Settings")), .init(l("访客页面", "Guest view"))],
            multiSelect: true)
        var event = IslandEvent(
            agent: "claude", sessionID: "theme", phase: .working, timestamp: now.addingTimeInterval(-50),
            cwd: "/Projects/dashboard", title: l("为仪表盘添加深色模式", "Add dark mode to the dashboard"),
            prompt: l("给仪表盘加一个深色模式", "Add dark mode to the dashboard"), tool: "Edit", command: "src/styles/theme.css",
            model: "Opus 5.5", metadata: ["host": "Terminal", "branch": "main", "effort": "high", "demo": "1"])
        let answer: IslandResponder = { _ in }
        if self != .team { model.receive(event) }
        switch self {
        case .overview, .switcher, .tasks, .compact:
            var a = event
            a.timestamp = now.addingTimeInterval(-46)
            a.phase = .completed
            a.message = l("深色模式已上线。", "Dark mode is live…")
            model.receive(a)
            if self != .overview { model.mutateBoard { $0.read(a.key) } }
            var b = IslandEvent(
                agent: "codex", sessionID: "webhook", phase: .working, timestamp: now.addingTimeInterval(-100),
                cwd: "/Projects/pricing-api", title: l("改进 Webhook 重试逻辑", "Tighten the webhook retries"),
                prompt: l("优化 Webhook 重试逻辑", "Tighten the webhook retries"), tool: "Edit",
                command: "src/webhooks/retry.ts", model: "GPT-5.5",
                metadata: ["host": "Orca", "branch": "feat/retry", "demo": "1"])
            model.receive(b)
            b.timestamp = now.addingTimeInterval(-7)
            model.receive(b)
            var c = IslandEvent(
                agent: "claude", sessionID: "images", phase: .working, timestamp: now.addingTimeInterval(-85),
                cwd: "/Projects/storefront", title: l("加速图片处理", "Speed up the image pipeline"),
                prompt: l("优化图片处理速度", "Speed up the image pipeline"), tool: "Read", command: "workers/images.ts",
                model: "Opus 5.5", metadata: ["host": "Terminal", "demo": "1"])
            model.receive(c)
            c.timestamp = now
            if self == .overview {
                c.phase = .approval
                c.tool = "Edit"
                c.metadata["allowSession"] = "true"
                c.metadata["diff"] = "-quality: 100,\n+quality: 82, format: \"avif\","
                model.receive(c, reply: answer)
            } else if self == .tasks {
                let tasks = [
                    ["title": l("找出加载缓慢的资源", "Find slow assets"), "status": "completed"],
                    ["title": l("更新图片编码器", "Update codec"), "status": "in_progress"],
                    ["title": l("运行快照测试", "Run snapshots"), "status": "pending"],
                ]
                if let data = try? JSONEncoder().encode(tasks) {
                    c.metadata["tasks"] = String(decoding: data, as: UTF8.self)
                }
                c.metadata["contextPercent"] = "48"
                c.metadata["goal"] = l("让首页图片在 1 秒内加载完成", "Load above-the-fold images in under a second")
                c.metadata["goalStatus"] = "active"
                c.metadata["goalTokenBudget"] = "80000"
                c.metadata["goalTokensUsed"] = "26400"
                c.metadata["goalBudgetPercent"] = "33"
                c.metadata["goalElapsed"] = "85"
                model.receive(c)
            } else {
                model.receive(c)
            }
            model.select(c.key)
        case .team:
            event.timestamp = now
            event.title = l("优化仪表盘加载速度", "Improve dashboard load time")
            event.prompt = l("同时检查图片、缓存和长列表渲染", "Review images, cache and list rendering in parallel")
            event.agent = "codex"
            event.metadata["host"] = "Orca"
            event.command = "src/dashboard"
            event.tool = "exec"
            model.receive(event)
            for (i, role) in ["Assets", "Cache", "Rendering"].enumerated() {
                let message = [
                    l("将图标压缩到合适的尺寸", "Resize icons for each display"),
                    l("分析离线缓存的命中率", "Measure the offline cache hit rate"),
                    l("检查长列表复用", "Verify row reuse in long lists"),
                ][i]
                let child = IslandEvent(
                    agent: "codex", sessionID: "worker-\(i)", phase: .working,
                    timestamp: now.addingTimeInterval(Double(-580 + i * 12)), message: message,
                    metadata: ["parentID": event.sessionID, "agentNickname": role])
                model.receive(child)
            }
        case .queue:
            for command in ["swift build", "swift test --filter Theme", "git diff --stat"] {
                event.timestamp = now
                event.phase = .approval
                event.tool = "Bash"
                event.command = command
                model.receive(event, reply: answer)
            }
        case .approval:
            event.phase = .approval
            event.timestamp = now
            event.metadata["diff"] = "-  --bg: #fff;\n+  --bg: light-dark(#fff, #151518);"
            event.metadata["allowSession"] = "true"
            model.receive(event, reply: answer)
        case .question, .multi:
            event.timestamp = now
            event.phase = .question
            event.questions = self == .multi ? [multi, option] : [option]
            model.receive(event, reply: answer)
        case .plan:
            event.timestamp = now
            event.phase = .plan
            event.tool = "ExitPlanMode"
            event.metadata["plan"] = l(
                """
                ## 主题切换
                在入口页面读取 **系统外观**，为每位用户保留选择。
                1. 将页面配色迁移到 CSS 变量。
                2. 添加主题切换按钮和键盘提示。
                3. 在明暗两种模式下运行快照测试。
                \u{60}\u{60}\u{60}css
                :root { color-scheme: light dark; }
                \u{60}\u{60}\u{60}
                """,
                """
                ## Theme switching
                Follow the **system appearance** and remember user overrides.
                1. Move colors to CSS variables.
                2. Add a theme selector and keyboard hints.
                3. Run snapshots in light and dark mode.
                \u{60}\u{60}\u{60}css
                :root { color-scheme: light dark; }
                \u{60}\u{60}\u{60}
                """)
            model.receive(event, reply: answer)
        case .completion, .failed:
            event.phase = self == .completion ? .completed : .failed
            event.metadata["turnStartedAt"] = String(event.timestamp.timeIntervalSince1970)
            event.timestamp = now
            event.message =
                self == .completion
                ? l(
                    "深色模式已上线。\n\n- 颜色已迁移到 CSS 变量\n- 支持自动跟随系统外观\n- 3 个组件已更新，测试全部通过",
                    "Dark mode is live.\n\n- Theme tokens moved to CSS variables\n- \u{60}prefers-color-scheme\u{60} respected\n- 3 components updated, tests green"
                ) : l("当前端口正在使用，请检查本地服务。", "Local port already in use. Check your development server.")
            model.receive(event)
            model.expandedDetail = event.key
        default: break
        }
        if self == .compact {
            model.collapse()
        } else if self == .usage {
            model.expand(.usage)
        } else if self == .switcher {
            model.expand(.switcher)
        } else if self == .completion || self == .failed {
            model.expand(.completion)
        } else {
            model.expand(.sessions)
        }
    }
}

extension IslandModel {
    func configureDemo(from source: IslandModel) {
        guard snapshot, self !== source else { return }
        var copy = source.settings
        copy.enabled = true
        copy.showIsland = true
        copy.width = min(684, copy.width)
        copy.height = min(490, copy.height)
        copy.recordingKey = nil
        settings = copy
        compactHasUsage = source.displayUsage.showCollapsed
        let physical = source.geometry
        geometry = .init(
            screenWidth: 720, screenHeight: 570,
            physicalWidth: physical.cutoutWidth,
            physicalHeight: physical.isNotched ? max(1, physical.height - 1) : 0,
            desiredWidth: copy.width, desiredHeight: copy.height, customWidth: copy.customNotchWidth,
            customHeight: copy.customNotchHeight, compact: copy.compact, showUsage: compactHasUsage)
    }

    /// Replay the two ends on distinct presentation frames. A second choice
    /// invalidates this replay even if the original transition finishes late.
    func replayDemo(reduceMotion: Bool) {
        guard snapshot, let scene = demoScene else { return }
        pendingReplay = nil
        guard allowsMotion && !reduceMotion, mode.expanded == (scene != .compact) else {
            scene.seed(self)
            return
        }
        if mode.expanded { collapse() } else { expand() }
        let generation = motionID
        pendingReplay = (scene, generation)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            self?.completeReplay(generation: generation)
        }
    }
    func finishSurfaceMotion(expanded: Bool, generation: UInt64) {
        guard generation == motionID, expanded == mode.expanded else { return }
        motionFinished?(expanded, generation)
        completeReplay(generation: generation)
    }
    private func completeReplay(generation: UInt64) {
        guard snapshot, let replay = pendingReplay, replay.generation == generation else { return }
        pendingReplay = nil
        guard replay.scene == demoScene, motionID == generation else { return }
        replay.scene.seed(self)
    }
}
