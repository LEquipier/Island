import SwiftUI
import AppKit
import IslandCore

// Only account, period, local day and ledger changes require a new aggregation.
// Run it on the cooperative executor, away from SwiftUI layout and hover events.
private struct DashboardRequest: Equatable, Sendable {
    let revision: UInt64
    let period: UsagePeriod
    let scope: String
    let day: Date
    let calendar: Calendar

    func makeReport(_ buckets: [UsageBucket]) async -> DashboardReport {
        let summary = UsageBreakdown(buckets: buckets, period: period, accountID: scope.nonempty, now: day, calendar: calendar)
        return DashboardReport(request: self, summary: summary)
    }
}

private final class DashboardReport: Sendable {
    let request: DashboardRequest
    let summary: UsageBreakdown
    let points: [(key: Date, value: UsageTotals)]
    let years: [Int]

    init(request: DashboardRequest, summary: UsageBreakdown) {
        self.request = request
        self.summary = summary
        points = summary.trend.sorted { $0.key < $1.key }
        years = Array(Set(summary.activity.keys.map { request.calendar.component(.year, from: $0) })).sorted(by: >)
    }
}

public struct UsageDashboard: View {
    @ObservedObject private var center: UsageCenter
    @State private var period: UsagePeriod = .week
    @State private var scope = ""
    @State private var costs = false
    @State private var showAllModels = false
    @State private var selectedCard: UsageReading?
    @State private var showQuota = true
    @State private var quotaOrder: [String] = []
    @State private var showActivityOnly = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var report: DashboardReport?
    @State private var day = Calendar.current.startOfDay(for: Date())

    public init(center: UsageCenter) { self.center = center }

    private var choices: [(id: String, title: String)] {
        var result: [String: String] = [:]
        if let accounts = report?.summary.accounts {
            for (id, entry) in accounts {
                let title = entry.account.isEmpty ? uText("未关联的本地记录", "Unlinked local activity")
                    : center.accountTitle(provider: entry.provider, account: entry.account)
                result[id] = UsageFormat.provider(entry.provider) + " · " + title
            }
        }
        for reading in center.dashboardReadings {
            if reading.account.isEmpty && result[reading.id] != nil { continue }
            let label = center.cardLabel(reading)
            result[reading.id] = label == reading.name ? reading.name : reading.name + " · " + label
        }
        return result.map { ($0.key, $0.value) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    public var body: some View {
        let request = DashboardRequest(revision: center.bucketRevision, period: period, scope: scope, day: day, calendar: .current)
        let scoped = center.dashboardReadings.filter { scope.isEmpty || $0.id == scope }
        VStack(spacing: 9) {
            controls
            if !center.preferences.enabled || (center.buckets.isEmpty && scoped.isEmpty) {
                empty
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 13) {
                        if !scoped.isEmpty {
                            quota(QuotaInventory.displayOrder(scoped, preferred: center.preferredReading?.id))
                        }
                        if !center.buckets.isEmpty {
                            if let report, report.request.period == period, report.request.scope == scope {
                                let breakdown = report.summary
                                if showQuota { activityOnly(breakdown) }
                                if let unlinked = breakdown.unlinkedHistory(for: scope) {
                                    Button { scope = unlinked } label: {
                                        Label(uText("查看同一服务商未关联账号的历史", "Show unlinked activity for this provider"),
                                              systemImage: "person.crop.circle.badge.questionmark")
                                    }
                                    .buttonStyle(.plain).foregroundStyle(Color.quotaBlue)
                                }
                                if scope.isEmpty || breakdown.accounts[scope] != nil { expenditure(report) }
                                if !breakdown.activity.isEmpty {
                                    UsageHeatmap(report: report).equatable()
                                }
                                models(breakdown)
                                if !breakdown.skills.isEmpty { skills(breakdown.skills) }
                                footnote
                            } else {
                                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 100)
                            }
                        }
                    }
                    .padding(.horizontal, 1)
                    .padding(.bottom, 6)
                }
                .scrollIndicators(.never, axes: .vertical)
            }
        }
        .foregroundStyle(.white)
        .font(.system(size: 11))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
        .task(id: center.cardDirectoryKey) { await center.updateCardAccounts() }
        .onChange(of: scoped.map(\.id).sorted(), initial:true) { _,_ in
            quotaOrder=QuotaInventory.displayOrder(scoped,preferred:center.preferredReading?.id).map(\.id)
        }
        .task(id: request) {
            guard !center.buckets.isEmpty else {
                report = nil
                if !scope.isEmpty && scoped.isEmpty { scope = "" }
                return
            }
            guard report?.request != request else { return }
            let updated = await request.makeReport(center.buckets)
            guard !Task.isCancelled else { return }
            report = updated
            if !scope.isEmpty, updated.summary.accounts[scope] == nil, !center.dashboardReadings.contains(where: { $0.id == scope }) {
                scope = ""
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in day = Calendar.current.startOfDay(for: Date()) }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in day = Calendar.current.startOfDay(for: Date()) }
        .onChange(of: center.readings.map(\.id)) { _, ids in
            if !scope.isEmpty, !ids.contains(scope), report?.summary.accounts[scope] == nil { scope = "" }
        }
        .onChange(of: center.preferences.enabled) { _, enabled in if !enabled { scope = "" } }
        .popover(item: $selectedCard, arrowEdge: .bottom) { reading in
            ResetCardView(reading: reading, center: center)
        }
    }

    private var controls: some View {
        let choices = self.choices
        return HStack(spacing: 9) {
            Menu {
                Button(uText("所有账号", "All accounts")) { scope = ""; center.selectProvider(nil) }
                Divider()
                ForEach(choices, id: \.id) { item in
                    Button {
                        scope = item.id
                        if center.readings.contains(where: { $0.id == item.id }) { center.selectProvider(item.id) }
                    } label: {
                        if item.id == scope { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "person.crop.circle")
                    Text(choices.first(where: { $0.id == scope })?.title ?? uText("所有账号", "All accounts"))
                        .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(.white.opacity(0.78))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 174, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 1) {
                ForEach(UsagePeriod.allCases, id: \.self) { item in
                    Button {
                        period = item
                    } label: {
                        Text(item.title).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                            .foregroundStyle(.white.opacity(item == period ? 1 : 0.54))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.white.opacity(item == period ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain)
                    .accessibilityAddTraits(item == period ? .isSelected : [])
                }
            }
            .padding(2).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7)).fixedSize()
            let refreshing = center.isRefreshing || !center.networkBusy.isEmpty || !center.refreshingCards.isEmpty
            Button { center.refresh() } label: {
                if refreshing { QuotaRefreshIndicator().frame(width: 15, height: 15) }
                else { Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium)).frame(width: 15, height: 15) }
            }
            .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).disabled(!center.preferences.enabled || refreshing)
            .help(uText("刷新用量", "Refresh usage"))
            .accessibilityLabel(uText("刷新用量", "Refresh usage"))
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            if center.isRefreshing { ProgressView().controlSize(.small) }
            else { Image(systemName: "chart.bar").font(.system(size: 25, weight: .light)).foregroundStyle(.secondary) }
            Text(center.preferences.enabled ? uText("暂无用量", "No usage yet") : uText("用量已关闭", "Usage is off"))
                .font(.system(size: 13, weight: .semibold))
            Text(!center.errorText.isEmpty ? center.errorText : uText("配额和本地消耗会显示在这里。", "Quota and local activity will appear here."))
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let open = center.onSettings { Button(uText("用量设置…", "Usage settings…"), action: open).controlSize(.small) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.vertical, 22)
    }

    private func quota(_ list: [UsageReading]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(reduceMotion ? nil : .smooth(duration:0.2)) { showQuota.toggle() } } label: {
                HStack(spacing: 6) {
                    UsageGroupTitle(title: uText("配额", "Quota"))
                    Image(systemName: showQuota ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    Spacer()
                    let providers = Set(list.map(\.provider)).count
                    if providers > 1 {
                        Text(uText("\(providers) 个来源", "\(providers) sources"))
                            .font(.system(size: 10, weight: .medium)).monospacedDigit()
                        Circle().frame(width: 2, height: 2)
                    }
                    if list.contains(where: { !$0.windows.isEmpty }) {
                        Text(center.preferences.remaining ? uText("剩余", "Remaining") : uText("已用", "Used")).font(.system(size: 10))
                    }
                }
                .foregroundStyle(.white.opacity(0.45)).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if showQuota {
                let rank=Dictionary(uniqueKeysWithValues:quotaOrder.enumerated().map { ($0.element,$0.offset) })
                let ordered = list.sorted {rank[$0.id,default:.max] < rank[$1.id,default:.max]}
                QuotaGrid {
                    ForEach(QuotaInventory.groups(ordered)) { group in
                        DashboardQuota(group: group, center: center, onCard: { selectedCard = $0 })
                    }
                }
            }
        }
    }

    /// A token count is not evidence of a subscription limit. Keep the two
    /// measurements visually separate and provide an explicit connection route.
    @ViewBuilder private func activityOnly(_ report: UsageBreakdown) -> some View {
        let providers = report.activityOnlyProviders(scope: scope, readings: center.readings,
            sources: center.preferences.sources)
        if !providers.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing:6) {
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration:0.18)) { showActivityOnly.toggle() }
                    } label: {
                        HStack(spacing:5) {
                            Image(systemName:"chevron.right").font(.system(size:8,weight:.semibold))
                                .rotationEffect(.degrees(showActivityOnly ? 90 : 0))
                            Text(uText("仅本地消耗", "Local usage only")).fontWeight(.semibold)
                            Text(providers.map { $0 == "dsh" ? "DSH" : UsageFormat.provider($0) }.joined(separator:" · "))
                                .foregroundStyle(.white.opacity(0.54)).lineLimit(1)
                        }.contentShape(Rectangle())
                    }
                    Spacer(minLength:4)
                    if let open = center.onSettings {
                        Button(uText("用量设置…", "Usage settings…"),action:open)
                            .foregroundStyle(Color.quotaBlue).fixedSize()
                    }
                }
                if showActivityOnly {
                    Text(uText("本地记录可统计消耗，剩余额度需要服务商提供。", "Local records show consumption. Remaining quota comes from the provider."))
                        .font(.system(size:10.5)).foregroundStyle(.secondary).fixedSize(horizontal:false, vertical:true)
                    ForEach(providers,id:\.self) { key in
                        HStack(spacing:6) {
                            ProviderIcon(id:key,side:12)
                            Text(UsageFormat.provider(key)).lineLimit(1)
                            Spacer()
                            let amount = report.models.filter { $0.key.provider == key }.values.reduce(0) { $0 + $1.tokens.total }
                            if amount > 0 {
                                Text(UsageFormat.short(Double(amount)) + " tokens").monospacedDigit()
                            } else {
                                Text(uText("当前时段无记录", "No activity in this period")).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .font(.system(size:11)).foregroundStyle(.white.opacity(0.78)).buttonStyle(.plain)
            .padding(.horizontal,10).padding(.vertical,8)
            .background(.white.opacity(0.044),in:RoundedRectangle(cornerRadius:9))
        }
    }

    private func expenditure(_ report: DashboardReport) -> some View {
        let total = report.summary.total
        let partial = total.hasPartialCost
        let hasCost = total.pricedTokens > 0
        let cost = hasCost ? UsageFormat.usd(total.estimatedCost) : "—"
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                UsageGroupTitle(title: uText("花费 + Token", "Spend + tokens"))
                Spacer()
                Text("\(total.sessionCount.formatted()) " + uText("个会话", "sessions") + " · \(total.messages.formatted()) " + uText("条消息", "messages"))
                    .foregroundStyle(.white.opacity(0.53)).font(.system(size: 10)).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button { costs = false } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(UsageFormat.short(Double(total.tokens.total))).font(.system(size: 21, weight: .bold, design: .rounded))
                            Text("tokens").font(.system(size: 10, weight: .medium))
                        }.foregroundStyle(costs && hasCost ? .white.opacity(0.58) : .white)
                    }.help(total.tokens.total.formatted())
                    .accessibilityAddTraits(costs && hasCost ? [] : .isSelected)
                    Text("·").foregroundStyle(.white.opacity(0.38))
                    Button { costs = true } label: {
                        Text(cost).font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(costs ? Color.quotaGreen : .white.opacity(0.7))
                    }.disabled(!hasCost)
                    .accessibilityAddTraits(costs && hasCost ? .isSelected : [])
                    if !hasCost || partial {
                        Text(partial ? uText("部分成本", "Partial") : uText("成本不可用", "Unavailable"))
                            .font(.system(size: 9)).foregroundStyle(.white.opacity(0.45))
                    }
                    Spacer(minLength: 2)
                    Text(period == .all ? uText("逐月", "Monthly") : period.title)
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.49))
                }
                .lineLimit(1).buttonStyle(.plain).monospacedDigit()
                UsageTrend(report: report, costs: costs && hasCost).equatable()
                HStack(spacing: 4) {
                    token(label: uText("输入", "Input"), value: total.tokens.input, color: .quotaBlue)
                    Spacer()
                    token(label: uText("输出", "Output"), value: total.tokens.output, color: .quotaGreen)
                    Spacer()
                    token(label: uText("缓存", "Cache"), value: total.tokens.cache, color: .purple)
                    Spacer()
                    token(label: uText("推理", "Reasoning"), value: total.tokens.reasoning, color: .quotaGold)
                }.lineLimit(1).minimumScaleFactor(0.78)
            }
            .padding(10).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func token(label: String, value: Int, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(label).foregroundStyle(.white.opacity(0.57))
            Text(UsageFormat.short(Double(value))).fontWeight(.medium).foregroundStyle(.white.opacity(0.86)).monospacedDigit()
        }
        .font(.system(size: 10.5)).help(label + "  " + value.formatted())
    }

    @ViewBuilder private func models(_ summary: UsageBreakdown) -> some View {
        let list = summary.models.filter { $0.value.tokens.total > 0 }.sorted { $0.value.tokens.total > $1.value.tokens.total }
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    UsageGroupTitle(title: uText("模型 · 按 Agent", "Models by agent"))
                    Spacer()
                    if list.count > 5 {
                        Button(showAllModels ? uText("收起", "Less") : uText("全部 \(list.count)", "All \(list.count)")) {
                            showAllModels.toggle()
                        }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(list.prefix(showAllModels ? list.count : 5)), id: \.key) { model, totals in
                    HStack(spacing: 7) {
                        ProviderIcon(id: model.provider, side: 13)
                        Text(model.name.nonempty ?? UsageFormat.provider(model.provider)).lineLimit(1)
                            .foregroundStyle(.white.opacity(0.83)).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(UsageFormat.short(Double(totals.tokens.total))).fontWeight(.medium)
                        GeometryReader { proxy in
                            let pct = Double(totals.tokens.total) / Double(max(summary.total.tokens.total, 1))
                            Capsule().fill(.white.opacity(0.08)).overlay(alignment: .leading) {
                                Capsule().fill(Color.providerTint(model.provider)).frame(width: max(2, proxy.size.width * pct))
                            }
                        }.frame(width: 74, height: 4)
                        Text(totals.pricedTokens > 0 ? UsageFormat.usd(totals.estimatedCost) : "—")
                            .frame(minWidth: 50, alignment: .trailing).foregroundStyle(.white.opacity(0.57))
                    }
                    .monospacedDigit().help(UsageFormat.provider(model.provider) + " · " + totals.tokens.total.formatted() + " tokens")
                }
            }
        }
    }

    private func skills(_ counts: [String: Int]) -> some View {
        let sorted = counts.sorted { $0.value > $1.value }
        return VStack(alignment: .leading, spacing: 7) {
            UsageGroupTitle(title: uText("技能", "Skills"))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 6)], spacing: 6) {
                ForEach(sorted, id: \.key) { name, count in
                    HStack(spacing: 5) {
                        Image(systemName: "puzzlepiece.extension").foregroundStyle(.secondary)
                        Text(name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text("\(count)").foregroundStyle(.white.opacity(0.5)).monospacedDigit()
                    }
                    .font(.system(size: 10.5)).padding(.horizontal, 8).padding(.vertical, 6)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private var footnote: some View {
        HStack(spacing: 6) {
            Text(uText("按本地 Agent 日志估算", "Estimated from local agent logs"))
            Spacer(minLength: 2)
            if center.filesPending > 0 { Text(uText("还剩 \(center.filesPending) 个文件", "\(center.filesPending) files left")) }
            if center.unreadable > 0 {
                Text(uText("跳过 \(center.unreadable) 个文件", "\(center.unreadable) skipped"))
                    .help(uText("文件暂不可读，或缺少解压 .zst 历史所需的 zstd。", "File unavailable, or zstd missing for .zst archives."))
            }
        }.font(.system(size: 10)).foregroundStyle(.white.opacity(0.37))
    }
}

private struct UsageGroupTitle: View {
    let title: String
    var body: some View {
        Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.7)
            .foregroundStyle(.white.opacity(0.68)).lineLimit(1)
    }
}

private struct DashboardQuota: View {
    let group: QuotaInventory.Group
    @ObservedObject var center: UsageCenter
    let onCard: (UsageReading) -> Void
    private var selected: UsageReading? {
        let key = center.preferredReading?.id
        return group.accounts.first { $0.id == key }
    }
    private var multiple: Bool { group.accounts.count > 1 }
    var body: some View {
        if let first = group.accounts.first {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    ProviderIcon(
                        id: group.id, symbol: center.preferences.sources.first { $0.id == group.id }?.symbol, side: 14)
                    Button {
                        center.selectProvider((selected ?? first).id)
                    } label: {
                        Text(first.name).fontWeight(.semibold).lineLimit(1)
                    }.disabled(!first.hasValue).help(uText("在顶部显示此账号", "Show in the header"))
                    if !multiple && selected != nil { pin }
                    if let plan = group.commonPlan { badge(plan) }
                    if multiple {
                        Text(uText("\(group.accounts.count) 个账号", "\(group.accounts.count) accounts"))
                            .font(.system(size: 9.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !multiple { resetCards(first) }
                    QuotaRefreshButton(accounts: group.accounts, center: center)
                }.buttonStyle(.plain).frame(height: 18)
                ForEach(group.accounts) { reading in
                    if reading.id != first.id { Divider().overlay(.white.opacity(0.08)) }
                    QuotaAccountRow(
                        reading: reading, center: center, multiple: multiple,
                        selected: selected?.id == reading.id, result: center.cardResults[reading.id]
                    ) {
                        if multiple {
                            if group.commonPlan == nil && !reading.plan.isEmpty { badge(reading.plan) }
                            resetCards(reading)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10).strokeBorder(
                    selected != nil ? Color.providerTint(group.id).opacity(0.62) : .white.opacity(0.065), lineWidth: 1)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("island.quota.provider." + group.id)
        }
    }
    private var pin: some View {
        Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary)
            .accessibilityLabel(uText("当前显示在顶部", "Shown in the header"))
    }
    private func badge(_ plan: String) -> some View {
        Text(plan == "CLI" ? plan : plan.capitalized).font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4)).lineLimit(1)
    }
    @ViewBuilder private func resetCards(_ reading: UsageReading) -> some View {
        if center.preferences.showResetCards, let cards = reading.resetCards, cards.count > 0 {
            Button {
                onCard(reading)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "rectangle.stack.fill")
                    Text("×\(cards.count)")
                }.font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.quotaGold)
            }.buttonStyle(.plain).help(uText("查看重置卡", "Show reset cards"))
        }
    }
}

private struct QuotaAccountRow<Extra: View>: View {
    let reading: UsageReading
    @ObservedObject var center: UsageCenter
    let multiple: Bool
    let selected: Bool
    let result: UsageCenter.CardResult?
    @ViewBuilder let extra: () -> Extra
    @State private var hovered = false
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            VStack(spacing: 6) {
                if reading.needsFiveHourReading { unavailable(uText("5 小时会话", "5-hour session")) }
                if !reading.hasValue && reading.provider == "claude" { unavailable(uText("7 天周限额", "Weekly limit")) }
                ForEach(reading.windows.indices, id: \.self) { i in
                    UsageWindowMeter(window: reading.windows[i], reading: reading, center: center)
                }
                ForEach(reading.balances.indices, id: \.self) { i in
                    let amount = reading.balances[i]
                    HStack {
                        Text(uText("余额", "Balance")).foregroundStyle(.secondary)
                        Spacer()
                        Text(center.preferences.displayBalance(amount, provider: reading.provider)).fontWeight(
                            .semibold)
                        if let limit = amount.limit {
                            Text(
                                "/ "
                                    + center.preferences.displayBalance(
                                        amount, provider: reading.provider, value: limit)
                            ).foregroundStyle(.secondary)
                        }
                    }.lineLimit(1).monospacedDigit()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            HStack(spacing: 4) {
                let account = center.cardLabel(reading)
                Button {
                    center.selectProvider(reading.id)
                } label: {
                    HStack(spacing: 3) {
                        if multiple && selected {
                            Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(Color.quotaBlue)
                        }
                        Text(account).lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!reading.hasValue)
                .help(
                    center.cardAccounts.cachedLogin.contains(reading.id) && !center.preferences.hideAccountEmails
                        ? account + " · " + uText("本机缓存的登录邮箱", "Cached login email") : account)
                extra()
                if let feedback = result {
                    Text(feedback.title).foregroundStyle(feedback == .failed ? Color.quotaRed : .secondary).fixedSize()
                } else {
                    if let hint = center.lastKnownHint(for: reading) {
                        Label(uText("上次读数", "Last known"), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.quotaGold).lineLimit(1).help(hint).accessibilityHint(hint)
                    }
                    Text(reading.earliestObservation, style: .relative).lineLimit(1)
                        .help(UsageFormat.time(reading.earliestObservation)).fixedSize()
                }
                if multiple && (hovered || center.individualBusy(reading)) {
                    QuotaRefreshButton(accounts: [reading], center: center)
                        .frame(width: 19, height: 14)
                }
            }.font(.system(size: 10)).foregroundStyle(.white.opacity(0.61)).frame(height: 14)
        }.contentShape(Rectangle()).onHover { hovered = $0 }
    }
    private func unavailable(_ label: String) -> some View {
        HStack(spacing: 5) {
            Text(label).fontWeight(.medium)
            Spacer()
            Text(uText("暂无新读数", "No new reading")).font(.system(size: 10)).foregroundStyle(.secondary)
        }.lineLimit(1).frame(height: 20)
            .help(uText("等待 Claude 提供新一期的额度。", "Waiting for Claude to report the next limit window."))
    }
}

struct UsageWindowMeter: View {
    let window: UsageWindow
    let reading: UsageReading
    let center: UsageCenter

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            meter(center.health(window, in: reading, now: context.date))
        }
    }

    private func meter(_ health: QuotaHealth) -> some View {
        let remaining = center.preferences.remaining
        return VStack(spacing: 4) {
            HStack(spacing: 5) {
                Text(window.fullLabel).lineLimit(1).fontWeight(.medium)
                Text("\(window.percent(remaining: remaining))%").fontWeight(.semibold).foregroundStyle(health.color)
                if health.projectedShortfall {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9)).foregroundStyle(health.color)
                        .accessibilityLabel(health.explanation)
                }
                Spacer(minLength: 2)
                if window.resetsAt != nil {
                    Text(UsageFormat.time(window.resetsAt)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            GeometryReader { proxy in
                let ratio = (remaining ? 100 - window.usedPercent : window.usedPercent) / 100
                Capsule().fill(.primary.opacity(0.10)).overlay(alignment: .leading) {
                    Capsule().fill(health.color).frame(width: proxy.size.width * min(1, max(0, ratio)))
                }
            }.frame(height: 4)
            if let amount = window.amount {
                HStack {
                    Text(amount.display())
                    Spacer()
                    if let limit = amount.limit { Text("/ " + amount.display(limit)) }
                }.font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .accessibilityHint(health.explanation)
        .help(health.explanation + "\n" + (window.countdown().map { uText("\($0) 后重置", "Resets in \($0)") } ?? uText("无重置时间", "No reset time")))
    }
}


private struct UsageTrend: View, Equatable {
    let report: DashboardReport
    let costs: Bool
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.report === rhs.report && lhs.costs == rhs.costs
    }
    @State private var hover: Int?

    private func caption(_ date: Date) -> String {
        switch report.request.period {
        case .today: return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
        case .all: return date.formatted(.dateTime.year().month())
        default: return date.formatted(.dateTime.month().day())
        }
    }

    var body: some View {
        let points = report.points
        let values = points.map { costs ? $0.value.estimatedCost : Double($0.value.tokens.total) }
        let peak = max(0.00001, values.max() ?? 1)
        VStack(spacing: 4) {
            GeometryReader { proxy in
                let stride = proxy.size.width / CGFloat(max(1, points.count))
                let bar = min(46, max(1, stride * 0.78))
                Canvas { context, size in
                    for fraction: CGFloat in [0.0, 0.5, 1] {
                        var grid = Path()
                        let y = max(0, size.height * fraction - 0.5)
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                        context.stroke(grid, with: .color(.white.opacity(0.08)), lineWidth: 0.7)
                    }
                    for (i, point) in points.enumerated() {
                        let height = size.height * values[i] / peak
                        let x = (CGFloat(i) + 0.5) * stride - bar / 2
                        let opacity = hover == nil || hover == i ? 1.0 : 0.46
                        if costs {
                            let rect = CGRect(x: x, y: size.height - height, width: bar, height: height)
                            context.fill(Path(roundedRect: rect, cornerRadius: min(3, bar * 0.18)), with: .color(Color.quotaGreen.opacity(opacity)))
                        } else {
                            let t = point.value.tokens
                            let layers: [(Int, Color)] = [(t.input, .quotaBlue), (t.output, .quotaGreen), (t.cache, .purple), (t.reasoning, .quotaGold)]
                            var top = size.height
                            for (count, color) in layers {
                                let dy = size.height * Double(count) / peak
                                if dy < 0.01 { continue }
                                top -= dy
                                let rect = CGRect(x: x, y: top, width: bar, height: dy)
                                context.fill(Path(roundedRect: rect, cornerRadius: min(1.5, bar * 0.12)), with: .color(color.opacity(opacity)))
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    var next: Int?
                    if case let .active(location) = phase, stride > 0, location.x >= 0 {
                        let index = Int(location.x / stride)
                        if values.indices.contains(index) { next = index }
                    }
                    if hover != next { hover = next }
                }
            }.frame(height: 58)
            HStack {
                if let first = points.first?.key { Text(caption(first)) }
                Spacer()
                if let i = hover, points.indices.contains(i) {
                    Text(caption(points[i].key) + " · " + (costs ? UsageFormat.usd(values[i]) : points[i].value.tokens.total.formatted() + " tokens"))
                        .foregroundStyle(.white.opacity(0.88)).lineLimit(1)
                } else {
                    Text((costs ? UsageFormat.usd(values.max() ?? 0) : UsageFormat.short(values.max() ?? 0)) + " " + uText("峰值", "peak"))
                }
                Spacer()
                if let last = points.last?.key { Text(caption(last)) }
            }
            .font(.system(size: 9)).monospacedDigit().foregroundStyle(.white.opacity(0.43)).lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(uText("用量趋势", "Usage trend"))
        .accessibilityValue(points.map {
            caption($0.key) + " " + (costs ? UsageFormat.usd($0.value.estimatedCost) : $0.value.tokens.total.formatted())
        }.joined(separator: ", "))
    }
}

/// Computed only when the report or displayed year changes. Leading cells
/// align the first date with the user's first weekday and never affect scale.
struct UsageHeatmapGrid {
    let dates: [Date]
    let values: [Int]
    let first: Int
    let columns: Int
    let levels: [Int]
    let activeDays: Int

    init(activity: [Date: UsageTotals], year: Int, today: Date, calendar: Calendar) {
        let beginning = year == 0 ? (calendar.date(byAdding: .day, value: -364, to: today) ?? today) :
            (calendar.date(from: DateComponents(year: year, month: 1, day: 1)) ?? today)
        let ending = year == 0 ? today : min(today, calendar.date(from: DateComponents(year: year, month: 12, day: 31)) ?? today)
        let start = calendar.dateInterval(of: .weekOfYear, for: beginning)?.start ?? beginning
        let days = max(1, (calendar.dateComponents([.day], from: start, to: ending).day ?? 364) + 1)
        columns = (days + 6) / 7
        first = calendar.dateComponents([.day], from: start, to: beginning).day ?? 0
        dates = (0..<days).map { calendar.date(byAdding: .day, value: $0, to: start) ?? start }
        values = dates.map { $0 < beginning ? 0 : activity[$0]?.tokens.total ?? 0 }
        let maximum = Double(max(1, values.max() ?? 1))
        levels = values.map { $0 == 0 ? 0 : min(4, Int(sqrt(Double($0) / maximum) * 4) + 1) }
        activeDays = values.filter { $0 > 0 }.count
    }

    func index(at point: CGPoint, size: CGSize) -> Int? {
        guard size.width > 0, size.height > 0, point.x >= 0, point.y >= 0,
              point.x < size.width, point.y < size.height else { return nil }
        let index = Int(point.x * CGFloat(columns) / size.width) * 7 + Int(point.y * 7 / size.height)
        return index >= first && dates.indices.contains(index) ? index : nil
    }
}

private struct UsageHeatmap: View, Equatable {
    let report: DashboardReport
    @State private var year = 0

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.report === rhs.report }

    var body: some View {
        let selection = report.years.contains(year) ? year : 0
        let grid = UsageHeatmapGrid(activity: report.summary.activity, year: selection,
                                    today: report.request.day, calendar: report.request.calendar)
        UsageHeatmapCells(grid: grid, years: report.years, year: $year)
            .id(selection)
    }
}

private struct UsageHeatmapCells: View {
    let grid: UsageHeatmapGrid
    let years: [Int]
    @Binding var year: Int
    @State private var hover: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                UsageGroupTitle(title: uText("每日活跃", "Daily activity"))
                if let hover, grid.dates.indices.contains(hover) {
                    Text(grid.dates[hover].formatted(date: .abbreviated, time: .omitted) + " · " + grid.values[hover].formatted() + " tokens")
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 2)
                if years.count > 1 {
                    Menu {
                        Button(uText("最近一年", "Last year")) { year = 0 }
                        ForEach(years, id: \.self) { item in Button(String(item)) { year = item } }
                    } label: {
                        Text(years.contains(year) ? String(year) : uText("最近一年", "Last year")).font(.system(size: 10))
                    }.menuStyle(.borderlessButton).fixedSize()
                }
                Text(uText("少", "Less"))
                HStack(spacing: 2) {
                    ForEach(0..<5) { level in
                        RoundedRectangle(cornerRadius: 1.5).fill(UsageHeatmapCanvas.cellColor(level)).frame(width: 7, height: 7)
                    }
                }
                Text(uText("多", "More"))
            }.font(.system(size: 9)).foregroundStyle(.white.opacity(0.50))
            GeometryReader { proxy in
                let step = proxy.size.width / CGFloat(grid.columns)
                let row = proxy.size.height / 7
                let side = max(0, min(step - 1.6, 8.5))
                UsageHeatmapCanvas(levels: grid.levels, first: grid.first, columns: grid.columns)
                    .equatable()
                    .overlay(alignment: .topLeading) {
                        if let hover, grid.dates.indices.contains(hover) {
                            RoundedRectangle(cornerRadius: 1.4)
                                .stroke(.white, lineWidth: 1)
                                .frame(width: side, height: max(0, min(side, row - 1.4)))
                                .offset(x: CGFloat(hover / 7) * step, y: CGFloat(hover % 7) * row)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        var next: Int?
                        if case let .active(location) = phase { next = grid.index(at: location, size: proxy.size) }
                        if hover != next { hover = next }
                    }
            }
            .frame(height: 66)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(uText("每日活跃", "Daily activity"))
            .accessibilityValue(uText("\(grid.activeDays) 天", "\(grid.activeDays) days"))
        }
    }
}

private struct UsageHeatmapCanvas: View, Equatable {
    let levels: [Int]
    let first: Int
    let columns: Int

    var body: some View {
        Canvas { context, size in
            let step = size.width / CGFloat(columns)
            let row = size.height / 7
            let side = min(step - 1.6, 8.5)
            guard side > 0, row > 1.4 else { return }
            var paths = Array(repeating: Path(), count: 5)
            for i in levels.indices where i >= first {
                let rect = CGRect(x: CGFloat(i / 7) * step, y: CGFloat(i % 7) * row, width: side, height: min(side, row - 1.4))
                paths[levels[i]].addRoundedRect(in: rect, cornerSize: CGSize(width: 1.4, height: 1.4))
            }
            for level in paths.indices { context.fill(paths[level], with: .color(Self.cellColor(level))) }
        }
    }

    static func cellColor(_ level: Int) -> Color {
        level == 0 ? .white.opacity(0.085) : Color.quotaGreen.opacity([0, 0.23, 0.46, 0.7, 1][min(4, level)])
    }
}

struct ResetCardView: View {
    let reading: UsageReading
    @ObservedObject var center: UsageCenter
    @State private var revealed = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let cards = center.readings.first { $0.id == reading.id }?.resetCards
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    ProviderIcon(id: reading.provider, side: 18)
                    Text(reading.name).fontWeight(.semibold)
                    Spacer()
                    Image(systemName: "sparkles")
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("RESET").font(.system(size: 25, weight: .heavy, design: .rounded))
                    Spacer()
                    Text(cards.map { "× \($0.count)" } ?? "—").font(.system(size: 25, weight: .bold, design: .rounded))
                }
                HStack {
                    Text(uText("周额度", "Weekly limit"))
                    Spacer()
                    if let date = cards?.earliestExpiry {
                        Text(uText("\(UsageFormat.time(date)) 到期", "Expires \(UsageFormat.time(date))"))
                    }
                }.font(.system(size: 10)).foregroundStyle(.white.opacity(0.85))
            }
            .foregroundStyle(.white).padding(14).frame(width: 265)
            .background(LinearGradient(colors: [.providerTint(reading.provider), Color(red: 0.26, green: 0.17, blue: 0.52)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 14))
            .rotation3DEffect(.degrees(reduce || revealed ? 0 : -85), axis: (0, 1, 0))
            if !center.accountTitle(reading).isEmpty { Text(center.accountTitle(reading)).font(.caption).foregroundStyle(.secondary) }
            if let url = URL(string: reading.provider == "claude" ? "https://claude.ai/settings/usage" : "https://chatgpt.com/codex/settings/usage") {
                Link(uText("在官方用量页查看", "Open provider usage"), destination: url)
            }
        }
        .padding(14)
        .onAppear { withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { revealed = true } }
    }
}
