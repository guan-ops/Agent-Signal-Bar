import SwiftUI
import AppKit
import Combine
import AgentSignalLightCore

@MainActor
final class UsageMenuNavigation: ObservableObject {
    enum Provider: String, CaseIterable { case codex = "Codex", claude = "Claude" }
    struct Request { let provider: Provider; let id = UUID() }
    @Published var provider: Provider = .codex
    @Published private(set) var request: Request?
    func openSettings(for provider: Provider) {
        self.provider = provider
        request = Request(provider: provider)
    }
}

/// Use only the display label, including any privacy filtering already applied by the provider.
enum AccountSwitchOptions {
    static func codex(_ accounts: [CodexAccountProfile], compact: Bool = true)
        -> [(account: CodexAccountProfile, title: String)] {
        // The menu is ordered by recent use. Keep numbers stable across switches.
        lazy var creationOrder = accounts.sorted {
            $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt
        }
        return options(accounts, compact: compact, label: \.displayName) { account in
            (creationOrder.firstIndex { $0.id == account.id } ?? 0) + 1
        }
    }

    @MainActor
    static func claude(_ support: ClaudeSupportModel, compact: Bool = true)
        -> [(account: ClaudeSwapAccountRow, title: String)] {
        options(support.accounts, compact: compact, label: support.accountLabel, number: \.number)
    }

    private static func options<Account>(_ accounts: [Account], compact: Bool,
                                         label: (Account) -> String, number: (Account) -> Int)
        -> [(account: Account, title: String)] {
        let labels = accounts.map(label)
        // Number every option in an ambiguous menu, so a user label such as "#2 · Home"
        // cannot collide with the number added to another option.
        let numbered = Set(labels.map(ClaudeAccountPresentation.menuLabel)).count < labels.count
        return zip(accounts, labels).map { account, label in
            let title = numbered ? "#\(number(account)) · \(label)" : label
            return (account, compact ? ClaudeAccountPresentation.menuLabel(title) : title)
        }
    }
}

/// Shared by the native menu and detailed popover. All values keep their original source scope.
struct MenuUsageSummaryView: View {
    @ObservedObject var model: MenuBarStatusModel
    @ObservedObject var claude: ClaudeSupportModel
    @ObservedObject var navigation: UsageMenuNavigation
    var nativeMenu = false
    var onOpenSettings: (UsageMenuNavigation.Provider) -> Void

    @MainActor
    static func nativeMenuItem(model: MenuBarStatusModel, claude: ClaudeSupportModel,
                               navigation: UsageMenuNavigation,
                               onOpenSettings: @escaping (UsageMenuNavigation.Provider) -> Void) -> NSMenuItem {
        let item = NSMenuItem()
        let host = MenuUsageHostingView(rootView:
            MenuUsageSummaryView(model: model, claude: claude, navigation: navigation, nativeMenu: true,
                                 onOpenSettings: onOpenSettings)
                .padding(10).frame(width: 360)
                .fixedSize(horizontal: false, vertical: true)
                .preferredColorScheme(model.appTheme.colorScheme))
        host.setFrameSize(host.fittingSize)
        item.view = host
        return item
    }

    @MainActor
    static func nativeAccountMenuItem(model: MenuBarStatusModel, claude: ClaudeSupportModel,
                                      onOpenSettings: @escaping (UsageMenuNavigation.Provider) -> Void) -> NSMenuItem {
        let parent = NSMenuItem(title: model.text("切换账号", "Switch account"), action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        for provider in UsageMenuNavigation.Provider.allCases {
            let group = NSMenuItem(title: provider.rawValue, action: nil, keyEquivalent: "")
            let accounts = NSMenu(); accounts.autoenablesItems = false
            if provider == .codex {
                for (account, title) in AccountSwitchOptions.codex(model.codexSavedAccounts) {
                    let item = UsageActionMenuItem(title: title) { model.switchCodexAccount(account) }
                    item.state = model.isActiveCodexAccount(account) ? .on : .off
                    item.isEnabled = !model.isActiveCodexAccount(account) && !model.isCodexAccountActionRunning
                    accounts.addItem(item)
                }
            } else {
                for (account, title) in AccountSwitchOptions.claude(claude) {
                    let item = UsageActionMenuItem(title: title) { claude.switchAccount(account.number) }
                    item.state = account.isActive ? .on : .off
                    item.isEnabled = claude.canSwitchAccount(account)
                    accounts.addItem(item)
                }
            }
            accounts.addItem(UsageActionMenuItem(title: model.text("管理账号…", "Manage accounts…")) { onOpenSettings(provider) })
            group.submenu = accounts; menu.addItem(group)
        }
        parent.submenu = menu
        return parent
    }

    private var isClaude: Bool { navigation.provider == .claude }
    private var providerSelection: Binding<UsageMenuNavigation.Provider> {
        Binding(get: { navigation.provider }, set: { selection in
            // AppKit can send the segmented control's action during SwiftUI layout.
            // Publish after that update, including when NSMenu is tracking.
            let navigation = navigation
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                MainActor.assumeIsolated {
                    if navigation.provider != selection { navigation.provider = selection }
                }
            }
        })
    }
    private var isRefreshing: Bool {
        isClaude ? claude.isRefreshing || claude.accountActionInProgress
            : model.isTokenActivityLoading || model.isCodexAccountActionRunning || model.isCodexRateLimitFetchInFlight
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ASB.Space.m) {
            HStack(spacing: ASB.Space.s) {
                Picker(model.text("用量平台", "Usage provider"), selection: providerSelection) {
                    ForEach(UsageMenuNavigation.Provider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                Button { refresh(force: true) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(isRefreshing || model.isMonitoringPaused)
                    .help(model.text("刷新用量", "Refresh usage"))
                    .accessibilityLabel(model.text("刷新用量", "Refresh usage"))
            }
            // UI 2.0: account and quota in one group, device usage in another.
            VStack(alignment: .leading, spacing: 10) {
                if nativeMenu {
                    Button { onOpenSettings(navigation.provider) } label: { account }
                        .buttonStyle(.plain)
                } else { account }
                quota
            }
            // Both hosts (the native menu and the menu bar panel) are glass, so the groups are too.
            .padding(ASB.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .asbGlassGroupBackground()
            VStack(alignment: .leading, spacing: 10) {
                tokens
                CostCurrencyRateNote(store: model.costCurrency, text: model.text, compact: true)
            }
            .padding(ASB.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .asbGlassGroupBackground()
            Button(model.text("用量与账号设置…", "Usage & account settings…")) { onOpenSettings(navigation.provider) }
                .buttonStyle(.borderless)
        }
        .font(ASB.Typeface.caption)
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: navigation.provider) {
            refresh(force: false)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled { refresh(force: false) }
            }
        }
        .onChange(of: model.isMonitoringPaused) { _, paused in
            if !paused { refresh(force: false) }
        }
    }

    private var account: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(navigation.provider.rawValue).font(ASB.Typeface.bodyStrong)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 3) {
                Text(isClaude ? (claude.hidePersonalInfo ? model.text("Claude 账号", "Claude account") : claude.snapshot?.email) ?? model.text("尚未读取账号", "Account not read")
                    : model.codexCurrentAccount?.displayName ?? model.codexProviderAccountEmail ?? model.text("尚未登录", "Not signed in"))
                    .fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                if let plan = isClaude ? claude.snapshot?.plan : model.codexCurrentAccount?.planName ?? model.codexProviderPlanName {
                    Text(plan).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if nativeMenu { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
            if !nativeMenu {
            Menu {
                if isClaude {
                    ForEach(AccountSwitchOptions.claude(claude), id: \.account.number) { account, title in
                        Button(title) { claude.switchAccount(account.number) }
                            .disabled(!claude.canSwitchAccount(account))
                    }
                } else {
                    ForEach(AccountSwitchOptions.codex(model.codexSavedAccounts), id: \.account.id) { account, title in
                        Button(title) { model.switchCodexAccount(account) }
                            .disabled(model.isActiveCodexAccount(account) || model.isCodexAccountActionRunning)
                    }
                }
                Button(model.text("管理账号…", "Manage accounts…")) { onOpenSettings(navigation.provider) }
            } label: { Image(systemName: "person.crop.circle") }
            .menuStyle(.borderlessButton).fixedSize()
            .help(model.text("切换或管理账号", "Switch or manage accounts"))
            .accessibilityLabel(model.text("切换或管理账号", "Switch or manage accounts"))
            }
        }
    }

    @ViewBuilder private var quota: some View {
        if isClaude {
            if let issue = claude.quotaIssue ?? claude.switchIssue ?? claude.swapIssue { issueText(model.localizedClaudeText(issue)) }
            if let snapshot = claude.snapshot {
                captureCaption(context: snapshot.source, updated: model.quotaUpdatedText(for: snapshot.updatedAt))
                if claude.quotaIssue != nil || !snapshot.isFresh(at: Date()) { issueText(model.text("上次读取结果", "Previous snapshot")) }
                ForEach(snapshot.windows.prefix(2)) { window in
                    QuotaWindowTimeline(dates: [window.resetsAt]) { now in
                        let row = model.claudeQuotaPresentation(window, now: now)
                        ASBQuotaLine(title: row.title, valueText: row.valueText, remainingPercent: row.remainingPercent,
                                     detail: row.detail, compact: true)
                    }
                }
                if snapshot.windows.count > 2 {
                    Text(model.formattedText("另有 %1 个额度窗口，详见用量设置。", "%1 more quota windows in Usage settings.", String(snapshot.windows.count - 2)))
                        .font(ASB.Typeface.caption).foregroundStyle(.secondary)
                }
                ClaudeCompactBalancesView(model: model, support: claude)

            } else {
                Text(model.text("暂无已验证配额", "No verified quota"))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            if let error = model.codexUsageFetchState?.errorMessage { issueText(error) }
            if model.codexUsageFetchState?.isStale == true { issueText(model.text("上次读取结果", "Previous snapshot")) }
            if let quota = model.latestAgentQuota {
                let identity = model.codexQuotaIdentityPresentation(for: quota)
                captureCaption(context: identity.context, updated: model.quotaUpdatedText(for: quota))
                    .help([identity.title, identity.context, identity.limitID].compactMap { $0 }.joined(separator: " · "))
                ForEach(model.quotaBadgeWindows(for: quota), id: \.self) { slot in
                    let window = model.quotaWindow(for: slot, quota: quota)
                    QuotaWindowTimeline(dates: [window?.resetsAt]) { now in
                        let row = model.quotaWindowPresentation(for: slot, quota: quota, now: now)
                        ASBQuotaLine(title: row.title, valueText: row.valueText, remainingPercent: row.remainingPercent,
                                     detail: row.detail, compact: true)
                    }
                }
            } else { Text(model.text("暂无已验证配额", "No verified quota")).foregroundStyle(.secondary) }
            if model.recentLocalQuotaObservation() != nil {
                Text(model.text("另有本地会话观察，详见设置。", "Separate local observation in settings."))
                    .foregroundStyle(.secondary)
            }
            if model.isCodexAccountMessageError, let issue = model.codexAccountMessage { issueText(issue) }
            CodexCreditsSummaryView(model: model)
            if let credits = model.codexResetCreditsPresentation() {
                CodexResetCreditsLine(credits: credits, compact: true)
            }
        }
    }

    private func captureCaption(context: String, updated: String) -> some View {
        HStack {
            Text(context).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Text(updated).fixedSize()
        }.font(ASB.Typeface.caption).foregroundStyle(.secondary)
    }

    private var tokens: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 16) {
                metricColumn(title: model.text("今日", "Today"), tokens: todayTokens, cost: todayCost,
                             partial: isClaude ? claude.historySummary().today.hasUnpricedUsage : model.tokenActivityCostIsPartial(for: .today))
                metricColumn(title: model.text("近 30 天", "30 days"), tokens: monthTokens, cost: monthCost,
                             partial: isClaude ? claude.historySummary().month.hasUnpricedUsage : model.tokenActivityCostIsPartial(for: .last30Days))
            }
            MenuTokenHistoryChart(model: model, days: historyDays, isClaude: isClaude,
                                  unpricedDays: isClaude ? Set(claude.historySummary().entries.filter(ClaudeHistorySummary.hasUnpricedUsage).map(\.date)) : [],
                                  incompleteDays: isClaude ? Set(claude.historySummary().entries.filter { ($0.incompleteRequestCount ?? 0) > 0 }.map(\.date)) : [])
                .id(navigation.provider)
                .padding(.vertical, 5)
            if let popularModel {
                Text(model.text("最常用模型：", "Top model: ") + popularModel)
                    .font(ASB.Typeface.caption).lineLimit(1).truncationMode(.middle)
            }
            Text(model.text("本机汇总 · 费用为估算，并非订阅账单", "This Mac · Estimated cost, not a subscription bill"))
                .font(ASB.Typeface.caption).foregroundStyle(.secondary).lineLimit(1)
            if isClaude, claude.historySummary().month.incompleteRequests > 0 {
                Text(model.text("包含用量不完整的请求；仅显示已确认小计", "Incomplete requests; confirmed subtotals only")).font(ASB.Typeface.caption).foregroundStyle(ASBTone.caution.foreground)
            }
            if !isClaude { CodexTokenScanProgressView(model: model) }
            if isClaude && claude.isHistoryScanning {
                Text(model.text("正在扫描；保留已有结果。", "Scanning; previous results retained.")).foregroundStyle(.secondary)
                ProgressView().progressViewStyle(.linear)
                    .accessibilityLabel(model.text("本地 Token 估算进度", "Local token estimation progress"))
            }
            if isClaude {
                if let issue = claude.historyIssue { issueText(model.localizedClaudeText(issue)) }
            } else if let status = model.tokenActivityStatusText, !model.isTokenActivityLoading {
                Text(status).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private func metricColumn(title: String, tokens: Int?, cost: Double?, partial: Bool = false) -> some View {
        ASBStat(label: title, value: model.estimatedCostText(cost, partial: partial),
                detail: tokens.map { model.compactTokenCountText($0) + " Token" } ?? "—")
    }

    private var monthTokens: Int? {
        if !isClaude { return model.tokenActivityDisplayTotal(for: .last30Days) }
        return claude.historySummary().month.tokens
    }
    private var monthCost: Double? {
        if !isClaude { return model.tokenActivityEstimatedCost(for: .last30Days) }
        return claude.historySummary().month.costUSD
    }
    private var popularModel: String? {
        var totals: [String: Int] = [:]
        for day in historyDays {
            for (name, tokens) in day.modelTokenTotals { totals[name, default: 0] += tokens }
        }
        return totals.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.first?.key
    }

    private var historyDays: [CodexTokenActivityDay] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let start = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let records = isClaude ? claude.historySummary().chartDays : model.tokenActivityDays
        return records.filter { $0.day >= start && $0.day < end }
    }

    static func activityDay(for entry: CostUsageDailyReport.Entry) -> CodexTokenActivityDay? {
        guard let day = CostUsageDateParser.parse(entry.date) else { return nil }
        return CodexTokenActivityDay(day: day, totalTokens: entry.totalTokens ?? 0,
            estimatedCostUSD: entry.costUSD,
            breakdowns: entry.modelBreakdowns ?? [], partial: ClaudeHistorySummary.hasUnpricedUsage(entry))
    }

    private var todayTokens: Int? {
        if !isClaude { return model.tokenActivityDisplayTotal(for: .today) }
        return claude.historySummary().today.tokens
    }
    private var todayCost: Double? {
        if !isClaude { return model.tokenActivityEstimatedCost(for: .today) }
        return claude.historySummary().today.costUSD
    }
    private func refresh(force: Bool) {
        guard !model.isMonitoringPaused else { return }
        if isClaude { claude.refresh(force: force) }
        else {
            model.refreshCodexAccounts()
            model.pollCodexRateLimitsIfNeeded(force: force)
            model.refreshTokenActivityIfNeeded(force: force)
        }
    }
    private func issueText(_ value: String) -> some View {
        Text(value).foregroundStyle(ASBTone.caution.foreground).lineLimit(2).help(value)
    }
}

@MainActor
private final class UsageActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("Programmatic menu item") }
    @objc private func invoke() { handler() }
}

/// NSMenu uses the custom view's frame. Resize between layout passes, including while tracking.
@MainActor
final class MenuUsageHostingView<Content: View>: NSHostingView<Content> {
    private var resizeScheduled = false

    override func layout() {
        super.layout()
        guard abs(frame.height - fittingSize.height) > 0.5, !resizeScheduled else { return }
        resizeScheduled = true
        // Resizing here re-enters NSMenu's window layout and can apply the height delta
        // twice to its glass background. The main queue alone stalls while tracking.
        let resize: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.resizeScheduled = false
            let height = self.fittingSize.height
            guard height.isFinite, height > 0, abs(self.frame.height - height) > 0.5 else { return }
            self.setFrameSize(NSSize(width: self.frame.width, height: height))
        }
        RunLoop.main.perform(inModes: [.default, .eventTracking]) {
            MainActor.assumeIsolated { resize() }
        }
    }
}
