import Foundation
import IslandCore

/// Explicitly labeled local demonstration. No connection, request or real project file is used.
enum PhoneSamples {
    static let fileText = """
    struct Favorite: Identifiable {
        let id: UUID
        let addedAt: Date
    }

    extension Array where Element == Favorite {
        var newestFirst: [Element] {
            sorted { $0.addedAt > $1.addedAt }
        }
    }
    """

    static var board: PhoneSnapshot {
        func item(_ phase: IslandPhase, _ agent: String, _ name: String, _ project: String, _ title: String, age: Int) -> PhoneSession {
            var value = PhoneSession(id:UUID(),agent:agent,agentName:name,project:project,title:title,phase:phase,
                                     updated:Date().addingTimeInterval(-Double(age)),pinned:false,unread:phase == .completed)
            value.permit = UUID()
            value.deadline = .distantFuture
            value.canReply = phase.interactive
            return value
        }
        var codex = item(.approval,"codex","Codex","Tide",words("修复收藏列表的排序","Fix favorites ordering"),age:18)
        codex.prompt = words("把最新收藏放在最前面，再补一个回归测试。", "Show the most recent favorites first and add a regression test.")
        codex.message = words("已更新排序逻辑，需要运行收藏列表的单元测试。", "The ordering change is ready. Run the favorites unit tests?")
        codex.tool = "Bash"
        codex.command = "swift test --filter FavoritesTests"
        codex.diff = """
        @@ FavoritesStore.swift
        - order = .oldestFirst
        + order = .newestFirst
        """
        codex.model = "GPT-5.4"
        codex.contextPercent = 42
        codex.documents = [.init(id:UUID(),name:"FavoritesStore.swift",kind:.text,size:fileText.utf8.count)]
        var claude = item(.question,"claude","Claude","Atlas",words("地图离线缓存策略","Offline map cache"),age:53)
        claude.prompt = words("给地图增加离线模式，网络不可用时也能查看最近的路线。","Add an offline map mode for recently viewed routes.")
        claude.model = "Sonnet"
        claude.contextPercent = 26
        claude.questions = [.init(id:"cache",header:words("缓存策略","Caching"),question:words("离线地图最多保留多久？","How long should offline maps be kept?"),options:[
            .init(words("7 天","7 days"),description:words("适合短途旅行，占用空间较少。","A smaller cache for short trips.")),
            .init(words("30 天","30 days"),description:words("覆盖更长的行程。","Keep maps across longer trips.")),
            .init(words("直到手动清理","Until manually cleared"))
        ])]
        var gemini = item(.working,"gemini","Gemini","Lumen",words("迁移图片加载模块","Migrate the image loader"),age:90)
        gemini.model = "Gemini Pro"
        gemini.tool = "Edit"
        gemini.message = words("正在更新 ImageCache.swift","Updating ImageCache.swift")
        gemini.contextPercent = 57
        gemini.tasks = [.init(title:words("检查现有缓存策略","Review the cache"),status:"completed"),
                        .init(title:words("替换图片加载器","Replace the image loader"),status:"in_progress"),
                        .init(title:words("验证离线回退","Test offline fallback"),status:"pending")]
        var complete = item(.completed,"codex","Codex","Tide",words("同步搜索历史","Sync search history"),age:315)
        complete.model = "GPT-5.4"
        complete.message = words("同步已完成。新增 4 个测试，全部通过。","Sync is complete. All four new tests passed.")
        complete.canFollowUp = true
        complete.prompt = words("同步最近的搜索记录。","Sync recent search history.")
        var plan = item(.plan,"claude","Claude","Orbit",words("重构登录流程","Refactor sign-in"),age:164)
        plan.plan = words("""
        ## 目标
        让用户可以安全地切换登录账号。

        ## 实施步骤
        1. 独立管理每个账号的状态。
        2. 切换时清除当前页面缓存。
        3. 添加退出和重连的回归测试。

        ## 验收
        两个账号分别登录后，互相看不到对方的历史。
        ""","""
        ## Goal
        Keep accounts isolated when switching profiles.

        ## Steps
        1. Give each account separate state.
        2. Clear screen caches when switching.
        3. Test sign out and reconnect.

        ## Acceptance
        Each profile displays only its own history.
        """)
        plan.message = words("已整理账号隔离、缓存清理和回归测试计划。","Review the isolation, cache and regression test plan.")
        plan.model = "Opus"
        let list = [codex,claude,plan,gemini,complete]
        return .init(deviceName:"MacBook Pro",detailsEnabled:true,filesEnabled:true,sessions:list,totalCount:list.count)
    }
}
