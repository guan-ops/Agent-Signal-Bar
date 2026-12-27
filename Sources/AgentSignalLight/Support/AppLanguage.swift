import AgentSignalLightCore
import AgentSignalLightUI
import Foundation

enum CodexQuotaSummaryState: Equatable {
    case authoritative(AgentQuotaStatus, localObservation: AgentQuotaStatus?)
    case localObservation(AgentQuotaStatus)
    case unavailable

    var displayedQuota: AgentQuotaStatus? {
        switch self {
        case let .authoritative(quota, _):
            quota
        case let .localObservation(observation):
            observation
        case .unavailable:
            nil
        }
    }
}

enum AppLanguage: String, CaseIterable {
    case system = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case spanish = "es"
    case french = "fr"
    case german = "de"
    case portuguese = "pt"

    var displayName: String {
        switch self {
        case .system:
            return "跟随系统"
        case .zhHans:
            return "简体中文"
        case .zhHant:
            return "繁體中文"
        case .english:
            return "English"
        case .japanese:
            return "日本語"
        case .korean:
            return "한국어"
        case .spanish:
            return "Español"
        case .french:
            return "Français"
        case .german:
            return "Deutsch"
        case .portuguese:
            return "Português"
        }
    }

    var resolvedLanguage: AppLanguage {
        switch self {
        case .system:
            return Self.systemPreferredLanguage()
        default:
            return self
        }
    }

    static func systemPreferredLanguage(_ preferredLanguages: [String] = Locale.preferredLanguages) -> AppLanguage {
        for identifier in preferredLanguages {
            let normalized = identifier
                .replacingOccurrences(of: "_", with: "-")
                .lowercased()

            if normalized.hasPrefix("zh-hant")
                || normalized.hasPrefix("zh-tw")
                || normalized.hasPrefix("zh-hk")
                || normalized.hasPrefix("zh-mo")
            {
                return .zhHant
            }

            if normalized.hasPrefix("zh") {
                return .zhHans
            }

            if normalized.hasPrefix("ja") {
                return .japanese
            }

            if normalized.hasPrefix("ko") {
                return .korean
            }

            if normalized.hasPrefix("es") {
                return .spanish
            }

            if normalized.hasPrefix("fr") {
                return .french
            }

            if normalized.hasPrefix("de") {
                return .german
            }

            if normalized.hasPrefix("pt") {
                return .portuguese
            }

            if normalized.hasPrefix("en") {
                return .english
            }
        }

        return .english
    }
}

extension AppLanguage {
    func localizedText(_ zhHans: String, _ english: String) -> String {
        AppLocalization.text(english, language: self, zhHans: zhHans)
    }

    var usesCompactLatinLayout: Bool {
        switch resolvedLanguage {
        case .english, .japanese, .spanish, .french, .german, .portuguese:
            return true
        case .system, .zhHans, .zhHant, .korean:
            return false
        }
    }

    var localeIdentifier: String {
        switch resolvedLanguage {
        case .system:
            return Locale.current.identifier
        case .zhHans:
            return "zh-Hans"
        case .zhHant:
            return "zh-Hant"
        case .english:
            return "en"
        case .japanese:
            return "ja"
        case .korean:
            return "ko"
        case .spanish:
            return "es"
        case .french:
            return "fr"
        case .german:
            return "de"
        case .portuguese:
            return "pt"
        }
    }
}

enum UsageCountText {
    static func sessions(_ count: Int, text: (String, String) -> String) -> String {
        text("%1 个会话", count == 1 ? "%1 session" : "%1 sessions")
            .replacingOccurrences(of: "%1", with: String(count))
    }

    static func remaining(_ count: Int, text: (String, String) -> String) -> String {
        if count == 1 { return text("显示更多会话（剩余 1）", "Show more sessions (1 remaining)") }
        return text("显示更多会话（剩余 %1）", "Show more sessions (%1 remaining)")
            .replacingOccurrences(of: "%1", with: String(count))
    }
}

struct CodexQuotaIdentityPresentation: Equatable {
    let title: String
    let context: String
    let limitID: String?
    let hasKnownLimitIdentity: Bool
}

/// Keep the label, meter and reset caption on the same side of a window's reset.
struct QuotaWindowPresentation: Equatable {
    let title: String
    let valueText: String
    let remainingPercent: Double?
    let detail: String

    var titleLine: String { title + " · " + valueText }

    static func hasReset(_ resetsAt: Date?, at now: Date) -> Bool {
        resetsAt.map { $0 <= now } ?? false
    }
}

extension MenuBarStatusModel {
    func text(_ zhHans: String, _ english: String) -> String {
        appLanguage.localizedText(zhHans, english)
    }

    /// Translate first. Insert each value once so a path or account containing "%2"
    /// cannot be mistaken for another placeholder.
    func formattedText(_ zhHans: String, _ english: String, _ values: String...) -> String {
        text(zhHans, english).replacing(/%([1-9])/) { match in
            guard let position = Int(match.1), position <= values.count else { return String(match.0) }
            return values[position - 1]
        }
    }

    func codexResetCreditsPresentation(now: Date = Date()) -> CodexResetCreditsPresentation? {
        guard let snapshot = latestCodexResetCredits else { return nil }
        return codexResetCreditsPresentation(for: snapshot, now: now)
    }

    func codexResetCreditsPresentation(
        for snapshot: CodexRateLimitResetCreditsSnapshot,
        now: Date = Date()
    ) -> CodexResetCreditsPresentation? {
        // The server can supply the count without any itemized expiry times.
        // Never substitute the original count after a listed item has expired.
        if snapshot.credits.isEmpty, snapshot.availableCount > 0 {
            let details = text("明细暂不可用", "Details unavailable")
            return CodexResetCreditsPresentation(
                title: text("限额重置额度", "Limit Reset Credits"),
                availableText: availableQuotaCountText(snapshot.availableCount),
                expirySummaryText: details, helpText: details
            )
        }
        let credits = snapshot.availableCredits(at: now)

        let expiryItems = credits.map { credit -> String in
            guard let expiresAt = credit.expiresAt else {
                return text("无到期时间", "No expiry")
            }
            return compactResetCreditCountdown(from: now, to: expiresAt)
        }
        let visibleItems = Array(expiryItems.prefix(4))
        let hiddenCount = expiryItems.count - visibleItems.count
        let expirySummary = credits.isEmpty
            ? text("暂无可用额度", "No credits available")
            : (visibleItems + (hiddenCount > 0 ? ["+\(hiddenCount)"] : []))
                .joined(separator: " · ")
        let creditHelpText = credits.enumerated().map { index, credit in
            let detail = credit.expiresAt.map {
                text("到期 %1", "Expires %1").replacingOccurrences(of: "%1", with: localizedDateTimeString(for: $0))
            } ?? text("无到期时间", "No expiry")
            return "\(index + 1). \(detail)"
        }.joined(separator: "\n")
        let helpText = creditHelpText.isEmpty ? expirySummary : creditHelpText

        return CodexResetCreditsPresentation(
            title: text("限额重置额度", "Limit Reset Credits"),
            availableText: availableQuotaCountText(credits.count),
            expirySummaryText: expirySummary,
            helpText: helpText
        )
    }

    func availableQuotaCountText(_ count: Int) -> String {
        text("%1 次可用", "%1 available").replacingOccurrences(of: "%1", with: String(count))
    }

    private func compactResetCreditCountdown(from now: Date, to expiry: Date) -> String {
        let totalMinutes = max(0, Int(expiry.timeIntervalSince(now) / 60))
        if totalMinutes < 1 { return text("现在", "now") }
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    func displayName(for signal: AgentSignal) -> String {
        AppLocalization.signalName(signal, language: appLanguage)
    }

    func humanAction(for signal: AgentSignal) -> String {
        AppLocalization.humanAction(signal.displayState, language: appLanguage)
    }

    func summary(for signal: AgentSignal) -> String {
        AppLocalization.summary(signal, language: appLanguage)
    }

    func displayName(for language: AppLanguage) -> String {
        if language == .system {
            return text("跟随系统", "Follow System")
        }

        return language.displayName
    }

    func displayName(for theme: AppTheme) -> String {
        switch theme {
        case .system:
            return text("跟随系统", "Follow System")
        case .light:
            return text("浅色", "Light")
        case .dark:
            return text("深色", "Dark")
        }
    }

    func displayName(for mode: StatusMenuMode) -> String {
        switch mode {
        case .detailed:
            return text("卡片面板", "Card Panel")
        case .simple:
            return text("系统菜单", "System Menu")
        }
    }

    func displayName(for quotaWindow: FloatingSignalQuotaBadgeWindow) -> String {
        switch quotaWindow {
        case .fiveHours:
            return text("5 小时", "5 hours")
        case .weekly:
            return text("一周", "1 week")
        }
    }

    func displayName(
        for window: AgentQuotaWindowStatus?,
        fallback quotaWindow: FloatingSignalQuotaBadgeWindow
    ) -> String {
        guard let minutes = window?.windowMinutes, minutes > 0 else {
            return displayName(for: quotaWindow)
        }

        if minutes % (24 * 60) == 0 {
            let days = minutes / (24 * 60)
            if days == 7 {
                return text("一周", "1 week")
            }
            return text("%1 天", "%1d").replacingOccurrences(of: "%1", with: String(days))
        }

        if minutes % 60 == 0 {
            let hours = minutes / 60
            if hours == 5 { return displayName(for: .fiveHours) }
            return text("%1 小时", hours == 1 ? "%1 hour" : "%1 hours")
                .replacingOccurrences(of: "%1", with: String(hours))
        }

        return text("%1 分钟", minutes == 1 ? "%1 minute" : "%1 minutes")
            .replacingOccurrences(of: "%1", with: String(minutes))
    }

    func displayName(for tokenWindow: FloatingSignalTokenBadgeWindow) -> String {
        switch tokenWindow {
        case .today:
            return text("今日", "Today")
        case .last30Days:
            return text("近 30 天", "Last 30 days")
        }
    }

    func quotaWindow(
        for badgeWindow: FloatingSignalQuotaBadgeWindow,
        quota: AgentQuotaStatus
    ) -> AgentQuotaWindowStatus? {
        let fiveHourMinutes = 5 * 60
        let weeklyMinutes = 7 * 24 * 60
        let windows = [quota.primaryWindow, quota.secondaryWindow].compactMap { $0 }

        let exactMinutes = badgeWindow == .fiveHours ? fiveHourMinutes : weeklyMinutes
        if let exactMatch = windows.first(where: { $0.windowMinutes == exactMinutes }) {
            return exactMatch
        }

        // A lone legacy or non-standard primary window still gets a dynamic
        // title through the first badge slot. With multiple windows, however,
        // only exact 5-hour/weekly durations are safe to map: treating a known
        // weekly or monthly window as the other selection recreates the silent
        // substitution that made the reported 100% quota misleading.
        if windows.count == 1,
           badgeWindow == .fiveHours,
           windows[0].windowMinutes != weeklyMinutes {
            return windows[0]
        }

        if windows.count > 1,
           windows.allSatisfy({ $0.windowMinutes == nil }) {
            switch badgeWindow {
            case .fiveHours:
                return quota.primaryWindow
            case .weekly:
                return quota.secondaryWindow
            }
        }

        return nil
    }

    func quotaBadgeWindows(for quota: AgentQuotaStatus) -> [FloatingSignalQuotaBadgeWindow] {
        if quota.secondaryWindow == nil,
           quota.primaryWindow?.windowMinutes == 7 * 24 * 60 {
            return [.weekly]
        }

        var result: [FloatingSignalQuotaBadgeWindow] = []
        var seen: [AgentQuotaWindowStatus] = []

        for badgeWindow in FloatingSignalQuotaBadgeWindow.allCases {
            guard let window = quotaWindow(for: badgeWindow, quota: quota) else { continue }
            guard !seen.contains(window) else { continue }
            result.append(badgeWindow)
            seen.append(window)
        }

        return result
    }

    func isQuotaBadgeWindowAvailable(
        _ badgeWindow: FloatingSignalQuotaBadgeWindow,
        quota: AgentQuotaStatus
    ) -> Bool {
        quotaBadgeWindows(for: quota).contains(badgeWindow)
            && quotaWindow(for: badgeWindow, quota: quota) != nil
    }

    func selectedQuotaBadgeWindowStatus(for quota: AgentQuotaStatus) -> AgentQuotaWindowStatus? {
        guard isQuotaBadgeWindowAvailable(floatingSignalQuotaBadgeWindow, quota: quota) else {
            return nil
        }
        return quotaWindow(for: floatingSignalQuotaBadgeWindow, quota: quota)
    }

    func recentLocalQuotaObservation(now: Date = Date()) -> AgentQuotaStatus? {
        // Local observations are a fallback, not a second user-facing quota.
        // Keep the underlying observation for attribution checks without showing
        // a competing card when the primary quota is already available.
        guard latestAgentQuota == nil,
              let observation = latestLocalAgentQuotaObservation else {
            return nil
        }
        let age = now.timeIntervalSince(observation.updatedAt)
        guard age >= -60, age <= 15 * 60 else { return nil }
        return observation
    }

    func codexQuotaSummaryState(now: Date = Date()) -> CodexQuotaSummaryState {
        if let latestAgentQuota {
            return .authoritative(
                latestAgentQuota,
                localObservation: nil
            )
        }
        if let localObservation = recentLocalQuotaObservation(now: now) {
            return .localObservation(localObservation)
        }
        return .unavailable
    }

    func localQuotaObservationAddsContext(
        _ observation: AgentQuotaStatus,
        comparedTo authoritativeQuota: AgentQuotaStatus
    ) -> Bool {
        if normalizedQuotaIdentity(authoritativeQuota.limitID) == nil,
           normalizedQuotaIdentity(observation.limitID) != nil {
            return true
        }
        if normalizedQuotaIdentity(authoritativeQuota.limitName) == nil,
           normalizedQuotaIdentity(observation.limitName) != nil {
            return true
        }
        guard quotaLimitIdentityMatches(observation, authoritativeQuota) else {
            return true
        }

        let authoritativeWindows = [
            authoritativeQuota.primaryWindow,
            authoritativeQuota.secondaryWindow,
        ].compactMap { $0 }
        let observationWindows = [
            observation.primaryWindow,
            observation.secondaryWindow,
        ].compactMap { $0 }

        return observationWindows.contains { observationWindow in
            guard let authoritativeWindow = authoritativeWindows.first(where: {
                $0.windowMinutes == observationWindow.windowMinutes
            }) else {
                return true
            }
            guard observation.updatedAt > authoritativeQuota.updatedAt else {
                return false
            }
            return quotaWindowMateriallyDiffers(
                observationWindow,
                from: authoritativeWindow
            )
        }
    }

    private func quotaWindowMateriallyDiffers(
        _ observation: AgentQuotaWindowStatus,
        from authoritative: AgentQuotaWindowStatus
    ) -> Bool {
        let percentTolerance = 0.01
        if abs(observation.remainingPercent - authoritative.remainingPercent) > percentTolerance
            || abs(observation.usedPercent - authoritative.usedPercent) > percentTolerance {
            return true
        }

        switch (observation.resetsAt, authoritative.resetsAt) {
        case let (observationReset?, authoritativeReset?):
            return abs(observationReset.timeIntervalSince(authoritativeReset)) > 1
        case (nil, nil):
            return false
        default:
            return true
        }
    }

    private func quotaLimitIdentityMatches(
        _ lhs: AgentQuotaStatus,
        _ rhs: AgentQuotaStatus
    ) -> Bool {
        let lhsID = normalizedQuotaIdentity(lhs.limitID)
        let rhsID = normalizedQuotaIdentity(rhs.limitID)
        if lhsID != nil || rhsID != nil {
            return lhsID == rhsID
        }

        let lhsName = normalizedQuotaIdentity(lhs.limitName)
        let rhsName = normalizedQuotaIdentity(rhs.limitName)
        if lhsName != nil || rhsName != nil {
            return lhsName == rhsName
        }
        return true
    }

    private func normalizedQuotaIdentity(_ value: String?) -> String? {
        guard let normalized = value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !normalized.isEmpty
        else {
            return nil
        }
        return normalized
    }

    func quotaPercentText(for window: AgentQuotaWindowStatus?) -> String {
        safeQuotaPercentText(window?.remainingPercent) ?? "--"
    }

    func safeQuotaPercentText(_ value: Double?) -> String? {
        // A decoded snapshot can bypass the model initializer's range check.
        guard let value, (0...100).contains(value) else { return nil }
        return "\(Int(value.rounded()))%"
    }

    func quotaTitleLine(
        for badgeWindow: FloatingSignalQuotaBadgeWindow,
        quota: AgentQuotaStatus
    ) -> String {
        let window = quotaWindow(for: badgeWindow, quota: quota)
        let title = displayName(for: window, fallback: badgeWindow)
        let percent = quotaPercentText(for: window)
        return quotaTitleLine(title: title, percentText: percent)
    }

    /// The window name alone ("5 小时"), for layouts that show the percent separately.
    func quotaWindowTitle(for badgeWindow: FloatingSignalQuotaBadgeWindow, quota: AgentQuotaStatus) -> String {
        displayName(for: quotaWindow(for: badgeWindow, quota: quota), fallback: badgeWindow)
    }

    var quotaAwaitingRefreshText: String { text("等待刷新", "Awaiting refresh") }

    func quotaObservationSummary(_ quota: AgentQuotaStatus, now: Date) -> String {
        quotaBadgeWindows(for: quota).map { slot in
            let row = quotaWindowPresentation(for: slot, quota: quota, now: now)
            return row.remainingPercent == nil ? row.title + " · " + row.detail : row.titleLine
        }.joined(separator: " · ")
    }

    func quotaWindowPresentation(for slot: FloatingSignalQuotaBadgeWindow, quota: AgentQuotaStatus,
                                 now: Date) -> QuotaWindowPresentation {
        let window = quotaWindow(for: slot, quota: quota)
        let title = displayName(for: window, fallback: slot)
        if QuotaWindowPresentation.hasReset(window?.resetsAt, at: now) {
            return QuotaWindowPresentation(title: title, valueText: "—", remainingPercent: nil, detail: quotaAwaitingRefreshText)
        }
        return QuotaWindowPresentation(title: title, valueText: quotaRemainingText(window?.remainingPercent),
                                       remainingPercent: window?.remainingPercent,
                                       detail: quotaResetText(for: window, badgeWindow: slot))
    }

    func quotaRemainingText(_ remainingPercent: Double?) -> String {
        localizedRemaining(safeQuotaPercentText(remainingPercent) ?? "--")
    }

    func localizedRemaining(_ value: String) -> String {
        text("剩余 %1", "%1 left").replacingOccurrences(of: "%1", with: value)
    }

    func quotaTitleLine(title: String, percentText: String) -> String {
        title + " · " + localizedRemaining(percentText)
    }

    func quotaUnavailableTitleLine(for badgeWindow: FloatingSignalQuotaBadgeWindow) -> String {
        displayName(for: badgeWindow) + " · " + text("暂不可用", "Unavailable")
    }

    func codexQuotaIdentityPresentation(
        for quota: AgentQuotaStatus
    ) -> CodexQuotaIdentityPresentation {
        let limitID = quota.limitID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let limitName = quota.limitName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLimitID = limitID?.isEmpty == false ? limitID : nil
        let normalizedLimitName = limitName?.isEmpty == false ? limitName : nil
        let hasKnownLimitIdentity = normalizedLimitID != nil || normalizedLimitName != nil
        let title = normalizedLimitName
            ?? normalizedLimitID
            ?? text("Codex 配额", "Codex quota")

        let savedAccount = quota.accountScopeID.flatMap { accountScopeID in
            codexSavedAccounts.first { $0.id == accountScopeID }
        }
        // A successful account-scoped OAuth response can omit the pool name.
        // Suppress only the display warning; never infer an identity for merging.
        let isConfirmedOAuthQuota = quota.source == .oauth
            && savedAccount != nil
            && quota.accountScopeID == codexActiveSavedAccountID
            && codexCurrentAccount?.credentialKind == .oauth
            && quota == latestAgentQuota
            && codexUsageFetchState?.source == .oauth
            && codexUsageFetchState?.lastSuccessfulAt == quota.updatedAt
            && codexUsageFetchState?.isStale == false
            && codexUsageFetchState?.errorMessage == nil

        var contextParts: [String] = []
        if !hasKnownLimitIdentity && !isConfirmedOAuthQuota {
            contextParts.append(text("额度范围未知", "Scope unavailable"))
        }

        if let savedAccount {
            contextParts.append(savedAccount.displayName)
        } else if quota.accountScopeID != nil {
            contextParts.append(text("已保存账户", "Saved account"))
        } else {
            contextParts.append(text("账户未验证", "Account unverified"))
        }

        contextParts.append(displayName(for: quota.source))

        return CodexQuotaIdentityPresentation(
            title: title,
            context: contextParts.joined(separator: " · "),
            limitID: normalizedLimitID == title ? nil : normalizedLimitID,
            hasKnownLimitIdentity: hasKnownLimitIdentity
        )
    }

    func displayName(for quotaSource: AgentQuotaSource?) -> String {
        guard let quotaSource else {
            return text("来源未知", "Source unavailable")
        }
        switch quotaSource {
        case .manualCookie:
            return text("手动 Cookie", "Manual Cookie")
        case .browserCookie:
            return text("浏览器 Cookie", "Browser Cookie")
        case .oauth:
            return "Codex OAuth"
        case .apiKey:
            return "API Key"
        case .desktopSession:
            return text("本地会话", "Local session")
        case .unknown:
            return text("来源未知", "Source unavailable")
        }
    }

    func quotaResetText(
        for window: AgentQuotaWindowStatus?,
        badgeWindow: FloatingSignalQuotaBadgeWindow? = nil
    ) -> String {
        quotaResetText(resetsAt: window?.resetsAt,
                       showsDate: badgeWindow == .weekly || (window?.windowMinutes ?? 0) >= 24 * 60)
    }

    func quotaResetText(resetsAt: Date?, showsDate: Bool) -> String {
        guard let resetsAt else { return text("重置时间未知", "Reset time unavailable") }
        let resetTime = showsDate ? localizedMonthDayTimeString(for: resetsAt) : localizedTimeString(for: resetsAt)
        return text("重置 ", "Resets ") + resetTime
    }

    func quotaUpdatedText(for quota: AgentQuotaStatus) -> String { quotaUpdatedText(for: quota.updatedAt) }

    func quotaUpdatedText(for date: Date) -> String {
        "\(text("更新", "Updated")) \(localizedTimeString(for: date))"
    }

    func tokenUsageTitleLine(for tokenWindow: FloatingSignalTokenBadgeWindow, tokens: Int) -> String {
        let title = displayName(for: tokenWindow)
        return "\(title) · \(compactTokenCountWithUnit(tokens))"
    }

    func compactTokenCountWithUnit(_ tokens: Int) -> String {
        compactTokenCountText(tokens) + text(" token", tokens == 1 ? " token" : " tokens")
    }

    func tokenUsageCostText(_ cost: Double?, isLoading: Bool = false, partial: Bool = false) -> String {
        guard let cost else {
            if isLoading {
                return text("正在计算…", "calculating…")
            }
            return text("费用未知", "cost unavailable")
        }
        return formattedText(
            "费用 %1",
            "cost %1",
            estimatedCostText(cost, partial: partial)
        )
    }

    func estimatedCostText(_ costUSD: Double?, partial: Bool = false) -> String {
        costCurrency.format(costUSD, partial: partial, locale: Locale(identifier: appLanguage.localeIdentifier))
    }

    func localizedTimeString(for date: Date) -> String {
        date.formatted(
            Date.FormatStyle(date: .omitted, time: .shortened)
                .locale(Locale(identifier: appLanguage.localeIdentifier))
        )
    }

    func localizedDateTimeString(for date: Date) -> String {
        date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened)
                .locale(Locale(identifier: appLanguage.localeIdentifier))
        )
    }

    func localizedMonthDayTimeString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: appLanguage.localeIdentifier)
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return formatter.string(from: date)
    }

    func tokenCountText(_ count: Int?) -> String {
        guard let count else {
            return "--"
        }

        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: appLanguage.localeIdentifier)
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    func compactTokenCountText(_ count: Int?) -> String {
        guard let count else { return "--" }
        let language = appLanguage.resolvedLanguage
        if language == .zhHans || language == .zhHant {
            return compactTokenAmount(count, units: [
                (10_000, language == .zhHant ? "萬" : "万"),
                (100_000_000, language == .zhHant ? "億" : "亿")
            ])
        }
        return compactTokenAmount(count)
    }

    func compactTokenBadgeText(_ count: Int?) -> String {
        guard let count else { return "--" }
        return compactTokenAmount(max(count, 0), badge: true)
    }

    private func compactTokenAmount(
        _ count: Int,
        units: [(scale: Int, suffix: String)] = [(1_000, "K"), (1_000_000, "M"), (1_000_000_000, "B")],
        badge: Bool = false
    ) -> String {
        guard var index = units.lastIndex(where: { count >= $0.scale }) else {
            return badge ? String(count) : tokenCountText(count)
        }
        // Carry a rounded 1,000 K or 10,000 万 into the next unit.
        if index + 1 < units.count {
            let halfStep = units[index].scale / (badge ? 2 : 200)
            if count >= units[index + 1].scale - halfStep { index += 1 }
        }
        let unit = units[index]
        let digits = badge ? (count < 10 * unit.scale ? 1 : 0) : 2
        let step = unit.scale / (digits == 2 ? 100 : digits == 1 ? 10 : 1)
        // Round in whole tokens. Adding half a step to count would overflow near Int.max.
        let rounded = count / step + (count % step >= step / 2 ? 1 : 0)
        let amount = NSDecimalNumber(mantissa: UInt64(rounded), exponent: -Int16(digits), isNegative: false)
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: appLanguage.localeIdentifier)
        formatter.maximumFractionDigits = digits
        formatter.minimumFractionDigits = badge ? 0 : digits
        return (formatter.string(from: amount) ?? amount.stringValue) + unit.suffix
    }

    func displayName(for scale: FloatingSignalScale) -> String {
        switch scale {
        case .compact:
            return text("小", "Small")
        case .standard:
            return text("默认", "Default")
        case .large:
            return text("大", "Large")
        }
    }

    func displayName(for corner: FloatingSignalInfoBadgeCorner) -> String {
        switch corner {
        case .topLeft:
            return text("左上", "Top Left")
        case .topRight:
            return text("右上", "Top Right")
        case .bottomLeft:
            return text("左下", "Bottom Left")
        }
    }

    func displayName(for level: FloatingSignalSoundLevel) -> String {
        switch level {
        case .soft:
            return text("轻", "Soft")
        case .standard:
            return text("标准", "Standard")
        case .loud:
            return text("响", "Loud")
        }
    }

    func displayName(for sound: FloatingSignalCompletionSound) -> String {
        switch sound {
        case .off:
            return text("关闭", "Off")
        case .newZealandCrossing:
            return text("新西兰", "New Zealand")
        case .aiAurora:
            return text("清亮", "Bright")
        case .aiGlow:
            return text("柔和", "Soft")
        case .glassBell:
            return text("玻璃铃", "Glass Bell")
        case .marimba:
            return text("木琴", "Marimba")
        case .bubbles:
            return text("气泡", "Bubbles")
        }
    }

    func displayName(for sound: FloatingSignalWaitingSound) -> String {
        switch sound {
        case .off:
            return text("关闭", "Off")
        case .newZealandCrossing:
            return text("新西兰", "New Zealand")
        case .aiTick:
            return text("短促", "Tick")
        case .aiOrbit:
            return text("圆润", "Round")
        case .woodBlock:
            return text("木击", "Wood Block")
        case .droplet:
            return text("水滴", "Droplet")
        case .softTap:
            return text("轻触", "Soft Tap")
        }
    }

    func displayName(for layout: TrafficSignalLayout) -> String {
        switch layout {
        case .horizontal:
            return text("横向", "Horizontal")
        case .vertical:
            return text("竖向", "Vertical")
        }
    }

    func displayName(for style: TrafficSignalStyle) -> String {
        switch style {
        case .trafficLight:
            return text("经典灯牌", "Classic Lamp")
        case .macOS:
            return text("极简圆点", "Minimal Dots")
        case .singleLamp:
            return text("单灯", "Single Lamp")
        }
    }

    func displayName(for strength: MacOSBreathingStrength) -> String {
        switch strength {
        case .standard:
            return text("弱", "Soft")
        case .pronounced:
            return text("标准", "Standard")
        case .maximum:
            return text("强", "Strong")
        }
    }

    func displayName(for effect: ActiveSignalEffect) -> String {
        switch effect {
        case .greenBreathing:
            return text("绿灯呼吸", "Green breathe")
        case .greenSteady:
            return text("绿灯常亮", "Green steady")
        case .greenSlowFlash:
            return text("绿灯慢闪", "Green slow")
        case .greenFastFlash:
            return text("绿灯快闪", "Green fast")
        case .trafficCycle:
            return text("红黄绿依次亮灯", "R/Y/G sequence")
        }
    }

    func displayName(for speed: SignalEffectSpeed) -> String {
        switch speed {
        case .slow:
            return text("慢", "Slow")
        case .standard:
            return text("标准", "Standard")
        case .fast:
            return text("快", "Fast")
        }
    }

    func displayName(for effect: CompletedSignalEffect) -> String {
        switch effect {
        case .greenPulse:
            return text("绿灯慢闪", "Green slow")
        case .greenSteady:
            return text("绿灯常亮", "Green steady")
        case .yellowPulse:
            return text("黄灯慢闪", "Yellow slow")
        case .yellowSteady:
            return text("黄灯常亮", "Yellow steady")
        case .allSteady:
            return text("三灯全亮", "All steady")
        case .allPulse:
            return text("三灯同步闪", "All flash")
        }
    }

    func displayName(for effect: AlertSignalEffect) -> String {
        switch effect {
        case .pulse:
            return text("慢闪", "Slow flash")
        case .steady:
            return text("常亮", "Steady")
        case .slowFlash:
            return text("慢闪", "Slow flash")
        case .fastFlash:
            return text("快闪", "Fast flash")
        case .breathing:
            return text("呼吸", "Breathe")
        case .trafficCycle:
            return text("红黄绿依次亮灯", "R/Y/G sequence")
        }
    }

    func displayName(for effect: AlertSignalEffect, color: SignalLampColor) -> String {
        if effect == .trafficCycle {
            return text("红黄绿依次亮灯", "R/Y/G sequence")
        }

        let lampName: String
        switch color {
        case .red:
            lampName = text("红灯", "Red")
        case .yellow:
            lampName = text("黄灯", "Yellow")
        case .green:
            lampName = text("绿灯", "Green")
        }

        switch effect {
        case .pulse, .slowFlash:
            return formattedText("%1慢闪", "%1 slow", lampName)
        case .steady:
            return formattedText("%1常亮", "%1 steady", lampName)
        case .fastFlash:
            return formattedText("%1快闪", "%1 fast", lampName)
        case .breathing:
            return formattedText("%1呼吸", "%1 breathe", lampName)
        case .trafficCycle:
            return text("红黄绿依次亮灯", "R/Y/G sequence")
        }
    }

    func friendlyAgentName(_ rawValue: String?) -> String {
        guard let rawValue, !rawValue.isEmpty else { return "Agent" }
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")

        switch normalized {
        case "codex", "codex-desktop", "codex-cli", "codex-ide", "codex-xcode",
             "codex-terminal", "terminal-codex", "codex-tui", "codex-shell",
             "idea-codex", "intellij-codex", "jetbrains-codex", "codex-idea",
             "codex-intellij", "codex-jetbrains", "codex-vscode", "vscode-codex",
             "xcode-codex":
            return "Codex"
        case "claude", "claude-code", "claude-desktop", "claude-cli",
             "claude-terminal", "terminal-claude", "claude-ide",
             "idea-claude", "intellij-claude", "jetbrains-claude":
            return "Claude"
        case "manual":
            return text("手动", "Manual")
        default:
            return rawValue
        }
    }

    func displayName(for scope: SignalLightAgentScope) -> String {
        switch scope {
        case .codex:
            return "Codex"
        case .claude:
            return "Claude"
        case .codexDesktop:
            return text("Codex 桌面版", "Codex Desktop")
        case .codexCLI:
            return text("Codex 终端", "Codex CLI")
        case .codexVSCode:
            return "Codex VS Code"
        case .codexXcode:
            return "Codex Xcode"
        case .codexIDEA:
            return "Codex IDEA"
        case .claudeCode:
            return text("Claude 桌面版", "Claude Desktop")
        case .claudeDesktop:
            return "Claude Desktop"
        case .localScript:
            return text("本地脚本", "Local Script")
        }
    }

    func displayName(for scopes: Set<SignalLightAgentScope>) -> String {
        let selectableScopes = Set(SignalLightAgentScope.selectableCases)
        let normalizedScopes = scopes.intersection(selectableScopes)

        if normalizedScopes.isEmpty {
            return text("选择 Agent", "Select Agent")
        }

        if normalizedScopes == selectableScopes {
            return text("全部 Agent", "All Agents")
        }

        if normalizedScopes == SignalLightAgentScope.codexCases {
            return "Codex"
        }

        if normalizedScopes == SignalLightAgentScope.claudeCases {
            return "Claude"
        }

        if normalizedScopes.count == 1,
           let scope = normalizedScopes.first {
            return displayName(for: scope)
        }

        return formattedText("已选 %1 个", "%1 selected", String(normalizedScopes.count))
    }

    func displayName(for group: SignalLightAgentScopeGroup) -> String {
        switch group {
        case .codex:
            return "Codex"
        case .claude:
            return "Claude"
        case .other:
            return text("其他 Agent", "Other agents")
        }
    }

    func friendlyEventName(_ rawValue: String) -> String {
        if rawValue.hasPrefix("DesktopToolCall:") {
            let toolName = rawValue.dropFirst("DesktopToolCall:".count)
            let step = appLanguage.resolvedLanguage == .english ? "Running step" : text("正在执行步骤", "Running Step")
            return "\(step) \(toolName)"
        }

        switch rawValue {
        case let value where value.hasPrefix("PreToolUse:"):
            return "\(text("正在执行步骤", "Running Step")) \(String(value.dropFirst("PreToolUse:".count)))"
        case let value where value.hasPrefix("PostToolUse:"):
            return "\(text("步骤完成", "Step Done")) \(String(value.dropFirst("PostToolUse:".count)))"
        case let value where value.hasPrefix("PostToolUseFailure:"):
            return "\(text("工具失败", "Tool Failed")) \(String(value.dropFirst("PostToolUseFailure:".count)))"
        case "ConfigChange":
            return text("配置变化", "Config Changed")
        case "CwdChanged":
            return text("目录变化", "Directory Changed")
        case "Elicitation":
            return text("请求输入", "Input Requested")
        case "ElicitationResult":
            return text("输入返回", "Input Returned")
        case "FileChanged":
            return text("文件变化", "File Changed")
        case "InstructionsLoaded":
            return text("指令加载", "Instructions Loaded")
        case "SessionStart":
            return text("开始", "Started")
        case "TaskCreated":
            return text("任务创建", "Task Created")
        case "TaskCompleted":
            return text("任务完成", "Task Completed")
        case "TeammateIdle":
            return text("队友空闲", "Teammate Idle")
        case "UserPromptExpansion":
            return text("扩展任务", "Prompt Expanded")
        case "UserPromptSubmit":
            return text("收到任务", "Prompt Received")
        case "PreToolUse":
            return text("正在执行步骤", "Running Step")
        case "PostToolBatch":
            return text("工具批次完成", "Tool Batch Done")
        case "PostToolUse":
            return text("步骤完成", "Step Done")
        case "PostToolUseFailure":
            return text("工具失败", "Tool Failed")
        case "PreCompact":
            return text("整理上下文", "Compacting")
        case "PostCompact":
            return text("上下文整理完成", "Compacted")
        case "SubagentStart":
            return text("子 Agent 开始", "Subagent Started")
        case "SubagentStop":
            return text("子 Agent 完成", "Subagent Done")
        case "PermissionRequest":
            return text("等待授权", "Waiting for Permission")
        case "PermissionDenied":
            return text("授权被拒绝", "Permission Denied")
        case "Notification":
            return text("通知", "Notification")
        case "Stop":
            return text("完成", "Done")
        case "StopFailure":
            return text("停止失败", "Stop Failed")
        case "WorktreeCreate":
            return text("创建工作区", "Worktree Created")
        case "WorktreeRemove":
            return text("移除工作区", "Worktree Removed")
        case "SessionEnd":
            return text("会话结束", "Session Ended")
        case "ManualSet":
            return text("手动设置", "Manual Set")
        case "DesktopThinking":
            return text("思考中", "Thinking")
        case "DesktopToolDone":
            return text("步骤完成", "Step Done")
        case "DesktopMessage":
            return text("输出中", "Responding")
        case "DesktopTaskStarted":
            return text("思考中", "Thinking")
        case "DesktopActivityHeartbeat":
            return text("活动中", "Active")
        case "DesktopContextCompacted":
            return text("整理上下文", "Compacting Context")
        case "DesktopTaskComplete":
            return text("完成", "Done")
        case "DesktopTurnAborted":
            return text("已取消", "Canceled")
        case "DesktopAppRunning":
            return text("桌面版已打开", "Desktop app open")
        default:
            return rawValue
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
        }
    }
}

struct CodexResetCreditsPresentation: Equatable, Sendable {
    let title: String
    let availableText: String
    let expirySummaryText: String
    let helpText: String
}

private enum AppLocalization {
    static func text(_ english: String, language: AppLanguage, zhHans: String) -> String {
        let language = language.resolvedLanguage
        switch language {
        case .system:
            return english
        case .zhHans:
            return zhHans
        case .english:
            return english
        default:
            if let known = uiText[english]?[language] ?? supplemental[english]?[language] { return known }
            return macMessages[english]?[language] ?? signalNames[english]?[language] ?? english
        }
    }

    static func signalName(_ signal: AgentSignal, language: AppLanguage) -> String {
        let language = language.resolvedLanguage
        if language == .zhHans {
            return signal.displayName
        }

        let english = englishSignalName(signal)
        if language == .english {
            return english
        }
        return signalNames[english]?[language] ?? english
    }

    static func humanAction(_ state: DisplayState, language: AppLanguage) -> String {
        let english: String
        let zhHans: String
        switch state {
        case .ready, .active, .completed:
            english = "No action needed"
            zhHans = "不用处理"
        case .needsReview:
            english = "Review when available"
            zhHans = "有空看一眼"
        case .permission, .blocked:
            english = "Needs action now"
            zhHans = "马上处理"
        case .stale:
            english = "Confirm status"
            zhHans = "确认状态"
        case .paused:
            english = "Monitoring paused"
            zhHans = "监控已暂停"
        }
        return text(english, language: language, zhHans: zhHans)
    }

    static func summary(_ signal: AgentSignal, language: AppLanguage) -> String {
        let language = language.resolvedLanguage
        if language == .zhHans {
            return signal.summary
        }

        let english = englishSignalSummary(signal)
        if language == .english {
            return english
        }
        return signalSummaries[english]?[language] ?? english
    }

    private static func localized(
        zhHant: String,
        ja: String,
        ko: String,
        es: String,
        fr: String,
        de: String,
        pt: String
    ) -> [AppLanguage: String] {
        [
            .zhHant: zhHant,
            .japanese: ja,
            .korean: ko,
            .spanish: es,
            .french: fr,
            .german: de,
            .portuguese: pt
        ]
    }

    private static let uiText: [String: [AppLanguage: String]] = [
        // Usage and quota text shared with the Windows translation extractor.
        "Cost display currency": localized(zhHant: "費用顯示幣別", ja: "費用の表示通貨", ko: "비용 표시 통화", es: "Moneda de los costes", fr: "Devise des coûts", de: "Anzeigewährung für Kosten", pt: "Moeda dos custos"),
        "Today's and past costs use the latest available rate. Account extra usage keeps its billing currency.": localized(zhHant: "今日及過往費用均按最新可用匯率估算。帳號的額外用量沿用帳單幣別。", ja: "今日と過去の費用は最新の為替レートで換算します。アカウントの追加利用分は請求通貨で表示します。", ko: "오늘과 과거 비용은 사용 가능한 최신 환율로 환산합니다. 계정의 추가 사용량은 청구 통화로 표시합니다.", es: "Los costes de hoy y anteriores se calculan con el último tipo de cambio disponible. El uso adicional de la cuenta conserva la moneda de facturación.", fr: "Les coûts actuels et passés sont estimés au dernier taux de change disponible. L’usage supplémentaire du compte reste dans la devise de facturation.", de: "Für heutige und frühere Kosten gilt der letzte verfügbare Wechselkurs. Die Zusatznutzung des Kontos wird in der Rechnungswährung angezeigt.", pt: "Os custos de hoje e dos dias anteriores usam a taxa de câmbio mais recente disponível. O uso extra da conta mantém a moeda de cobrança."),
        "Converted at the ": localized(zhHant: "按 ", ja: "換算に使用した為替レートは ", ko: "적용 환율은 ", es: "Conversión al tipo de cambio del ", fr: "Conversion au taux du ", de: "Umgerechnet zum Kurs vom ", pt: "Conversão pela taxa de câmbio de "),
        " rate": localized(zhHant: " 的匯率換算", ja: " 時点のものです", ko: " 기준입니다", es: ".", fr: ".", de: ".", pt: "."),
        "No ": localized(zhHant: "尚無 ", ja: "換算先の ", ko: "선택한 ", es: "No hay tipo de cambio para ", fr: "Taux indisponible pour ", de: "Kein Wechselkurs für ", pt: "Sem taxa de câmbio para "),
        " rate yet; showing USD": localized(zhHant: " 的匯率，暫以美元顯示", ja: " の為替レートを取得できないため、米ドルで表示します", ko: " 환율이 없어 미국 달러로 표시합니다", es: ". Se muestra en USD.", fr: ". Affichage en USD.", de: ". Anzeige in USD.", pt: ". Valores em USD."),
        "cost ": localized(zhHant: "費用 ", ja: "費用 ", ko: "비용 ", es: "Coste ", fr: "Coût ", de: "Kosten ", pt: "Custo "),
        "calculating…": localized(zhHant: "計算中…", ja: "計算中…", ko: "계산 중…", es: "Calculando…", fr: "Calcul en cours…", de: "Wird berechnet…", pt: "Calculando…"),
        "cost unavailable": localized(zhHant: "費用不明", ja: "費用不明", ko: "비용 정보 없음", es: "Coste no disponible", fr: "Coût indisponible", de: "Kosten unbekannt", pt: "Custo indisponível"),
        "Monitoring is paused. Resume to scan this directory.": localized(zhHant: "監控已暫停。恢復後將掃描此目錄。", ja: "監視を一時停止中です。再開するとこのフォルダをスキャンします。", ko: "모니터링이 일시 중지되었습니다. 재개하면 이 폴더를 스캔합니다.", es: "La supervisión está en pausa. Reanúdala para analizar esta carpeta.", fr: "Surveillance en pause. Reprenez-la pour analyser ce dossier.", de: "Überwachung pausiert. Nach dem Fortsetzen wird dieser Ordner durchsucht.", pt: "Monitoramento pausado. Retome para verificar esta pasta."),
        "Monitoring is paused. Showing the last confirmed usage.": localized(zhHant: "監控已暫停，顯示上次確認的用量。", ja: "監視を一時停止中です。前回確認した使用量を表示しています。", ko: "모니터링이 일시 중지되어 마지막으로 확인한 사용량을 표시합니다.", es: "Supervisión en pausa. Se muestra el último uso confirmado.", fr: "Surveillance en pause. Affichage de la dernière utilisation confirmée.", de: "Überwachung pausiert. Die zuletzt bestätigte Nutzung wird angezeigt.", pt: "Monitoramento pausado. Mostrando o último uso confirmado."),
        "Scanning local sessions; confirmed usage is retained.": localized(zhHant: "正在掃描本機工作階段，已確認的用量會保留。", ja: "ローカルセッションをスキャン中です。確認済みの使用量は保持されます。", ko: "로컬 세션을 스캔하는 중입니다. 확인된 사용량은 유지됩니다.", es: "Analizando las sesiones locales. Se conserva el uso confirmado.", fr: "Analyse des sessions locales en cours. Les données confirmées sont conservées.", de: "Lokale Sitzungen werden durchsucht. Bestätigte Nutzungsdaten bleiben erhalten.", pt: "Verificando as sessões locais. O uso confirmado será mantido."),
        "1 session has conflicting records and is excluded from history; trusted usage is shown.": localized(zhHant: "1 個工作階段的紀錄有衝突，未計入歷史用量。僅顯示已確認的用量。", ja: "1 件のセッションで記録に矛盾があるため、履歴から除外しました。確認済みの使用量のみを表示します。", ko: "세션 1개의 기록이 서로 달라 내역에서 제외했습니다. 확인된 사용량만 표시합니다.", es: "Se ha excluido del historial 1 sesión con registros contradictorios. Solo se muestra el uso confirmado.", fr: "1 session a été exclue de l’historique en raison de données contradictoires. Seule l’utilisation confirmée est affichée.", de: "1 Sitzung mit widersprüchlichen Einträgen wurde aus dem Verlauf ausgeschlossen. Nur bestätigte Nutzungsdaten werden angezeigt.", pt: "1 sessão foi excluída do histórico por ter registros conflitantes. Apenas o uso confirmado é exibido."),
        "%1 sessions have conflicting records and are excluded from history; trusted usage is shown.": localized(zhHant: "%1 個工作階段的紀錄有衝突，未計入歷史用量。僅顯示已確認的用量。", ja: "%1 件のセッションで記録に矛盾があるため、履歴から除外しました。確認済みの使用量のみを表示します。", ko: "세션 %1개의 기록이 서로 달라 내역에서 제외했습니다. 확인된 사용량만 표시합니다.", es: "Se han excluido del historial %1 sesiones con registros contradictorios. Solo se muestra el uso confirmado.", fr: "%1 sessions ont été exclues de l’historique en raison de données contradictoires. Seule l’utilisation confirmée est affichée.", de: "%1 Sitzungen mit widersprüchlichen Einträgen wurden aus dem Verlauf ausgeschlossen. Nur bestätigte Nutzungsdaten werden angezeigt.", pt: "%1 sessões foram excluídas do histórico por terem registros conflitantes. Apenas o uso confirmado é exibido."),
        "Extra usage · Used ": localized(zhHant: "額外用量 · 已用 ", ja: "追加利用 · 使用済み ", ko: "추가 사용량 · 사용액 ", es: "Uso adicional · Consumido ", fr: "Usage supplémentaire · Montant utilisé ", de: "Zusatznutzung · Verbraucht ", pt: "Uso extra · Usado "),
        " · Monthly limit ": localized(zhHant: " · 每月上限 ", ja: " · 月間上限 ", ko: " · 월 한도 ", es: " · Límite mensual ", fr: " · Plafond mensuel ", de: " · Monatslimit ", pt: " · Limite mensal "),
        "Prepaid balance ": localized(zhHant: "預付餘額 ", ja: "前払い残高 ", ko: "선불 잔액 ", es: "Saldo de prepago ", fr: "Solde prépayé ", de: "Prepaid-Guthaben ", pt: "Saldo pré-pago "),
        "Cloud credits · ": localized(zhHant: "雲端額度 · ", ja: "クラウドクレジット · ", ko: "클라우드 크레딧 · ", es: "Créditos en la nube · ", fr: "Crédits cloud · ", de: "Cloud-Guthaben · ", pt: "Créditos na nuvem · "),
        "Renews ": localized(zhHant: "續訂日期 ", ja: "更新日 ", ko: "갱신일 ", es: "Renovación ", fr: "Renouvellement ", de: "Verlängerung ", pt: "Renovação "),
        "Opus · 7 days": localized(zhHant: "Opus · 7 天", ja: "Opus · 7日間", ko: "Opus · 7일", es: "Opus · 7 días", fr: "Opus · 7 jours", de: "Opus · 7 Tage", pt: "Opus · 7 dias"),
        "Sonnet · 7 days": localized(zhHant: "Sonnet · 7 天", ja: "Sonnet · 7日間", ko: "Sonnet · 7일", es: "Sonnet · 7 días", fr: "Sonnet · 7 jours", de: "Sonnet · 7 Tage", pt: "Sonnet · 7 dias"),
        "OAuth Apps · 7 days": localized(zhHant: "OAuth Apps · 7 天", ja: "OAuth Apps · 7日間", ko: "OAuth Apps · 7일", es: "OAuth Apps · 7 días", fr: "OAuth Apps · 7 jours", de: "OAuth Apps · 7 Tage", pt: "OAuth Apps · 7 dias"),
        "Daily Routines": localized(zhHant: "日常任務", ja: "日常タスク", ko: "일상 작업", es: "Rutinas diarias", fr: "Routines quotidiennes", de: "Tägliche Routinen", pt: "Rotinas diárias"),
        "The sign-in just changed; retrying shortly.": localized(zhHant: "登入資訊剛變更，稍後將重試。", ja: "ログイン情報が変更されました。まもなく再試行します。", ko: "로그인 정보가 변경되었습니다. 잠시 후 다시 시도합니다.", es: "El inicio de sesión ha cambiado. Se volverá a intentar en breve.", fr: "La connexion a changé. Nouvelle tentative dans un instant.", de: "Die Anmeldung hat sich geändert. Ein neuer Versuch folgt in Kürze.", pt: "O login mudou. Uma nova tentativa será feita em breve."),
        "The account returned no limits.": localized(zhHant: "此帳號未傳回額度資訊。", ja: "このアカウントの利用上限を取得できませんでした。", ko: "계정에서 한도 정보를 반환하지 않았습니다.", es: "La cuenta no devolvió información sobre los límites.", fr: "Le compte n’a fourni aucune information sur les limites.", de: "Das Konto hat keine Angaben zu den Limits geliefert.", pt: "A conta não retornou informações sobre os limites."),
        "Network unavailable; retrying later.": localized(zhHant: "網路無法使用，稍後將重試。", ja: "ネットワークに接続できません。後ほど再試行します。", ko: "네트워크를 사용할 수 없습니다. 잠시 후 다시 시도합니다.", es: "Red no disponible. Se volverá a intentar más tarde.", fr: "Réseau indisponible. Nouvelle tentative ultérieure.", de: "Netzwerk nicht verfügbar. Ein neuer Versuch folgt später.", pt: "Rede indisponível. Uma nova tentativa será feita mais tarde."),
        "Server returned ": localized(zhHant: "伺服器傳回 ", ja: "サーバーの応答 ", ko: "서버 응답 ", es: "Respuesta del servidor ", fr: "Réponse du serveur ", de: "Serverantwort ", pt: "Resposta do servidor "),
        "Previous snapshot · ": localized(zhHant: "上次讀取結果 · ", ja: "前回の結果 · ", ko: "이전 결과 · ", es: "Último resultado · ", fr: "Dernier résultat · ", de: "Letztes Ergebnis · ", pt: "Último resultado · "),
        "Rate limited; retrying at ": localized(zhHant: "請求過於頻繁，重試時間 ", ja: "リクエスト制限に達しました。再試行時刻 ", ko: "요청 한도에 도달했습니다. 재시도 시각 ", es: "Demasiadas solicitudes. Próximo intento a las ", fr: "Trop de requêtes. Nouvel essai à ", de: "Zu viele Anfragen. Nächster Versuch um ", pt: "Muitas solicitações. Nova tentativa às "),
        "Claude returned data that could not be read.": localized(zhHant: "無法讀取 Claude 傳回的資料。", ja: "Claude の応答データを読み取れませんでした。", ko: "Claude가 반환한 데이터를 읽을 수 없습니다.", es: "No se pudieron leer los datos devueltos por Claude.", fr: "Les données renvoyées par Claude sont illisibles.", de: "Die von Claude zurückgegebenen Daten konnten nicht gelesen werden.", pt: "Não foi possível ler os dados retornados pelo Claude."),
        "Allow reading the Claude Code credentials first.": localized(zhHant: "請先允許讀取 Claude Code 憑證。", ja: "先に Claude Code の認証情報の読み取りを許可してください。", ko: "먼저 Claude Code 인증 정보 읽기를 허용하세요.", es: "Primero permite leer las credenciales de Claude Code.", fr: "Autorisez d’abord la lecture des identifiants Claude Code.", de: "Erlaube zuerst das Lesen der Claude-Code-Anmeldedaten.", pt: "Primeiro, permita a leitura das credenciais do Claude Code."),
        "No Claude Code sign-in (.credentials.json). Sign in with Claude Code first.": localized(zhHant: "找不到 Claude Code 登入資訊（.credentials.json）。請先登入 Claude Code。", ja: "Claude Code のログイン情報（.credentials.json）がありません。先に Claude Code にログインしてください。", ko: "Claude Code 로그인 정보(.credentials.json)가 없습니다. 먼저 Claude Code에 로그인하세요.", es: "No se encontró el inicio de sesión de Claude Code (.credentials.json). Inicia sesión en Claude Code.", fr: "Connexion Claude Code introuvable (.credentials.json). Connectez-vous d’abord à Claude Code.", de: "Keine Anmeldung für Claude Code gefunden (.credentials.json). Melde dich zuerst bei Claude Code an.", pt: "Login do Claude Code não encontrado (.credentials.json). Entre primeiro no Claude Code."),
        "Paste the claude.ai sessionKey.": localized(zhHant: "請貼上 claude.ai 的 sessionKey。", ja: "claude.ai の sessionKey を貼り付けてください。", ko: "claude.ai의 sessionKey를 붙여넣으세요.", es: "Pega la sessionKey de claude.ai.", fr: "Collez la sessionKey de claude.ai.", de: "Füge den sessionKey von claude.ai ein.", pt: "Cole a sessionKey do claude.ai."),
        "Claude sign-in expired. Sign in again.": localized(zhHant: "Claude 登入已過期，請重新登入。", ja: "Claude のログイン期限が切れました。再度ログインしてください。", ko: "Claude 로그인이 만료되었습니다. 다시 로그인하세요.", es: "La sesión de Claude ha caducado. Vuelve a iniciar sesión.", fr: "La session Claude a expiré. Reconnectez-vous.", de: "Die Claude-Anmeldung ist abgelaufen. Melde dich erneut an.", pt: "A sessão do Claude expirou. Entre novamente."),
        "Claude refused the request (403).": localized(zhHant: "Claude 拒絕了請求（403）。", ja: "Claude がリクエストを拒否しました（403）。", ko: "Claude가 요청을 거부했습니다(403).", es: "Claude rechazó la solicitud (403).", fr: "Claude a refusé la requête (403).", de: "Claude hat die Anfrage abgelehnt (403).", pt: "O Claude recusou a solicitação (403)."),
        "claude.ai asked for a browser check. Open claude.ai in a browser, then paste the sessionKey again.": localized(zhHant: "claude.ai 需要瀏覽器驗證。請在瀏覽器開啟 claude.ai，再重新貼上 sessionKey。", ja: "claude.ai でブラウザ認証が必要です。ブラウザで claude.ai を開き、sessionKey をもう一度貼り付けてください。", ko: "claude.ai에서 브라우저 확인을 요청했습니다. 브라우저에서 claude.ai를 열고 sessionKey를 다시 붙여넣으세요.", es: "claude.ai requiere una verificación en el navegador. Abre claude.ai en el navegador y vuelve a pegar la sessionKey.", fr: "claude.ai demande une vérification dans le navigateur. Ouvrez claude.ai dans un navigateur, puis recollez la sessionKey.", de: "claude.ai verlangt eine Browserprüfung. Öffne claude.ai im Browser und füge den sessionKey erneut ein.", pt: "O claude.ai pediu uma verificação no navegador. Abra o claude.ai no navegador e cole a sessionKey novamente."),
        "Choose an organization.": localized(zhHant: "請選擇組織。", ja: "組織を選択してください。", ko: "조직을 선택하세요.", es: "Elige una organización.", fr: "Choisissez une organisation.", de: "Wähle eine Organisation aus.", pt: "Escolha uma organização."),
        "Quota": localized(zhHant: "額度角標", ja: "利用枠バッジ", ko: "한도 배지", es: "Indicador de cuota", fr: "Badge de quota", de: "Kontingentanzeige", pt: "Indicador de cota"),
        "Tokens": localized(zhHant: "Token 角標", ja: "トークンバッジ", ko: "토큰 배지", es: "Indicador de tokens", fr: "Badge de tokens", de: "Tokenanzeige", pt: "Indicador de tokens"),
        "Shows the agent's remaining quota; -- when the chosen window is unavailable. Click to switch window.": localized(zhHant: "顯示 Agent 剩餘額度百分比。所選週期不可用時顯示 --，按一下可切換週期。", ja: "エージェントの残り利用枠をパーセントで表示します。選択期間の値がない場合は -- を表示します。クリックで期間を切り替えます。", ko: "에이전트의 남은 한도를 백분율로 표시합니다. 선택한 기간의 값이 없으면 --가 표시됩니다. 클릭하면 기간을 전환합니다.", es: "Muestra el porcentaje de cuota restante. Si el periodo no está disponible, aparece --. Haz clic para cambiar de periodo.", fr: "Affiche le pourcentage de quota restant. Si la période est indisponible, -- s’affiche. Cliquez pour changer de période.", de: "Zeigt das verbleibende Kontingent in Prozent an. Ist der Zeitraum nicht verfügbar, erscheint --. Zum Wechseln klicken.", pt: "Mostra a porcentagem de cota restante. Se o período não estiver disponível, aparece --. Clique para trocar de período."),
        "Shows today's or 30-day token use with K/M/B units.": localized(zhHant: "顯示今日或近 30 天的 Token 用量，單位會自動調整。", ja: "今日または過去 30 日間のトークン使用量を K/M/B 単位で表示します。", ko: "오늘 또는 최근 30일의 토큰 사용량을 K/M/B 단위로 표시합니다.", es: "Muestra los tokens de hoy o de los últimos 30 días en unidades K/M/B.", fr: "Affiche les tokens utilisés aujourd’hui ou sur 30 jours en unités K/M/B.", de: "Zeigt den Tokenverbrauch von heute oder der letzten 30 Tage in K/M/B an.", pt: "Mostra o uso de tokens de hoje ou dos últimos 30 dias em unidades K/M/B."),
        "General": localized(zhHant: "一般", ja: "一般", ko: "일반", es: "General", fr: "Général", de: "Allgemein", pt: "Geral"),
        "Activity": localized(zhHant: "執行", ja: "実行", ko: "활동", es: "Actividad", fr: "Activité", de: "Aktivität", pt: "Atividade"),
        "Overview": localized(zhHant: "概覽", ja: "概要", ko: "개요", es: "Resumen", fr: "Aperçu", de: "Übersicht", pt: "Visão geral"),
        "Usage": localized(zhHant: "用量", ja: "使用量", ko: "사용량", es: "Uso", fr: "Consommation", de: "Nutzung", pt: "Uso"),
        "Debug": localized(zhHant: "偵錯", ja: "デバッグ", ko: "디버그", es: "Depuración", fr: "Débogage", de: "Debugging", pt: "Depuração"),
        "Usage provider": localized(zhHant: "用量平台", ja: "利用サービス", ko: "사용량 서비스", es: "Proveedor de uso", fr: "Service suivi", de: "Anbieter", pt: "Provedor de uso"),
        "Refresh usage": localized(zhHant: "重新整理用量", ja: "使用量を更新", ko: "사용량 새로 고침", es: "Actualizar uso", fr: "Actualiser la consommation", de: "Nutzung aktualisieren", pt: "Atualizar uso"),
        "Usage & account settings…": localized(zhHant: "用量與帳號設定…", ja: "使用量とアカウントの設定…", ko: "사용량 및 계정 설정…", es: "Ajustes de uso y cuenta…", fr: "Utilisation et compte…", de: "Nutzung und Konto…", pt: "Uso e conta…"),
        "Today": localized(zhHant: "今日", ja: "今日", ko: "오늘", es: "Hoy", fr: "Aujourd’hui", de: "Heute", pt: "Hoje"),
        "30 days": localized(zhHant: "近 30 天", ja: "過去30日", ko: "최근 30일", es: "30 días", fr: "30 jours", de: "30 Tage", pt: "30 dias"),
        "Last 30 days": localized(zhHant: "近 30 天", ja: "過去30日", ko: "최근 30일", es: "Últimos 30 días", fr: "30 derniers jours", de: "Letzte 30 Tage", pt: "Últimos 30 dias"),
        "Today · This Mac": localized(zhHant: "今日 · 本機", ja: "今日 · このMac", ko: "오늘 · 이 Mac", es: "Hoy · Este Mac", fr: "Aujourd’hui · Ce Mac", de: "Heute · Dieser Mac", pt: "Hoje · Este Mac"),
        "Last 30 days · This Mac": localized(zhHant: "近 30 天 · 本機", ja: "過去30日 · このMac", ko: "최근 30일 · 이 Mac", es: "30 días · Este Mac", fr: "30 jours · Ce Mac", de: "30 Tage · Dieser Mac", pt: "30 dias · Este Mac"),
        "Today's tokens": localized(zhHant: "今日 Token", ja: "今日のトークン", ko: "오늘 토큰", es: "Tokens de hoy", fr: "Tokens du jour", de: "Token heute", pt: "Tokens de hoje"),
        "30-day tokens": localized(zhHant: "近 30 天 Token", ja: "30日間のトークン", ko: "30일 토큰", es: "Tokens en 30 días", fr: "Tokens sur 30 jours", de: "Token in 30 Tagen", pt: "Tokens em 30 dias"),
        "30-day cost": localized(zhHant: "近 30 天費用", ja: "30日間の費用", ko: "30일 비용", es: "Coste en 30 días", fr: "Coût sur 30 jours", de: "Kosten in 30 Tagen", pt: "Custo em 30 dias"),
        "Token Usage": localized(zhHant: "Token 用量", ja: "トークン使用量", ko: "토큰 사용량", es: "Uso de tokens", fr: "Consommation de tokens", de: "Tokenverbrauch", pt: "Uso de tokens"),
        "Local Token Usage": localized(zhHant: "本機 Token 用量", ja: "この端末のトークン使用量", ko: "로컬 토큰 사용량", es: "Uso local de tokens", fr: "Tokens en local", de: "Lokaler Tokenverbrauch", pt: "Uso local de tokens"),
        "Hover for daily tokens and cost": localized(zhHant: "移至圖表上查看每日用量和費用", ja: "グラフにポインタを合わせて日別の使用量と費用を確認", ko: "그래프에 마우스를 올려 날짜별 토큰과 비용 확인", es: "Pasa el cursor para ver tokens y coste diarios", fr: "Survolez pour voir les tokens et le coût par jour", de: "Für Tageswerte mit der Maus darüberfahren", pt: "Passe o cursor para ver tokens e custo por dia"),
        "Account": localized(zhHant: "帳號", ja: "アカウント", ko: "계정", es: "Cuenta", fr: "Compte", de: "Konto", pt: "Conta"),
        "Sign in": localized(zhHant: "登入", ja: "ログイン", ko: "로그인", es: "Acceder", fr: "Connexion", de: "Anmelden", pt: "Entrar"),
        "Switch": localized(zhHant: "切換", ja: "切り替え", ko: "전환", es: "Cambiar", fr: "Changer", de: "Wechseln", pt: "Trocar"),
        "Details": localized(zhHant: "詳細資料", ja: "詳細", ko: "세부 정보", es: "Detalles", fr: "Détails", de: "Details", pt: "Detalhes"),
        "%1 hour": localized(zhHant: "%1 小時", ja: "%1時間", ko: "%1시간", es: "%1 hora", fr: "%1 heure", de: "%1 Stunde", pt: "%1 hora"),
        "%1 hours": localized(zhHant: "%1 小時", ja: "%1時間", ko: "%1시간", es: "%1 horas", fr: "%1 heures", de: "%1 Stunden", pt: "%1 horas"),
        "%1 minute": localized(zhHant: "%1 分鐘", ja: "%1分", ko: "%1분", es: "%1 minuto", fr: "%1 minute", de: "%1 Minute", pt: "%1 minuto"),
        "%1 minutes": localized(zhHant: "%1 分鐘", ja: "%1分", ko: "%1분", es: "%1 minutos", fr: "%1 minutes", de: "%1 Minuten", pt: "%1 minutos"),
        "%1d": localized(zhHant: "%1 天", ja: "%1日間", ko: "%1일", es: "%1 d", fr: "%1 j", de: "%1 T.", pt: "%1 d"),
        "5 hours": localized(zhHant: "5 小時", ja: "5時間", ko: "5시간", es: "5 horas", fr: "5 heures", de: "5 Stunden", pt: "5 horas"),
        "7 days": localized(zhHant: "7 天", ja: "7日間", ko: "7일", es: "7 días", fr: "7 jours", de: "7 Tage", pt: "7 dias"),
        "1 week": localized(zhHant: "一週", ja: "1週間", ko: "1주", es: "1 semana", fr: "1 semaine", de: "1 Woche", pt: "1 semana"),
        "Quota history & notifications": localized(zhHant: "額度記錄與通知", ja: "利用枠の履歴と通知", ko: "할당량 기록 및 알림", es: "Historial de cuota y avisos", fr: "Historique des quotas et alertes", de: "Kontingentverlauf und Hinweise", pt: "Histórico de cota e alertas"),
        "Claude quota": localized(zhHant: "Claude 額度", ja: "Claude の利用枠", ko: "Claude 할당량", es: "Cuota de Claude", fr: "Quota Claude", de: "Claude-Kontingent", pt: "Cota do Claude"),
        "Updated ": localized(zhHant: "更新 ", ja: "更新 ", ko: "업데이트 ", es: "Actualizado ", fr: "Mis à jour ", de: "Aktualisiert ", pt: "Atualizado "),
        "Resets ": localized(zhHant: "重設 ", ja: "リセット ", ko: "초기화 ", es: "Reinicio ", fr: "Réinitialisation ", de: "Zurücksetzung ", pt: "Redefinição "),
        " · Left ": localized(zhHant: " · 剩餘 ", ja: " · 残り ", ko: " · 남음 ", es: " · Queda ", fr: " · Reste ", de: " · Verfügbar ", pt: " · Restam "),
        "Hover over a bar to view details": localized(zhHant: "移至長條上查看詳細資料", ja: "棒にポインタを合わせて詳細を表示", ko: "막대에 마우스를 올려 세부 정보 확인", es: "Pasa el cursor sobre una barra para ver los detalles", fr: "Survolez une barre pour voir les détails", de: "Für Details mit der Maus über einen Balken fahren", pt: "Passe o cursor sobre uma barra para ver detalhes"),
        "Top model: ": localized(zhHant: "最常用模型 ", ja: "最多使用モデル ", ko: "가장 많이 쓴 모델 ", es: "Modelo más usado ", fr: "Modèle principal ", de: "Häufigstes Modell ", pt: "Modelo mais usado "),
        "Signed in": localized(zhHant: "已登入", ja: "ログイン済み", ko: "로그인됨", es: "Sesión iniciada", fr: "Connecté", de: "Angemeldet", pt: "Sessão iniciada"),
        "Not signed in": localized(zhHant: "未登入", ja: "未ログイン", ko: "로그인 안 됨", es: "Sin iniciar sesión", fr: "Non connecté", de: "Abgemeldet", pt: "Sessão não iniciada"),
        "Add Account": localized(zhHant: "新增帳號", ja: "アカウント追加", ko: "계정 추가", es: "Añadir cuenta", fr: "Ajouter un compte", de: "Konto hinzufügen", pt: "Adicionar conta"),
        "Save Current": localized(zhHant: "儲存目前帳號", ja: "現在のアカウントを保存", ko: "현재 계정 저장", es: "Guardar actual", fr: "Enregistrer ce compte", de: "Aktuelles sichern", pt: "Salvar atual"),
        "Remove Account": localized(zhHant: "移除帳號", ja: "アカウントを削除", ko: "계정 제거", es: "Quitar cuenta", fr: "Retirer le compte", de: "Konto entfernen", pt: "Remover conta"),
        "No verified quota": localized(zhHant: "尚無已驗證的額度", ja: "確認済みの利用枠なし", ko: "확인된 할당량 없음", es: "Sin cuota verificada", fr: "Aucun quota vérifié", de: "Kein bestätigtes Kontingent", pt: "Nenhuma cota verificada"),
        "Unavailable": localized(zhHant: "暫無資料", ja: "データなし", ko: "데이터 없음", es: "Sin datos", fr: "Indisponible", de: "Keine Daten", pt: "Sem dados"),
        "Switch account": localized(zhHant: "切換帳號", ja: "アカウント切り替え", ko: "계정 전환", es: "Cambiar de cuenta", fr: "Changer de compte", de: "Konto wechseln", pt: "Trocar conta"),
        "Signed in to Codex": localized(zhHant: "已登入 Codex", ja: "Codex にログイン済み", ko: "Codex 로그인됨", es: "Sesión de Codex iniciada", fr: "Connecté à Codex", de: "Bei Codex angemeldet", pt: "Sessão do Codex iniciada"),
        "Not signed in to Codex": localized(zhHant: "未登入 Codex", ja: "Codex に未ログイン", ko: "Codex 로그인 안 됨", es: "Sin sesión en Codex", fr: "Non connecté à Codex", de: "Bei Codex abgemeldet", pt: "Sem sessão no Codex"),
        "Fast + Ultra": localized(zhHant: "加速", ja: "高速", ko: "가속", es: "Acelerado", fr: "Accéléré", de: "Beschleunigt", pt: "Acelerado"),
        "Std": localized(zhHant: "標準", ja: "標準", ko: "표준", es: "Estándar", fr: "Standard", de: "Standard", pt: "Padrão"),
        "Cancel Sign-in": localized(zhHant: "取消登入", ja: "ログインを中止", ko: "로그인 취소", es: "Cancelar acceso", fr: "Annuler la connexion", de: "Anmeldung abbrechen", pt: "Cancelar acesso"),
        "Show Others While Idle": localized(zhHant: "閒置時顯示其他 Agent", ja: "待機中は他の Agent を表示", ko: "대기 시 다른 에이전트 표시", es: "Mostrar otros en reposo", fr: "Afficher les autres au repos", de: "Bei Leerlauf andere anzeigen", pt: "Mostrar outros quando ocioso"),
        "Local Script": localized(zhHant: "本機指令碼", ja: "ローカルスクリプト", ko: "로컬 스크립트", es: "Script local", fr: "Script local", de: "Lokales Skript", pt: "Script local"),
        "Account not read": localized(zhHant: "尚未讀取帳號", ja: "アカウント未取得", ko: "계정 미확인", es: "Cuenta sin consultar", fr: "Compte non consulté", de: "Konto nicht abgerufen", pt: "Conta não consultada"),
        "Claude account": localized(zhHant: "Claude 帳號", ja: "Claude アカウント", ko: "Claude 계정", es: "Cuenta de Claude", fr: "Compte Claude", de: "Claude-Konto", pt: "Conta do Claude"),
        "Previous snapshot": localized(zhHant: "上次讀取結果", ja: "前回の結果", ko: "이전 결과", es: "Último resultado", fr: "Dernier résultat", de: "Letztes Ergebnis", pt: "Último resultado"),
        "This Mac · Estimated cost, not a subscription bill": localized(zhHant: "本機 · 費用為估算值，訂閱費另計", ja: "このMac · 概算費用。サブスクリプション料金は別です", ko: "이 Mac · 예상 비용이며 구독료는 별도입니다", es: "Este Mac · Coste estimado, suscripción aparte", fr: "Ce Mac · Coût estimé, abonnement à part", de: "Dieser Mac · Schätzung, Abo separat", pt: "Este Mac · Custo estimado, assinatura à parte"),
        "This PC · Estimated cost, not a subscription bill": localized(zhHant: "本機 · 費用為估算值，訂閱費另計", ja: "このPC · 概算費用。サブスクリプション料金は別です", ko: "이 PC · 예상 비용이며 구독료는 별도입니다", es: "Este PC · Coste estimado, suscripción aparte", fr: "Ce PC · Coût estimé, abonnement à part", de: "Dieser PC · Schätzung, Abo separat", pt: "Este PC · Custo estimado, assinatura à parte"),
        "Account & quota: demo data": localized(zhHant: "帳號與額度為示範資料", ja: "アカウントと利用枠はデモデータです", ko: "계정 및 할당량은 데모 데이터입니다", es: "Cuenta y cuota de ejemplo", fr: "Compte et quota de démonstration", de: "Konto und Kontingent sind Beispieldaten", pt: "Conta e cota de demonstração"),
        "Confirm Remove?": localized(zhHant: "確定移除？", ja: "削除しますか？", ko: "삭제할까요?", es: "¿Quitar?", fr: "Retirer ?", de: "Entfernen?", pt: "Remover?"),
        "Data source": localized(zhHant: "資料來源", ja: "データソース", ko: "데이터 출처", es: "Fuente de datos", fr: "Source des données", de: "Datenquelle", pt: "Fonte dos dados"),
        "Automatic tries a pasted cookie, then the Codex sign-in; OAuth API uses the sign-in only.": localized(zhHant: "自動模式會先嘗試貼上的 Cookie，再使用 Codex 登入資訊。OAuth API 僅使用 Codex 登入資訊。", ja: "自動では貼り付けた Cookie を先に試し、次に Codex のログイン情報を使います。OAuth API では Codex のログイン情報のみを使います。", ko: "자동 모드는 붙여넣은 쿠키를 먼저 시도한 뒤 Codex 로그인 정보를 사용합니다. OAuth API는 Codex 로그인 정보만 사용합니다.", es: "El modo automático prueba primero la cookie pegada y luego el inicio de sesión de Codex. La API de OAuth solo usa el inicio de sesión de Codex.", fr: "Le mode automatique essaie le cookie collé puis la connexion à Codex. L’API OAuth utilise uniquement la connexion à Codex.", de: "Im Automatikmodus wird zuerst das eingefügte Cookie und dann die Codex-Anmeldung verwendet. Die OAuth API nutzt nur die Codex-Anmeldung.", pt: "O modo automático tenta usar o cookie colado e depois o login do Codex. A API OAuth usa apenas o login do Codex."),
        "Automatic": localized(zhHant: "自動", ja: "自動", ko: "자동", es: "Auto", fr: "Auto", de: "Auto", pt: "Auto"),
        "Optional: paste the chatgpt.com Cookie header. Used only for chatgpt.com's usage endpoint when its email matches the Codex sign-in; stored encrypted on this PC.": localized(zhHant: "可選擇貼上 chatgpt.com 的 Cookie 標頭。僅在電子郵件與 Codex 登入帳號相符時，用於查詢 chatgpt.com 的用量。Cookie 會加密儲存在這部電腦上。", ja: "任意で chatgpt.com の Cookie ヘッダーを貼り付けます。メールアドレスが Codex のログイン先と一致する場合に限り、chatgpt.com の使用量取得にのみ使います。この PC に暗号化して保存します。", ko: "원하는 경우 chatgpt.com의 Cookie 헤더를 붙여넣으세요. 이메일이 Codex 로그인 계정과 일치할 때만 chatgpt.com의 사용량 조회에 사용하며, 이 PC에 암호화해 저장합니다.", es: "Opcionalmente, pega la cabecera Cookie de chatgpt.com. Se usa solo para consultar el uso en chatgpt.com si el correo coincide con el de Codex. Se guarda cifrada en este PC.", fr: "Vous pouvez coller l’en-tête Cookie de chatgpt.com. Il sert uniquement à consulter la consommation sur chatgpt.com si l’adresse e-mail correspond à celle du compte Codex. Il est chiffré et stocké sur ce PC.", de: "Optional den Cookie-Header von chatgpt.com einfügen. Er wird nur zur Nutzungsabfrage bei chatgpt.com verwendet, wenn die E-Mail-Adresse mit der Codex-Anmeldung übereinstimmt. Er wird verschlüsselt auf diesem PC gespeichert.", pt: "Se quiser, cole o cabeçalho Cookie de chatgpt.com. Ele só é usado para consultar o uso em chatgpt.com se o e-mail coincidir com o do login do Codex. É armazenado com criptografia neste PC."),
        "Saved; paste a new cookie to replace it": localized(zhHant: "已儲存。貼上新 Cookie 即可取代", ja: "保存済み。新しい Cookie を貼り付けて置き換えます", ko: "저장됨. 새 쿠키를 붙여넣으면 교체됩니다", es: "Guardada. Pega otra cookie para sustituirla", fr: "Enregistré. Collez un autre cookie pour le remplacer", de: "Gespeichert. Zum Ersetzen neues Cookie einfügen", pt: "Salvo. Cole outro cookie para substituí-lo"),
        "Paste the Cookie header or a curl command": localized(zhHant: "貼上 Cookie 標頭或 curl 指令", ja: "Cookie ヘッダーか curl コマンドを貼り付ける", ko: "Cookie 헤더 또는 curl 명령 붙여넣기", es: "Pega la cabecera Cookie o un comando curl", fr: "Collez l’en-tête Cookie ou une commande curl", de: "Cookie-Header oder curl-Befehl einfügen", pt: "Cole o cabeçalho Cookie ou um comando curl"),
        "Save": localized(zhHant: "儲存", ja: "保存", ko: "저장", es: "Guardar", fr: "Enregistrer", de: "Speichern", pt: "Salvar"),
        "Clear": localized(zhHant: "清除", ja: "消去", ko: "지우기", es: "Borrar", fr: "Effacer", de: "Löschen", pt: "Limpar"),
        "Could not save or clear the cookie. Check the input and storage permissions.": localized(zhHant: "無法儲存或清除 Cookie。請檢查輸入內容和儲存權限。", ja: "Cookie を保存または消去できません。入力内容と保存先の権限を確認してください。", ko: "쿠키를 저장하거나 지울 수 없습니다. 입력 내용과 저장 권한을 확인하세요.", es: "No se pudo guardar o borrar la cookie. Comprueba los datos y los permisos de almacenamiento.", fr: "Impossible d’enregistrer ou d’effacer le cookie. Vérifiez la saisie et les autorisations de stockage.", de: "Cookie konnte nicht gespeichert oder gelöscht werden. Eingabe und Speicherberechtigungen prüfen.", pt: "Não foi possível salvar ou apagar o cookie. Confira os dados e as permissões de armazenamento."),
        "Reading…": localized(zhHant: "讀取中…", ja: "読み込み中…", ko: "읽는 중…", es: "Leyendo…", fr: "Lecture…", de: "Wird gelesen…", pt: "Lendo…"),
        "Limit Reset Credits": localized(zhHant: "額度重設次數", ja: "利用枠のリセット回数", ko: "할당량 초기화 횟수", es: "Reinicios de cuota disponibles", fr: "Réinitialisations de quota disponibles", de: "Verfügbare Kontingent-Resets", pt: "Redefinições de cota disponíveis"),
        "Reading the quota needs the Claude Code sign-in (.credentials.json, read-only, never refreshed or rewritten). The token is sent only to api.anthropic.com.": localized(zhHant: "查詢額度時需要唯讀存取 Claude Code 登入檔 .credentials.json，不會更新或改寫檔案。權杖只會傳送至 api.anthropic.com。", ja: "利用枠の取得には Claude Code のログイン情報（.credentials.json）の読み取りが必要です。読み取り専用で、更新も書き換えもしません。トークンは api.anthropic.com にのみ送信します。", ko: "할당량을 조회하려면 Claude Code 로그인 정보(.credentials.json)를 읽어야 합니다. 읽기 전용으로 접근하며 갱신하거나 덮어쓰지 않습니다. 토큰은 api.anthropic.com에만 전송됩니다.", es: "Para consultar la cuota se necesitan los datos de acceso a Claude Code (.credentials.json). Solo se leen, sin renovarlos ni reescribirlos. El token solo se envía a api.anthropic.com.", fr: "La consultation du quota nécessite les identifiants Claude Code (.credentials.json). Ils sont en lecture seule, sans renouvellement ni réécriture. Le jeton est envoyé uniquement à api.anthropic.com.", de: "Für die Kontingentabfrage werden die Claude Code-Anmeldedaten (.credentials.json) nur gelesen, nie erneuert oder überschrieben. Das Token wird ausschließlich an api.anthropic.com gesendet.", pt: "Para consultar a cota, é preciso ler os dados de login do Claude Code (.credentials.json). O acesso é somente leitura, sem renovar ou regravar os dados. O token só é enviado a api.anthropic.com."),
        "Allow Reading Claude Code Credentials": localized(zhHant: "允許讀取 Claude Code 憑證", ja: "Claude Code の認証情報の読み取りを許可", ko: "Claude Code 인증 정보 읽기 허용", es: "Permitir leer credenciales de Claude Code", fr: "Autoriser la lecture des identifiants Claude Code", de: "Lesen der Claude Code-Anmeldedaten erlauben", pt: "Permitir leitura das credenciais do Claude Code"),
        "Saved; paste a new sessionKey to replace it": localized(zhHant: "已儲存。貼上新的 sessionKey 即可取代", ja: "保存済み。新しい sessionKey を貼り付けて置き換えます", ko: "저장됨. 새 sessionKey를 붙여넣으면 교체됩니다", es: "Guardada. Pega otra sessionKey para sustituirla", fr: "Enregistrée. Collez une autre sessionKey pour la remplacer", de: "Gespeichert. Zum Ersetzen neue sessionKey einfügen", pt: "Salva. Cole outra sessionKey para substituí-la"),
        "Paste the claude.ai sessionKey cookie": localized(zhHant: "貼上 claude.ai 的 sessionKey Cookie", ja: "claude.ai の sessionKey Cookie を貼り付ける", ko: "claude.ai의 sessionKey 쿠키 붙여넣기", es: "Pega la cookie sessionKey de claude.ai", fr: "Collez le cookie sessionKey de claude.ai", de: "sessionKey-Cookie von claude.ai einfügen", pt: "Cole o cookie sessionKey de claude.ai"),
        "Could not save or clear the sessionKey. Check the input and storage permissions.": localized(zhHant: "無法儲存或清除 sessionKey。請檢查輸入內容和儲存權限。", ja: "sessionKey を保存または消去できません。入力内容と保存先の権限を確認してください。", ko: "sessionKey를 저장하거나 지울 수 없습니다. 입력 내용과 저장 권한을 확인하세요.", es: "No se pudo guardar o borrar la sessionKey. Comprueba los datos y los permisos de almacenamiento.", fr: "Impossible d’enregistrer ou d’effacer la sessionKey. Vérifiez la saisie et les autorisations de stockage.", de: "sessionKey konnte nicht gespeichert oder gelöscht werden. Eingabe und Speicherberechtigungen prüfen.", pt: "Não foi possível salvar ou apagar a sessionKey. Confira os dados e as permissões de armazenamento."),
        "Organization": localized(zhHant: "組織", ja: "組織", ko: "조직", es: "Organización", fr: "Organisation", de: "Organisation", pt: "Organização"),
        "Revoke Credential Access": localized(zhHant: "撤銷讀取憑證的權限", ja: "認証情報の読み取り許可を取り消す", ko: "인증 정보 읽기 권한 취소", es: "Revocar acceso a credenciales", fr: "Révoquer l’accès aux identifiants", de: "Zugriff auf Anmeldedaten widerrufen", pt: "Revogar acesso às credenciais"),
        " left": localized(zhHant: " 可用", ja: " 残り", ko: " 남음", es: " disponible", fr: " restants", de: " verfügbar", pt: " disponíveis"),
        "0 available": localized(zhHant: "可用 0 次", ja: "残り0回", ko: "0회 사용 가능", es: "0 disponibles", fr: "0 disponible", de: "0 verfügbar", pt: "0 disponíveis"),
        "Local Claude Code session logs including cached tokens, across accounts. Costs are estimates, not subscription charges.": localized(zhHant: "彙總這部電腦上所有帳號的 Claude Code 工作階段記錄，包含快取 Token。費用為估算值，與訂閱費分開計算。", ja: "この端末の全アカウントの Claude Code セッションログを、キャッシュ済みトークンも含めて集計します。表示額は概算で、サブスクリプション料金とは異なります。", ko: "이 기기의 모든 계정에서 Claude Code 세션 로그와 캐시된 토큰을 집계합니다. 비용은 예상치이며 구독 요금과 별개입니다.", es: "Registros locales de sesiones de Claude Code de todas las cuentas, incluidos los tokens en caché. Los costes son estimaciones y no corresponden a la cuota de suscripción.", fr: "Journaux locaux des sessions Claude Code de tous les comptes, tokens en cache compris. Les coûts sont des estimations, hors frais d’abonnement.", de: "Lokale Claude Code-Sitzungsprotokolle aller Konten, einschließlich zwischengespeicherter Token. Die Kosten sind Schätzwerte und keine Abogebühren.", pt: "Registros locais de sessões do Claude Code de todas as contas, incluindo tokens em cache. Os custos são estimativas e não correspondem à cobrança da assinatura."),
        "Local Codex sessions, not attributed to the selected account.": localized(zhHant: "本機 Codex 工作階段的用量不歸入所選帳號。", ja: "この端末の Codex セッションの集計です。選択中のアカウントには紐づきません。", ko: "이 기기의 Codex 세션 합계이며 선택한 계정에 귀속되지 않습니다.", es: "Sesiones locales de Codex sin atribuir a la cuenta seleccionada.", fr: "Sessions Codex locales, sans attribution au compte sélectionné.", de: "Lokale Codex-Sitzungen ohne Zuordnung zum ausgewählten Konto.", pt: "Sessões locais do Codex sem atribuição à conta selecionada."),
        "Projects & Sessions · 30 days": localized(zhHant: "專案與工作階段 · 近 30 天", ja: "プロジェクトとセッション · 過去30日", ko: "프로젝트 및 세션 · 최근 30일", es: "Proyectos y sesiones · 30 días", fr: "Projets et sessions · 30 jours", de: "Projekte und Sitzungen · 30 Tage", pt: "Projetos e sessões · 30 dias"),
        "Local Claude Code session logs by project path.": localized(zhHant: "依專案路徑彙總本機的 Claude Code 工作階段記錄。", ja: "この端末の Claude Code セッションログをプロジェクトのパス別に集計します。", ko: "이 기기의 Claude Code 세션 로그를 프로젝트 경로별로 집계합니다.", es: "Registros locales de sesiones de Claude Code por ruta de proyecto.", fr: "Journaux locaux des sessions Claude Code par chemin de projet.", de: "Lokale Claude Code-Sitzungsprotokolle nach Projektpfad.", pt: "Registros locais de sessões do Claude Code por caminho do projeto."),
        "Local Codex session logs by project path; not attributed to the selected account.": localized(zhHant: "依專案路徑彙總本機的 Codex 工作階段記錄，不歸入所選帳號。", ja: "この端末の Codex セッションログをプロジェクトのパス別に集計します。選択中のアカウントには紐づきません。", ko: "이 기기의 Codex 세션 로그를 프로젝트 경로별로 집계하며 선택한 계정에 귀속하지 않습니다.", es: "Registros locales de sesiones de Codex por ruta de proyecto, sin atribuir a la cuenta seleccionada.", fr: "Journaux locaux des sessions Codex par chemin de projet, sans attribution au compte sélectionné.", de: "Lokale Codex-Sitzungsprotokolle nach Projektpfad, ohne Zuordnung zum ausgewählten Konto.", pt: "Registros locais de sessões do Codex por caminho do projeto, sem atribuição à conta selecionada."),
        "%1 session": localized(zhHant: "%1 個工作階段", ja: "%1 セッション", ko: "세션 %1개", es: "%1 sesión", fr: "%1 session", de: "%1 Sitzung", pt: "%1 sessão"),
        "%1 sessions": localized(zhHant: "%1 個工作階段", ja: "%1 セッション", ko: "세션 %1개", es: "%1 sesiones", fr: "%1 sessions", de: "%1 Sitzungen", pt: "%1 sessões"),
        " token": localized(zhHant: " 個 Token", ja: " トークン", ko: " 토큰", es: " token", fr: " token", de: " Token", pt: " token"),
        " sessions · ": localized(zhHant: " 個工作階段 · ", ja: " セッション · ", ko: " 개 세션 · ", es: " sesiones · ", fr: " sessions · ", de: " Sitzungen · ", pt: " sessões · "),
        " tokens": localized(zhHant: " 個 Token", ja: " トークン", ko: " 토큰", es: " tokens", fr: " tokens", de: " Token", pt: " tokens"),
        "Limit resets · ": localized(zhHant: "額度重設 · ", ja: "利用枠リセット · ", ko: "할당량 초기화 · ", es: "Reinicios de cuota · ", fr: "Réinitialisations · ", de: "Kontingent-Resets · ", pt: "Redefinições de cota · "),
        "No Claude quota source connected.": localized(zhHant: "尚未連接 Claude 額度來源。", ja: "Claude の利用枠の取得先が未接続です。", ko: "Claude 할당량 출처가 연결되지 않았습니다.", es: "Sin fuente de cuota de Claude conectada.", fr: "Aucune source de quota Claude connectée.", de: "Keine Quelle für das Claude-Kontingent verbunden.", pt: "Nenhuma fonte de cota do Claude conectada."),
        "Connect in Settings": localized(zhHant: "在設定中連接", ja: "設定で接続", ko: "설정에서 연결", es: "Conectar en Ajustes", fr: "Connecter dans les réglages", de: "In Einstellungen verbinden", pt: "Conectar nos ajustes"),
        "Auto Follow": localized(zhHant: "自動跟隨", ja: "自動追従", ko: "자동 추적", es: "Seguimiento automático", fr: "Suivi automatique", de: "Automatisch folgen", pt: "Seguir automaticamente"),
        "Settings…": localized(zhHant: "設定…", ja: "設定…", ko: "설정…", es: "Ajustes…", fr: "Réglages…", de: "Einstellungen…", pt: "Ajustes…"),
        "Quit Agent Signal Bar": localized(zhHant: "結束 Agent Signal Bar", ja: "Agent Signal Bar を終了", ko: "Agent Signal Bar 종료", es: "Salir de Agent Signal Bar", fr: "Quitter Agent Signal Bar", de: "Agent Signal Bar beenden", pt: "Sair do Agent Signal Bar"),
        "Open Codex": localized(zhHant: "開啟 Codex", ja: "Codex を開く", ko: "Codex 열기", es: "Abrir Codex", fr: "Ouvrir Codex", de: "Codex öffnen", pt: "Abrir Codex"),
        "Hide Floating Signal": localized(zhHant: "隱藏懸浮燈", ja: "フローティングライトを隠す", ko: "플로팅 신호등 숨기기", es: "Ocultar semáforo flotante", fr: "Masquer le feu flottant", de: "Schwebende Ampel ausblenden", pt: "Ocultar sinal flutuante"),
        "Show Floating Signal": localized(zhHant: "顯示懸浮燈", ja: "フローティングライトを表示", ko: "플로팅 신호등 표시", es: "Mostrar semáforo flotante", fr: "Afficher le feu flottant", de: "Schwebende Ampel anzeigen", pt: "Mostrar sinal flutuante"),
        "Turn Sound Off": localized(zhHant: "關閉音效提醒", ja: "通知音をオフ", ko: "알림음 끄기", es: "Desactivar sonido", fr: "Couper le son", de: "Ton ausschalten", pt: "Desativar som"),
        "Turn Sound On": localized(zhHant: "開啟音效提醒", ja: "通知音をオン", ko: "알림음 켜기", es: "Activar sonido", fr: "Activer le son", de: "Ton einschalten", pt: "Ativar som"),
        "Update ready, restart now?": localized(zhHant: "更新已就緒，立即重新啟動？", ja: "更新を適用するため今すぐ再起動しますか？", ko: "업데이트 준비 완료. 지금 재시작할까요?", es: "Actualización lista. ¿Reiniciar ahora?", fr: "Mise à jour prête. Redémarrer maintenant ?", de: "Update bereit. Jetzt neu starten?", pt: "Atualização pronta. Reiniciar agora?"),
        "Update available: ": localized(zhHant: "有可用的更新 ", ja: "アップデートあり ", ko: "업데이트 가능 ", es: "Actualización disponible ", fr: "Mise à jour disponible ", de: "Update verfügbar ", pt: "Atualização disponível "),
        "Downloading update…": localized(zhHant: "下載更新中…", ja: "アップデートをダウンロード中…", ko: "업데이트 다운로드 중…", es: "Descargando actualización…", fr: "Téléchargement de la mise à jour…", de: "Update wird geladen…", pt: "Baixando atualização…"),
        "Check for Updates…": localized(zhHant: "檢查更新…", ja: "アップデートを確認…", ko: "업데이트 확인…", es: "Buscar actualizaciones…", fr: "Rechercher des mises à jour…", de: "Nach Updates suchen…", pt: "Buscar atualizações…"),
        "Settings...": localized(zhHant: "設定...", ja: "設定...", ko: "설정...", es: "Ajustes...", fr: "Réglages...", de: "Einstellungen...", pt: "Ajustes..."),
        "Smaller": localized(zhHant: "縮小", ja: "小さくする", ko: "축소", es: "Más pequeño", fr: "Réduire", de: "Verkleinern", pt: "Diminuir"),
        "Larger": localized(zhHant: "放大", ja: "大きくする", ko: "확대", es: "Más grande", fr: "Agrandir", de: "Vergrößern", pt: "Ampliar"),
        "Switch to Horizontal": localized(zhHant: "改為橫向", ja: "横向きにする", ko: "가로로 전환", es: "Usar orientación horizontal", fr: "Passer à l’horizontale", de: "Horizontal ausrichten", pt: "Usar orientação horizontal"),
        "Switch to Vertical": localized(zhHant: "改為直向", ja: "縦向きにする", ko: "세로로 전환", es: "Usar orientación vertical", fr: "Passer à la verticale", de: "Vertikal ausrichten", pt: "Usar orientação vertical"),
        "Preview Completion Sound": localized(zhHant: "試聽完成音效", ja: "完了音を試聴", ko: "완료음 미리 듣기", es: "Probar sonido de finalización", fr: "Écouter le son de fin", de: "Abschlusston testen", pt: "Testar som de conclusão"),
        "Preview Flash Sound": localized(zhHant: "試聽閃爍音效", ja: "点滅音を試聴", ko: "점멸음 미리 듣기", es: "Probar sonido de parpadeo", fr: "Écouter le son de clignotement", de: "Blinkton testen", pt: "Testar som de luz piscando"),
        " · Device": localized(zhHant: " · 本機", ja: " · この端末", ko: " · 이 기기", es: " · Este equipo", fr: " · Cet appareil", de: " · Dieses Gerät", pt: " · Este dispositivo"),
        "Scanning…": localized(zhHant: "掃描中…", ja: "スキャン中…", ko: "스캔 중…", es: "Analizando…", fr: "Analyse en cours…", de: "Scan läuft…", pt: "Verificando…"),
        "Manage accounts…": localized(zhHant: "管理帳號…", ja: "アカウントを管理…", ko: "계정 관리…", es: "Gestionar cuentas…", fr: "Gérer les comptes…", de: "Konten verwalten…", pt: "Gerenciar contas…"),
        "Switch or manage accounts": localized(zhHant: "切換或管理帳號", ja: "アカウントの切り替えと管理", ko: "계정 전환 또는 관리", es: "Cambiar o gestionar cuentas", fr: "Changer de compte ou gérer les comptes", de: "Konto wechseln oder verwalten", pt: "Trocar ou gerenciar contas"),
        "Separate local observation in settings.": localized(zhHant: "可在設定中另外查看本機記錄。", ja: "設定でローカルの観測値を別に確認できます。", ko: "로컬 관측값은 설정에서 따로 확인하세요.", es: "Consulta los datos locales por separado en Ajustes.", fr: "Les données locales figurent à part dans les réglages.", de: "Lokale Messwerte sind separat in den Einstellungen zu sehen.", pt: "Consulte os dados locais separadamente nos ajustes."),
        "Incomplete requests; confirmed subtotals only": localized(zhHant: "有請求資料不完整，僅顯示已確認的小計", ja: "一部のリクエストは記録が不完全です。確認済みの小計のみ表示", ko: "일부 요청 기록이 불완전해 확인된 소계만 표시합니다", es: "Solicitudes incompletas. Solo subtotales confirmados", fr: "Requêtes incomplètes. Sous-totaux confirmés uniquement", de: "Unvollständige Anfragen. Nur bestätigte Zwischensummen", pt: "Solicitações incompletas. Apenas subtotais confirmados"),
        "Scanning; previous results retained.": localized(zhHant: "掃描中，保留上次結果。", ja: "スキャン中です。前回の結果を保持しています。", ko: "스캔 중입니다. 이전 결과를 유지합니다.", es: "Análisis en curso. Se conservan los resultados anteriores.", fr: "Analyse en cours. Résultats précédents conservés.", de: "Scan läuft. Bisherige Ergebnisse bleiben erhalten.", pt: "Verificando. Os resultados anteriores foram mantidos."),
        "Local token estimation progress": localized(zhHant: "本機 Token 估算進度", ja: "ローカルのトークン推定の進捗", ko: "로컬 토큰 추정 진행률", es: "Progreso de la estimación local de tokens", fr: "Progression de l’estimation locale des tokens", de: "Fortschritt der lokalen Token-Schätzung", pt: "Progresso da estimativa local de tokens"),
        "Expanded": localized(zhHant: "已展開", ja: "展開済み", ko: "펼침", es: "Desplegado", fr: "Déplié", de: "Ausgeklappt", pt: "Expandido"),
        "Collapsed": localized(zhHant: "已收合", ja: "折りたたみ済み", ko: "접힘", es: "Contraído", fr: "Replié", de: "Eingeklappt", pt: "Recolhido"),
        "No Claude login found": localized(zhHant: "找不到 Claude 登入資訊", ja: "Claude のログイン情報がありません", ko: "Claude 로그인 정보 없음", es: "No se encontró un inicio de sesión de Claude", fr: "Aucune connexion à Claude détectée", de: "Keine Claude-Anmeldung gefunden", pt: "Nenhum login do Claude encontrado"),
        "Refresh Claude account, session, and token usage": localized(zhHant: "更新 Claude 帳號、工作階段及 Token 用量", ja: "Claude のアカウント、セッション、トークン使用量を更新", ko: "Claude 계정, 세션 및 토큰 사용량 새로 고침", es: "Actualizar cuenta, sesión y uso de tokens de Claude", fr: "Actualiser le compte, la session et la consommation de tokens de Claude", de: "Claude-Konto, Sitzung und Tokenverbrauch aktualisieren", pt: "Atualizar conta, sessão e uso de tokens do Claude"),
        "Install & sign in": localized(zhHant: "安裝並登入", ja: "インストールしてログイン", ko: "설치 후 로그인", es: "Instalar y acceder", fr: "Installer et se connecter", de: "Installieren und anmelden", pt: "Instalar e entrar"),
        "No saved accounts": localized(zhHant: "尚無已儲存的帳號", ja: "保存済みアカウントなし", ko: "저장된 계정 없음", es: "No hay cuentas guardadas", fr: "Aucun compte enregistré", de: "Keine gespeicherten Konten", pt: "Nenhuma conta salva"),
        "Switch saved Claude account": localized(zhHant: "切換已儲存的 Claude 帳號", ja: "保存済みの Claude アカウントに切り替える", ko: "저장된 Claude 계정으로 전환", es: "Cambiar a una cuenta guardada de Claude", fr: "Passer à un compte Claude enregistré", de: "Zu gespeichertem Claude-Konto wechseln", pt: "Trocar para uma conta salva do Claude"),
        "Reauthenticate": localized(zhHant: "重新驗證", ja: "再認証", ko: "다시 인증", es: "Volver a autenticar", fr: "Se réauthentifier", de: "Erneut authentifizieren", pt: "Autenticar novamente"),
        "Read existing login again": localized(zhHant: "重新讀取現有登入資訊", ja: "現在のログイン情報を再読み込み", ko: "기존 로그인 정보 다시 읽기", es: "Volver a leer los datos de acceso", fr: "Relire les identifiants actuels", de: "Anmeldedaten erneut lesen", pt: "Reler os dados de login"),
        "Stop reading Claude Code credentials": localized(zhHant: "停止讀取 Claude Code 憑證", ja: "Claude Code の認証情報の読み取りを停止", ko: "Claude Code 인증 정보 읽기 중지", es: "Dejar de leer las credenciales de Claude Code", fr: "Ne plus lire les identifiants Claude Code", de: "Claude Code-Anmeldedaten nicht mehr lesen", pt: "Parar de ler as credenciais do Claude Code"),
        "Account settings…": localized(zhHant: "帳號設定…", ja: "アカウント設定…", ko: "계정 설정…", es: "Ajustes de cuenta…", fr: "Réglages du compte…", de: "Kontoeinstellungen…", pt: "Ajustes da conta…"),
        "Connections…": localized(zhHant: "連線設定…", ja: "接続設定…", ko: "연결 설정…", es: "Conexiones…", fr: "Connexions…", de: "Verbindungen…", pt: "Conexões…"),
        "More account actions": localized(zhHant: "其他帳號操作", ja: "その他のアカウント操作", ko: "기타 계정 작업", es: "Más acciones de cuenta", fr: "Autres actions du compte", de: "Weitere Kontoaktionen", pt: "Mais ações da conta"),
        "No saved accounts. Add one in cswap, then refresh.": localized(zhHant: "尚無已儲存的帳號。請先在 cswap 新增帳號，再重新整理。", ja: "保存済みのアカウントがありません。cswap で追加してから更新してください。", ko: "저장된 계정이 없습니다. cswap에서 추가한 뒤 새로 고치세요.", es: "No hay cuentas guardadas. Añade una en cswap y actualiza.", fr: "Aucun compte enregistré. Ajoutez-en un dans cswap, puis actualisez.", de: "Keine gespeicherten Konten. In cswap ein Konto hinzufügen und dann aktualisieren.", pt: "Nenhuma conta salva. Adicione uma no cswap e atualize."),
        "Detected": localized(zhHant: "已偵測到", ja: "検出済み", ko: "감지됨", es: "Detectado", fr: "Détecté", de: "Erkannt", pt: "Detectado"),
        "Not installed": localized(zhHant: "尚未安裝", ja: "未インストール", ko: "설치 안 됨", es: "Sin instalar", fr: "Non installé", de: "Nicht installiert", pt: "Não instalado"),
        "Authorize Claude Code in your browser; account and quota refresh after sign-in. Personal subscriptions require Pro or Max.": localized(zhHant: "在瀏覽器中授權 Claude Code，登入後會自動更新帳號和額度。個人訂閱需要 Pro 或 Max 方案。", ja: "ブラウザで Claude Code を認証してください。ログイン後にアカウントと利用枠が自動更新されます。個人契約には Pro または Max が必要です。", ko: "브라우저에서 Claude Code를 승인하세요. 로그인하면 계정과 할당량을 자동으로 새로 고칩니다. 개인 구독은 Pro 또는 Max가 필요합니다.", es: "Autoriza Claude Code en el navegador. Al iniciar sesión se actualizarán la cuenta y la cuota. Las suscripciones personales requieren Pro o Max.", fr: "Autorisez Claude Code dans le navigateur. Le compte et le quota s’actualisent après la connexion. Un abonnement individuel nécessite Pro ou Max.", de: "Claude Code im Browser autorisieren. Nach der Anmeldung werden Konto und Kontingent aktualisiert. Für Einzelabos ist Pro oder Max erforderlich.", pt: "Autorize o Claude Code no navegador. A conta e a cota são atualizadas após o login. Assinaturas pessoais exigem Pro ou Max."),
        "Claude Code was not found. Install it yourself, or choose the installed executable below:": localized(zhHant: "找不到 Claude Code。請自行安裝，或在下方選取已安裝的執行檔。", ja: "Claude Code が見つかりません。インストールするか、下でインストール済みの実行ファイルを選んでください。", ko: "Claude Code를 찾을 수 없습니다. 직접 설치하거나 아래에서 설치된 실행 파일을 선택하세요.", es: "No se encontró Claude Code. Instálalo o elige abajo el ejecutable instalado.", fr: "Claude Code est introuvable. Installez-le ou choisissez ci-dessous l’exécutable installé.", de: "Claude Code wurde nicht gefunden. Bitte installieren oder unten die bereits installierte Programmdatei wählen.", pt: "Claude Code não encontrado. Instale-o ou escolha abaixo o executável já instalado."),
        "Read accounts from claude-swap": localized(zhHant: "從 claude-swap 讀取帳號", ja: "claude-swap からアカウントを読み込む", ko: "claude-swap에서 계정 읽기", es: "Leer cuentas de claude-swap", fr: "Lire les comptes de claude-swap", de: "Konten aus claude-swap lesen", pt: "Ler contas do claude-swap"),
        "Save or remove accounts in cswap; the signed-in account changes only when you click Switch here.": localized(zhHant: "在 cswap 儲存或移除帳號。只有在這裡按「切換」，才會變更登入帳號。", ja: "アカウントの保存と削除は cswap で行います。ここで「切り替え」を押したときだけログイン先が変わります。", ko: "계정은 cswap에서 저장하거나 삭제하세요. 여기서 ‘전환’을 누를 때만 로그인 계정이 바뀝니다.", es: "Guarda o elimina cuentas en cswap. La cuenta activa solo cambia al pulsar «Cambiar» aquí.", fr: "Enregistrez ou retirez des comptes dans cswap. Le compte connecté ne change que si vous cliquez ici sur « Changer ».", de: "Konten in cswap speichern oder entfernen. Die Anmeldung ändert sich nur durch einen Klick auf „Wechseln“ hier.", pt: "Salve ou remova contas no cswap. A conta conectada só muda ao clicar em “Trocar” aqui."),
        "Include Claude Code in signal lights": localized(zhHant: "狀態燈顯示 Claude Code", ja: "シグナルに Claude Code を含める", ko: "신호등에 Claude Code 포함", es: "Mostrar Claude Code en los semáforos", fr: "Afficher Claude Code dans les voyants", de: "Claude Code in den Ampeln anzeigen", pt: "Incluir Claude Code nos sinais"),
        "Monitor Claude Desktop": localized(zhHant: "監控 Claude Desktop", ja: "Claude Desktop を監視", ko: "Claude Desktop 모니터링", es: "Supervisar Claude Desktop", fr: "Surveiller Claude Desktop", de: "Claude Desktop überwachen", pt: "Monitorar Claude Desktop"),
        "Connections & hook settings…": localized(zhHant: "連線與 Hook 設定…", ja: "接続とフックの設定…", ko: "연결 및 훅 설정…", es: "Ajustes de conexiones y hooks…", fr: "Réglages des connexions et des hooks…", de: "Verbindungs- und Hook-Einstellungen…", pt: "Ajustes de conexões e hooks…"),
        "Claude Code hooks report working, permission, done, and blocked states; ordinary desktop chat reports app activity.": localized(zhHant: "Claude Code 的 Hook 會回報工作中、等待授權、完成及受阻狀態。一般桌面聊天僅顯示應用程式活動。", ja: "Claude Code のフックは作業中、許可待ち、完了、ブロックを報告します。通常のデスクトップチャットではアプリの動作だけを表示します。", ko: "Claude Code 훅은 작업 중, 권한 대기, 완료 및 차단 상태를 알립니다. 일반 데스크톱 채팅은 앱 활동만 표시합니다.", es: "Los hooks de Claude Code indican trabajo en curso, permisos pendientes, finalización y bloqueos. El chat de escritorio normal solo muestra actividad de la aplicación.", fr: "Les hooks de Claude Code signalent le travail en cours, l’attente d’autorisation, la fin et les blocages. Le chat de bureau classique indique uniquement l’activité de l’application.", de: "Claude Code-Hooks melden laufende Arbeit, ausstehende Freigaben, Abschluss und Blockaden. Der normale Desktop-Chat zeigt nur die App-Aktivität.", pt: "Os hooks do Claude Code indicam trabalho em andamento, espera por permissão, conclusão e bloqueio. O chat comum no computador mostra apenas a atividade do app."),
        "Previous snapshot; not refreshed yet.": localized(zhHant: "顯示上次讀取的結果，尚未更新。", ja: "前回の結果です。まだ更新されていません。", ko: "이전 결과입니다. 아직 새로 고치지 않았습니다.", es: "Resultado anterior, aún sin actualizar.", fr: "Résultat précédent, pas encore actualisé.", de: "Vorheriges Ergebnis, noch nicht aktualisiert.", pt: "Resultado anterior, ainda sem atualização."),
        "Reset time unavailable": localized(zhHant: "無法取得重設時間", ja: "リセット時刻は不明です", ko: "초기화 시간 정보 없음", es: "Hora de reinicio no disponible", fr: "Heure de réinitialisation inconnue", de: "Zeitpunkt der Zurücksetzung unbekannt", pt: "Horário de redefinição indisponível"),
        "Sign in or read your existing Claude Code login to show quota.": localized(zhHant: "登入 Claude Code 或重新讀取現有登入資訊，即可查看額度。", ja: "利用枠を表示するには Claude Code にログインするか、現在のログイン情報を再読み込みしてください。", ko: "Claude Code에 로그인하거나 기존 로그인 정보를 다시 읽으면 할당량이 표시됩니다.", es: "Para ver la cuota, inicia sesión en Claude Code o vuelve a leer los datos de acceso actuales.", fr: "Pour voir le quota, connectez-vous à Claude Code ou relisez vos identifiants actuels.", de: "Für das Kontingent bei Claude Code anmelden oder die vorhandenen Anmeldedaten erneut lesen.", pt: "Para ver a cota, entre no Claude Code ou releia os dados de login atuais."),
        "Scanning local sessions and estimating tokens…": localized(zhHant: "正在掃描本機工作階段並估算 Token…", ja: "ローカルセッションをスキャンしてトークンを推定中…", ko: "로컬 세션 스캔 및 토큰 추정 중…", es: "Analizando sesiones locales y estimando tokens…", fr: "Analyse des sessions locales et estimation des tokens…", de: "Lokale Sitzungen werden geprüft und Token geschätzt…", pt: "Verificando sessões locais e estimando tokens…"),
        "Some usage or costs are unknown; ≥ marks the confirmed cost subtotal.": localized(zhHant: "部分用量或費用未知。≥ 表示已確認的費用小計。", ja: "不明な使用量または費用があります。≥ は確認できた費用の小計です。", ko: "일부 사용량 또는 비용을 알 수 없습니다. ≥는 확인된 비용 소계입니다.", es: "Faltan datos de uso o costes. ≥ indica el subtotal de costes confirmado.", fr: "Certaines consommations ou certains coûts sont inconnus. ≥ indique le sous-total des coûts confirmés.", de: "Einige Nutzungs- oder Kostendaten fehlen. ≥ kennzeichnet die bestätigte Kostensumme.", pt: "Parte do uso ou dos custos é desconhecida. ≥ indica o subtotal de custos confirmado."),
        "No local Claude Code usage records in the last 30 days.": localized(zhHant: "近 30 天找不到本機 Claude Code 用量記錄。", ja: "過去30日間の Claude Code の使用記録がこの端末にありません。", ko: "최근 30일간 이 기기에 Claude Code 사용 기록이 없습니다.", es: "No hay registros locales de uso de Claude Code de los últimos 30 días.", fr: "Aucun usage local de Claude Code enregistré ces 30 derniers jours.", de: "Keine lokalen Claude Code-Nutzungsdaten für die letzten 30 Tage.", pt: "Nenhum registro local de uso do Claude Code nos últimos 30 dias."),
        "Daily & model details": localized(zhHant: "每日及模型明細", ja: "日別・モデル別の詳細", ko: "일별 및 모델별 세부 정보", es: "Detalles por día y modelo", fr: "Détails par jour et par modèle", de: "Details nach Tag und Modell", pt: "Detalhes por dia e modelo"),
        "Contains incomplete requests": localized(zhHant: "包含記錄不完整的請求", ja: "記録が不完全なリクエストを含みます", ko: "기록이 불완전한 요청 포함", es: "Incluye solicitudes incompletas", fr: "Contient des requêtes incomplètes", de: "Enthält unvollständige Anfragen", pt: "Inclui solicitações incompletas"),
        "Auto detect": localized(zhHant: "自動偵測", ja: "自動検出", ko: "자동 감지", es: "Detección automática", fr: "Détection automatique", de: "Automatisch erkennen", pt: "Detectar automaticamente"),
        "Choose…": localized(zhHant: "選擇…", ja: "選択…", ko: "선택…", es: "Elegir…", fr: "Choisir…", de: "Wählen…", pt: "Escolher…"),
        "Auto": localized(zhHant: "自動", ja: "自動", ko: "자동", es: "Auto", fr: "Auto", de: "Auto", pt: "Auto"),
        "Account quota comparison": localized(zhHant: "帳號額度比較", ja: "アカウント別の利用枠を比較", ko: "계정별 할당량 비교", es: "Comparar cuotas de cuentas", fr: "Comparer les quotas des comptes", de: "Kontingente vergleichen", pt: "Comparar cotas das contas"),
        "Previous capture": localized(zhHant: "上次讀取", ja: "前回の取得結果", ko: "이전 조회 결과", es: "Lectura anterior", fr: "Relevé précédent", de: "Letzter Abruf", pt: "Leitura anterior"),
        "Switch to this account": localized(zhHant: "切換至此帳號", ja: "このアカウントに切り替える", ko: "이 계정으로 전환", es: "Cambiar a esta cuenta", fr: "Utiliser ce compte", de: "Zu diesem Konto wechseln", pt: "Trocar para esta conta"),
        "Show less": localized(zhHant: "收合", ja: "表示を減らす", ko: "접기", es: "Mostrar menos", fr: "Afficher moins", de: "Weniger anzeigen", pt: "Mostrar menos"),
        "Account unverified": localized(zhHant: "帳號未驗證", ja: "アカウント未確認", ko: "확인되지 않은 계정", es: "Cuenta sin verificar", fr: "Compte non vérifié", de: "Konto nicht bestätigt", pt: "Conta não verificada"),
        "Refresh quota": localized(zhHant: "更新額度", ja: "利用枠を更新", ko: "할당량 새로 고침", es: "Actualizar cuota", fr: "Actualiser le quota", de: "Kontingent aktualisieren", pt: "Atualizar cota"),
        "Automatic quota window": localized(zhHant: "自動選擇額度時段", ja: "利用枠の期間を自動選択", ko: "할당량 기간 자동 선택", es: "Periodo de cuota automático", fr: "Période de quota automatique", de: "Kontingentzeitraum automatisch wählen", pt: "Período de cota automático"),
        "Show the most constrained available window": localized(zhHant: "優先顯示剩餘比例最低的可用時段", ja: "残りの割合が最も少ない有効期間を表示", ko: "남은 비율이 가장 낮은 유효 기간 표시", es: "Mostrar el periodo disponible con menor porcentaje restante", fr: "Afficher la période disponible au pourcentage restant le plus faible", de: "Verfügbaren Zeitraum mit kleinstem Restanteil anzeigen", pt: "Mostrar o período disponível com o menor percentual restante"),
        "Show extra usage budget": localized(zhHant: "顯示額外用量預算", ja: "追加使用の予算を表示", ko: "추가 사용 예산 표시", es: "Mostrar presupuesto de uso adicional", fr: "Afficher le budget d’utilisation supplémentaire", de: "Budget für Zusatznutzung anzeigen", pt: "Mostrar orçamento de uso extra"),
        "Show remaining monthly budget percent": localized(zhHant: "顯示每月預算的剩餘百分比", ja: "月間予算の残りを割合で表示", ko: "월 예산의 잔여 비율 표시", es: "Mostrar el porcentaje restante del presupuesto mensual", fr: "Afficher le pourcentage restant du budget mensuel", de: "Verbleibendes Monatsbudget in Prozent anzeigen", pt: "Mostrar o percentual restante do orçamento mensal"),
        "Show prepaid balance": localized(zhHant: "顯示預付餘額", ja: "前払い残高を表示", ko: "선불 잔액 표시", es: "Mostrar saldo de prepago", fr: "Afficher le solde prépayé", de: "Prepaid-Guthaben anzeigen", pt: "Mostrar saldo pré-pago"),
        "Show the reported balance": localized(zhHant: "顯示來源回報的餘額", ja: "取得先が報告した残高を表示", ko: "출처에서 제공한 잔액 표시", es: "Mostrar el saldo comunicado", fr: "Afficher le solde communiqué", de: "Gemeldetes Guthaben anzeigen", pt: "Mostrar saldo informado"),
        "Use CLI without reading credentials": localized(zhHant: "改用 CLI，不讀取憑證", ja: "認証情報を読み取らずに CLI を使う", ko: "인증 정보를 읽지 않고 CLI 사용", es: "Usar CLI sin leer credenciales", fr: "Utiliser la CLI sans lire les identifiants", de: "CLI ohne Lesen der Anmeldedaten verwenden", pt: "Usar a CLI sem ler credenciais"),
        "Authorize Keychain access…": localized(zhHant: "授權存取鑰匙圈…", ja: "キーチェーンへのアクセスを許可…", ko: "키체인 접근 허용…", es: "Autorizar acceso al llavero…", fr: "Autoriser l’accès au trousseau…", de: "Schlüsselbundzugriff erlauben…", pt: "Permitir acesso às Chaves…"),
        "Usage source": localized(zhHant: "用量來源", ja: "使用量の取得先", ko: "사용량 출처", es: "Fuente de uso", fr: "Source de consommation", de: "Quelle der Nutzungsdaten", pt: "Fonte dos dados de uso"),
        "Refresh only reads silently. Protected credentials stop the read instead of opening a password dialog.": localized(zhHant: "重新整理時只會在背景靜默讀取。若憑證需要授權，便會停止讀取，不會自動開啟密碼視窗。", ja: "更新時は確認画面を出さずに読み取ります。保護された認証情報では処理を止め、パスワード画面を開きません。", ko: "새로 고칠 때는 알림 없이 읽기만 시도합니다. 보호된 인증 정보는 암호 창을 열지 않고 읽기를 중단합니다.", es: "La actualización solo intenta una lectura silenciosa. Si las credenciales están protegidas, la lectura se detiene sin pedir contraseña.", fr: "L’actualisation tente uniquement une lecture silencieuse. Si les identifiants sont protégés, elle s’arrête sans ouvrir de fenêtre de mot de passe.", de: "Die Aktualisierung liest nur ohne Rückfrage. Bei geschützten Anmeldedaten wird der Lesevorgang ohne Passwortdialog gestoppt.", pt: "A atualização só tenta ler em modo silencioso. Com credenciais protegidas, a leitura para sem abrir a janela de senha."),
        "Try CLI when OAuth is unavailable": localized(zhHant: "OAuth 無法使用時嘗試 CLI", ja: "OAuth が使えない場合は CLI を試す", ko: "OAuth를 사용할 수 없을 때 CLI 시도", es: "Probar CLI si OAuth no está disponible", fr: "Essayer la CLI si OAuth est indisponible", de: "CLI versuchen, wenn OAuth nicht verfügbar ist", pt: "Tentar a CLI se o OAuth estiver indisponível"),
        "Order: Claude Code → enabled CLI → authorized Web. Each source keeps its own data.": localized(zhHant: "依序嘗試 Claude Code → 已啟用的 CLI → 已授權的網頁。各來源的資料分開顯示。", ja: "Claude Code → 有効な CLI → 認証済みの Web の順に試します。データは取得先ごとに分けて表示します。", ko: "Claude Code → 활성화된 CLI → 승인된 웹 순서로 시도합니다. 출처별로 데이터를 구분합니다.", es: "Se prueba Claude Code → CLI habilitada → web autorizada. Cada fuente mantiene sus datos por separado.", fr: "Ordre de lecture : Claude Code → CLI activée → accès web autorisé. Les données des sources restent séparées.", de: "Reihenfolge der Quellen ist Claude Code → aktivierte CLI → autorisierter Webzugriff. Ihre Daten bleiben getrennt.", pt: "A ordem é Claude Code → CLI ativada → acesso web autorizado. Os dados de cada fonte ficam separados."),
        "Allow background CLI usage probes": localized(zhHant: "允許 CLI 在背景查詢用量", ja: "CLI によるバックグラウンド使用量取得を許可", ko: "CLI 백그라운드 사용량 조회 허용", es: "Permitir consultas de uso de la CLI en segundo plano", fr: "Autoriser la CLI à vérifier la consommation en arrière-plan", de: "Nutzungsabfragen per CLI im Hintergrund erlauben", pt: "Permitir consultas de uso da CLI em segundo plano"),
        "By default, CLI runs only on Refresh. The CLI itself may require sign-in or system access. Lights and local token history do not need Keychain access.": localized(zhHant: "預設只在按「重新整理」時執行 CLI。CLI 本身可能需要登入或系統授權。狀態燈和本機 Token 記錄無須存取鑰匙圈。", ja: "初期設定では「更新」を押したときだけ CLI が動きます。CLI 自体がログインやシステム権限を求める場合があります。ライトとローカルのトークン履歴にはキーチェーンへのアクセスは不要です。", ko: "기본적으로 새로 고침을 누를 때만 CLI가 실행됩니다. CLI가 로그인이나 시스템 권한을 요구할 수 있습니다. 신호등과 로컬 토큰 기록에는 키체인 접근이 필요 없습니다.", es: "Por defecto, la CLI solo se ejecuta al pulsar Actualizar. Puede pedir acceso al sistema o iniciar sesión. Los semáforos y el historial local de tokens no requieren acceso al llavero.", fr: "Par défaut, la CLI ne s’exécute qu’au clic sur Actualiser. Elle peut demander une connexion ou un accès système. Les voyants et l’historique local des tokens n’ont pas besoin du trousseau.", de: "Standardmäßig läuft die CLI nur beim Klick auf „Aktualisieren“. Sie kann eine Anmeldung oder Systemrechte verlangen. Ampeln und lokaler Tokenverlauf brauchen keinen Schlüsselbundzugriff.", pt: "Por padrão, a CLI só é executada ao clicar em Atualizar. Ela pode exigir login ou acesso ao sistema. Os sinais e o histórico local de tokens não exigem acesso às Chaves."),
        "Enable optional Web access": localized(zhHant: "啟用選用的網頁存取功能", ja: "必要に応じて Web アクセスを有効にする", ko: "선택 사항인 웹 접근 활성화", es: "Activar acceso web opcional", fr: "Activer l’accès web facultatif", de: "Optionalen Webzugriff aktivieren", pt: "Ativar acesso opcional à web"),
        "Open Claude sign-in": localized(zhHant: "開啟 Claude 登入頁面", ja: "Claude のログイン画面を開く", ko: "Claude 로그인 열기", es: "Abrir el acceso a Claude", fr: "Ouvrir la connexion Claude", de: "Claude-Anmeldung öffnen", pt: "Abrir login do Claude"),
        "Read browser session": localized(zhHant: "讀取瀏覽器工作階段", ja: "ブラウザのセッションを読み込む", ko: "브라우저 세션 읽기", es: "Leer sesión del navegador", fr: "Lire la session du navigateur", de: "Browsersitzung lesen", pt: "Ler sessão do navegador"),
        "Browser": localized(zhHant: "瀏覽器", ja: "ブラウザ", ko: "브라우저", es: "Navegador", fr: "Navigateur", de: "Browser", pt: "Navegador"),
        "Reading is user initiated and may request browser or Keychain access. The session stays in this Mac's Keychain.": localized(zhHant: "只有你主動操作才會讀取，系統可能要求存取瀏覽器或鑰匙圈。工作階段僅存於這台 Mac 的鑰匙圈。", ja: "読み取りはユーザーの操作でのみ始まり、ブラウザやキーチェーンへのアクセス許可を求める場合があります。セッションはこの Mac のキーチェーンにのみ保存されます。", ko: "사용자가 요청할 때만 읽으며 브라우저 또는 키체인 접근 권한을 요청할 수 있습니다. 세션은 이 Mac의 키체인에만 저장됩니다.", es: "La lectura solo se inicia a petición tuya y puede solicitar acceso al navegador o al llavero. La sesión se guarda solo en el llavero de este Mac.", fr: "Vous seul lancez la lecture. L’accès au navigateur ou au trousseau peut être demandé. La session reste uniquement dans le trousseau de ce Mac.", de: "Nur Sie können den Lesevorgang starten. Dabei kann Zugriff auf Browser oder Schlüsselbund angefordert werden. Die Sitzung bleibt ausschließlich im Schlüsselbund dieses Mac.", pt: "A leitura só começa quando você solicita e pode pedir acesso ao navegador ou às Chaves. A sessão fica apenas nas Chaves deste Mac."),
        "Web organization": localized(zhHant: "網頁組織", ja: "Web の組織", ko: "웹 조직", es: "Organización web", fr: "Organisation web", de: "Weborganisation", pt: "Organização web"),
        "Choose an organization": localized(zhHant: "選擇組織", ja: "組織を選択", ko: "조직 선택", es: "Elegir organización", fr: "Choisir une organisation", de: "Organisation wählen", pt: "Escolher organização"),
        "Advanced: manual session": localized(zhHant: "進階手動設定工作階段", ja: "詳細設定：手動セッション", ko: "고급 수동 세션 설정", es: "Sesión manual avanzada", fr: "Session manuelle avancée", de: "Erweiterte manuelle Sitzung", pt: "Sessão manual avançada"),
        "Save and read": localized(zhHant: "儲存並讀取", ja: "保存して読み込む", ko: "저장 후 읽기", es: "Guardar y leer", fr: "Enregistrer et lire", de: "Speichern und lesen", pt: "Salvar e ler"),
        "Forget saved Web session": localized(zhHant: "清除已儲存的網頁登入", ja: "保存済みの Web セッションを削除", ko: "저장된 웹 세션 삭제", es: "Olvidar la sesión web guardada", fr: "Oublier la session web enregistrée", de: "Gespeicherte Websitzung löschen", pt: "Esquecer sessão web salva"),
        "Monthly budget left": localized(zhHant: "本月剩餘預算", ja: "今月の予算残高", ko: "월 잔여 예산", es: "Presupuesto mensual restante", fr: "Budget mensuel restant", de: "Verbleibendes Monatsbudget", pt: "Orçamento mensal restante"),
        "Prepaid balance": localized(zhHant: "預付餘額", ja: "前払い残高", ko: "선불 잔액", es: "Saldo de prepago", fr: "Solde prépayé", de: "Prepaid-Guthaben", pt: "Saldo pré-pago"),
        "Cloud credits": localized(zhHant: "雲端額度", ja: "クラウドクレジット", ko: "클라우드 크레딧", es: "Créditos en la nube", fr: "Crédits cloud", de: "Cloud-Guthaben", pt: "Créditos na nuvem"),
        "Expires ": localized(zhHant: "到期時間 ", ja: "有効期限 ", ko: "만료 ", es: "Caduca el ", fr: "Expire le ", de: "Gültig bis ", pt: "Expira em "),
        "Limit resets": localized(zhHant: "額度重設", ja: "利用枠リセット", ko: "할당량 초기화", es: "Reinicios de cuota", fr: "Réinitialisations du quota", de: "Kontingent-Resets", pt: "Redefinições de cota"),
        "Next expiry ": localized(zhHant: "下次到期 ", ja: "次の有効期限 ", ko: "다음 만료 ", es: "Próxima caducidad ", fr: "Prochaine expiration ", de: "Nächster Ablauf ", pt: "Próximo vencimento "),
        "Renews": localized(zhHant: "續訂日期", ja: "更新日", ko: "갱신일", es: "Renovación", fr: "Renouvellement", de: "Verlängerung", pt: "Renovação"),
        "Subscription ends": localized(zhHant: "訂閱結束日期", ja: "サブスクリプション終了日", ko: "구독 종료일", es: "Fin de la suscripción", fr: "Fin de l’abonnement", de: "Abo-Ende", pt: "Fim da assinatura"),
        "Previous capture; awaiting refresh.": localized(zhHant: "顯示上次讀取的結果，等待更新。", ja: "前回の取得結果です。更新を待っています。", ko: "이전 조회 결과입니다. 새로 고침 대기 중입니다.", es: "Lectura anterior, pendiente de actualización.", fr: "Relevé précédent, en attente d’actualisation.", de: "Letzter Abruf, Aktualisierung ausstehend.", pt: "Leitura anterior, aguardando atualização."),
        "Monthly extra usage budget": localized(zhHant: "每月額外用量預算", ja: "追加使用の月間予算", ko: "월간 추가 사용 예산", es: "Presupuesto mensual de uso adicional", fr: "Budget mensuel d’utilisation supplémentaire", de: "Monatsbudget für Zusatznutzung", pt: "Orçamento mensal de uso extra"),
        "Budget remaining ": localized(zhHant: "剩餘預算 ", ja: "予算残高 ", ko: "잔여 예산 ", es: "Presupuesto restante ", fr: "Budget restant ", de: "Restbudget ", pt: "Orçamento restante "),
        "Calendar-month rollover is inferred; check Claude's Usage page.": localized(zhHant: "按曆月重設為推算結果，請以 Claude 用量頁為準。", ja: "暦月ごとの更新日は推定です。Claude の使用量ページで確認してください。", ko: "달력 기준 월별 초기화는 추정치입니다. Claude 사용량 페이지에서 확인하세요.", es: "El reinicio por mes natural es una estimación. Compruébalo en la página de uso de Claude.", fr: "Le renouvellement par mois civil est une estimation. Vérifiez la page de consommation de Claude.", de: "Die Erneuerung zum Kalendermonat ist geschätzt. Bitte auf der Claude-Nutzungsseite prüfen.", pt: "A redefinição por mês civil é estimada. Confira a página de uso do Claude."),
        "Prepaid usage balance": localized(zhHant: "預付用量餘額", ja: "前払いの利用残高", ko: "선불 사용 잔액", es: "Saldo de uso prepagado", fr: "Solde d’utilisation prépayé", de: "Guthaben für vorausbezahlte Nutzung", pt: "Saldo de uso pré-pago"),
        "Expired or unavailable": localized(zhHant: "已過期或無法使用", ja: "期限切れまたは利用不可", ko: "만료 또는 사용 불가", es: "Caducado o no disponible", fr: "Expiré ou indisponible", de: "Abgelaufen oder nicht verfügbar", pt: "Expirado ou indisponível"),
        "Use a reset in Claude": localized(zhHant: "在 Claude 使用一次重設", ja: "Claude でリセットを1回使う", ko: "Claude에서 초기화 1회 사용", es: "Usar un reinicio en Claude", fr: "Utiliser une réinitialisation dans Claude", de: "Einen Reset in Claude nutzen", pt: "Usar uma redefinição no Claude"),
        "Values above are from the previous capture.": localized(zhHant: "以上數值來自上次讀取的結果。", ja: "上記は前回取得した値です。", ko: "위 값은 이전에 조회한 결과입니다.", es: "Los valores anteriores son de la última lectura.", fr: "Les valeurs ci-dessus proviennent du relevé précédent.", de: "Die obigen Werte stammen vom letzten Abruf.", pt: "Os valores acima são da leitura anterior."),
        "Quota history & forecast": localized(zhHant: "額度歷史與預測", ja: "利用枠の履歴と予測", ko: "할당량 기록 및 예측", es: "Historial y previsión de cuota", fr: "Historique et prévision du quota", de: "Kontingentverlauf und Prognose", pt: "Histórico e previsão da cota"),
        "CLI account ownership is unverified; quota history is not recorded.": localized(zhHant: "無法驗證 CLI 帳號的歸屬，因此不記錄額度歷史。", ja: "CLI のアカウント所有者を確認できないため、利用枠の履歴を記録しません。", ko: "CLI 계정 소유자가 확인되지 않아 할당량 기록을 저장하지 않습니다.", es: "No se ha verificado el propietario de la cuenta de la CLI. No se registra el historial de cuota.", fr: "Le titulaire du compte CLI n’est pas vérifié. L’historique du quota n’est pas enregistré.", de: "Der Inhaber des CLI-Kontos ist unbestätigt. Der Kontingentverlauf wird nicht gespeichert.", pt: "A titularidade da conta da CLI não foi verificada. O histórico da cota não é registrado."),
        "Quota window": localized(zhHant: "額度時段", ja: "利用枠の期間", ko: "할당량 기간", es: "Periodo de cuota", fr: "Période du quota", de: "Kontingentzeitraum", pt: "Período da cota"),
        "Observed quota usage for this account": localized(zhHant: "此帳號觀測到的額度用量", ja: "このアカウントで観測した利用枠の消費量", ko: "이 계정에서 관측된 할당량 사용량", es: "Consumo de cuota observado en esta cuenta", fr: "Utilisation du quota observée pour ce compte", de: "Erfasster Verbrauch dieses Kontos", pt: "Consumo de cota observado nesta conta"),
        "Recording observed quota for the current account.": localized(zhHant: "正在記錄目前帳號的額度觀測值。", ja: "現在のアカウントの利用枠を記録中です。", ko: "현재 계정에서 관측한 할당량을 기록 중입니다.", es: "Se registra la cuota observada de la cuenta actual.", fr: "Enregistrement du quota observé pour le compte actuel.", de: "Das beobachtete Kontingent des aktuellen Kontos wird erfasst.", pt: "Registrando a cota observada da conta atual."),
        "At the recent pace, quota is expected to last until reset.": localized(zhHant: "依近期用量推算，額度預計可用至重設時。", ja: "最近のペースならリセットまで利用枠が持つ見込みです。", ko: "최근 사용 속도라면 초기화 시점까지 할당량이 남을 것으로 예상됩니다.", es: "Al ritmo reciente, se estima que la cuota durará hasta el reinicio.", fr: "Au rythme récent, le quota devrait suffire jusqu’à sa réinitialisation.", de: "Beim aktuellen Verbrauch reicht das Kontingent voraussichtlich bis zum Reset.", pt: "No ritmo recente, a cota deve durar até a redefinição."),
        "Estimated exhaustion at the recent pace: ": localized(zhHant: "依近期用量推算的耗盡時間 ", ja: "最近のペースで使い切る予想時刻 ", ko: "최근 사용 속도 기준 예상 소진 시간 ", es: "Agotamiento estimado al ritmo reciente ", fr: "Épuisement prévu au rythme récent ", de: "Voraussichtlich aufgebraucht bei aktuellem Verbrauch um ", pt: "Previsão de esgotamento no ritmo recente "),
        "Estimates need at least 3 valid samples spanning 5 minutes with a change in usage.": localized(zhHant: "至少需要 3 筆有效樣本，時間跨度達 5 分鐘且用量有變化，才能預測。", ja: "予測には5分以上にわたる3件以上の有効な記録と、使用量の変化が必要です。", ko: "예측하려면 5분 이상에 걸친 유효한 표본이 최소 3개이고 사용량에 변화가 있어야 합니다.", es: "Se necesitan al menos 3 muestras válidas que abarquen 5 minutos o más y muestren un cambio en el uso.", fr: "Il faut au moins 3 relevés valides sur une période d’au moins 5 minutes avec une variation de consommation.", de: "Für eine Prognose sind mindestens 3 gültige Messwerte über mindestens 5 Minuten mit einer Nutzungsänderung nötig.", pt: "A estimativa exige pelo menos 3 amostras válidas ao longo de 5 minutos ou mais, com variação no uso."),
        "Notifications & history": localized(zhHant: "通知與歷史記錄", ja: "通知と履歴", ko: "알림 및 기록", es: "Avisos e historial", fr: "Notifications et historique", de: "Mitteilungen und Verlauf", pt: "Notificações e histórico"),
        "Keep local quota history": localized(zhHant: "在本機保留額度歷史", ja: "利用枠の履歴を端末に保存", ko: "기기에 할당량 기록 보관", es: "Guardar historial de cuota localmente", fr: "Conserver l’historique du quota en local", de: "Kontingentverlauf lokal speichern", pt: "Salvar histórico da cota neste dispositivo"),
        "Warn when quota runs low": localized(zhHant: "額度即將用完時提醒", ja: "利用枠の残りが少なくなったら通知", ko: "할당량이 부족해지면 경고", es: "Avisar si queda poca cuota", fr: "Alerter quand le quota est faible", de: "Bei knappem Kontingent warnen", pt: "Avisar quando a cota estiver baixa"),
        "Warning threshold": localized(zhHant: "提醒門檻", ja: "通知のしきい値", ko: "경고 기준", es: "Umbral de aviso", fr: "Seuil d’alerte", de: "Warnschwelle", pt: "Limite de alerta"),
        "Notify when quota recovers": localized(zhHant: "額度恢復時通知", ja: "利用枠が回復したら通知", ko: "할당량 회복 시 알림", es: "Avisar al recuperarse la cuota", fr: "Prévenir au rétablissement du quota", de: "Bei erneuter Verfügbarkeit benachrichtigen", pt: "Notificar quando a cota for restaurada"),
        "Warn if quota may run out before reset": localized(zhHant: "可能在重設前用完額度時提醒", ja: "リセット前に利用枠が尽きそうな場合に警告", ko: "초기화 전에 할당량이 소진될 수 있으면 경고", es: "Avisar si la cuota puede agotarse antes del reinicio", fr: "Alerter si le quota risque de s’épuiser avant sa réinitialisation", de: "Vor möglichem Verbrauch des Kontingents vor dem Reset warnen", pt: "Avisar se a cota puder acabar antes da redefinição"),
        "Hide personal information": localized(zhHant: "隱藏個人資訊", ja: "個人情報を非表示", ko: "개인 정보 숨기기", es: "Ocultar información personal", fr: "Masquer les informations personnelles", de: "Persönliche Daten ausblenden", pt: "Ocultar dados pessoais"),
        "History stays separate by account and source. Forecasts are estimates. Enabled low-quota alerts also include 10%.": localized(zhHant: "歷史記錄依帳號和來源分開保存。預測為估算值。啟用低額度提醒後，剩餘 10% 時也會提醒。", ja: "履歴はアカウントと取得先ごとに分けて保存します。予測は推定値です。残量警告をオンにすると、残り10%でも通知します。", ko: "기록은 계정과 출처별로 따로 보관합니다. 예측은 추정치입니다. 할당량 부족 알림을 켜면 잔여량 10%에서도 알립니다.", es: "El historial se separa por cuenta y fuente. Las previsiones son estimaciones. Si activas los avisos de cuota baja, se te avisará también al quedar un 10%.", fr: "L’historique est séparé par compte et par source. Les prévisions sont indicatives. Les alertes de quota faible se déclenchent aussi à 10% restants.", de: "Der Verlauf bleibt nach Konto und Quelle getrennt. Prognosen sind Schätzungen. Bei aktiven Warnungen wird auch bei 10% Restkontingent gewarnt.", pt: "O histórico fica separado por conta e fonte. As previsões são estimativas. Se os alertas de cota baixa estiverem ativos, haverá aviso também quando restarem 10%."),
        "Clear local quota history": localized(zhHant: "清除本機額度歷史", ja: "端末の利用枠履歴を消去", ko: "로컬 할당량 기록 지우기", es: "Borrar historial local de cuota", fr: "Effacer l’historique local du quota", de: "Lokalen Kontingentverlauf löschen", pt: "Limpar histórico local da cota"),
        " · Incomplete usage": localized(zhHant: " · 用量記錄不完整", ja: " · 使用量が不完全です", ko: " · 사용량 기록 불완전", es: " · Uso incompleto", fr: " · Consommation incomplète", de: " · Unvollständige Nutzung", pt: " · Uso incompleto"),
        "30-day token bar chart": localized(zhHant: "近 30 天 Token 用量長條圖", ja: "過去30日間のトークン使用量の棒グラフ", ko: "최근 30일 토큰 사용량 막대그래프", es: "Gráfico de barras de tokens de los últimos 30 días", fr: "Histogramme des tokens sur 30 jours", de: "Balkendiagramm des Tokenverbrauchs der letzten 30 Tage", pt: "Gráfico de barras de tokens dos últimos 30 dias"),
        "Session list": localized(zhHant: "工作階段清單", ja: "セッション一覧", ko: "세션 목록", es: "Lista de sesiones", fr: "Liste des sessions", de: "Sitzungsliste", pt: "Lista de sessões"),
        "Used ": localized(zhHant: "已用 ", ja: "使用済み ", ko: "사용량 ", es: "Usado ", fr: "Utilisé ", de: "Verbraucht ", pt: "Usado "),
        "Separate balance ": localized(zhHant: "其他餘額 ", ja: "別枠の残高 ", ko: "별도 잔액 ", es: "Saldo adicional ", fr: "Solde distinct ", de: "Separates Guthaben ", pt: "Saldo separado "),
        "Previous balance; refresh before automatic badge switching.": localized(zhHant: "上次的餘額。更新後角標才能自動切換。", ja: "前回の残高です。更新後にバッジが自動で切り替わります。", ko: "이전 잔액입니다. 새로 고쳐야 배지가 자동으로 전환됩니다.", es: "Saldo anterior. Actualiza para que el indicador cambie automáticamente.", fr: "Solde précédent. Actualisez pour que la pastille change automatiquement.", de: "Letzter Stand. Für den automatischen Anzeigenwechsel aktualisieren.", pt: "Saldo anterior. Atualize para o indicador mudar automaticamente."),
        "Plan limit reached; the badge shows credits.": localized(zhHant: "方案額度已用完，角標顯示點數。", ja: "プランの上限に達したため、バッジにクレジットを表示します。", ko: "요금제 한도에 도달해 배지에 크레딧이 표시됩니다.", es: "Límite del plan alcanzado. El indicador muestra créditos.", fr: "Limite du forfait atteinte. La pastille affiche les crédits.", de: "Tariflimit erreicht. Die Anzeige zeigt das Guthaben.", pt: "Limite do plano atingido. O indicador mostra créditos."),
        "The current source has not provided a balance.": localized(zhHant: "目前的來源未提供餘額。", ja: "現在の取得先から残高が提供されていません。", ko: "현재 출처에서 잔액을 제공하지 않았습니다.", es: "La fuente actual no ha indicado el saldo.", fr: "La source actuelle n’a pas fourni le solde.", de: "Die aktuelle Quelle hat keinen Kontostand gemeldet.", pt: "A fonte atual não informou o saldo."),
        "Unknown project": localized(zhHant: "未知專案", ja: "不明なプロジェクト", ko: "알 수 없는 프로젝트", es: "Proyecto desconocido", fr: "Projet inconnu", de: "Unbekanntes Projekt", pt: "Projeto desconhecido"),
        "Projects & sessions · Last 30 days": localized(zhHant: "專案與工作階段 · 近 30 天", ja: "プロジェクトとセッション · 過去30日", ko: "프로젝트 및 세션 · 최근 30일", es: "Proyectos y sesiones · Últimos 30 días", fr: "Projets et sessions · 30 derniers jours", de: "Projekte und Sitzungen · Letzte 30 Tage", pt: "Projetos e sessões · Últimos 30 dias"),
        "Loading projects and sessions…": localized(zhHant: "載入專案與工作階段中…", ja: "プロジェクトとセッションを読み込み中…", ko: "프로젝트 및 세션 불러오는 중…", es: "Cargando proyectos y sesiones…", fr: "Chargement des projets et sessions…", de: "Projekte und Sitzungen werden geladen…", pt: "Carregando projetos e sessões…"),
        "Details appear after a local scan completes.": localized(zhHant: "本機掃描完成後會顯示明細。", ja: "ローカルスキャンが完了すると詳細が表示されます。", ko: "로컬 스캔이 끝나면 세부 정보가 표시됩니다.", es: "Los detalles aparecerán al finalizar el análisis local.", fr: "Les détails s’afficheront après l’analyse locale.", de: "Details erscheinen nach dem lokalen Scan.", pt: "Os detalhes aparecem após a verificação local."),
        "Search project, path, session ID or model": localized(zhHant: "搜尋專案、路徑、工作階段 ID 或模型", ja: "プロジェクト、パス、セッション ID、モデルを検索", ko: "프로젝트, 경로, 세션 ID 또는 모델 검색", es: "Buscar por proyecto, ruta, ID de sesión o modelo", fr: "Rechercher par projet, chemin, ID de session ou modèle", de: "Projekt, Pfad, Sitzungs-ID oder Modell suchen", pt: "Buscar projeto, caminho, ID da sessão ou modelo"),
        "Projects": localized(zhHant: "專案", ja: "プロジェクト", ko: "프로젝트", es: "Proyectos", fr: "Projets", de: "Projekte", pt: "Projetos"),
        "Input, cache reads, cache writes, and output count separately toward total tokens. Costs are estimates, not subscription charges; ≥ marks partially priced usage.": localized(zhHant: "輸入、快取讀取、快取寫入與輸出分別計入 Token 總量。費用為估算值，與訂閱費分開。≥ 表示僅部分用量有定價。", ja: "入力、キャッシュの読み書き、出力はそれぞれ総トークン数に含まれます。費用は概算で、サブスクリプション料金とは別です。≥ は一部のみ計算済みです。", ko: "입력, 캐시 읽기, 캐시 쓰기, 출력을 총 토큰에 각각 더합니다. 비용은 구독료와 별개인 추정치입니다. ≥는 일부만 계산된 비용입니다.", es: "Entrada, lectura y escritura de caché y salida se suman por separado. El coste es estimado, aparte de la suscripción. ≥ indica que solo se ha calculado una parte.", fr: "Le total compte séparément l’entrée, la lecture et l’écriture du cache et la sortie. Coût estimé, hors abonnement. ≥ indique un coût partiel.", de: "Eingabe, Cache-Lesevorgänge, Cache-Schreibvorgänge und Ausgabe zählen einzeln. Geschätzte Kosten ohne Abo. ≥ kennzeichnet nur teilweise bepreiste Nutzung.", pt: "Entrada, leitura e gravação de cache e saída são somadas separadamente. O custo é estimado, à parte da assinatura. ≥ indica custo parcial."),
        "Cached tokens are included in input, not added again. Costs are model-price estimates, not subscription charges; ≥ marks partially priced usage.": localized(zhHant: "輸入已含快取 Token，總量不重複計算。費用按模型價格估算，與訂閱費分開。≥ 表示僅部分用量有定價。", ja: "キャッシュ済みトークンは入力に含まれ、二重に数えません。費用はモデル単価による概算で、サブスクリプション料金とは別です。≥ は一部のみ計算済みです。", ko: "캐시된 토큰은 입력에 포함되며 중복 합산하지 않습니다. 비용은 모델 단가로 추정하며 구독료와 별개입니다. ≥는 일부만 계산된 비용입니다.", es: "La entrada ya incluye los tokens en caché y no se cuentan dos veces. Coste estimado según el modelo, aparte de la suscripción. ≥ indica que solo se ha calculado una parte.", fr: "Les tokens en cache sont déjà inclus dans l’entrée et comptés une seule fois. Coût estimé au tarif du modèle, hors abonnement. ≥ indique un coût partiel.", de: "Cache-Token sind in der Eingabe enthalten und zählen nur einmal. Schätzung nach Modellpreis, ohne Abo. ≥ kennzeichnet nur teilweise bepreiste Nutzung.", pt: "Os tokens em cache já fazem parte da entrada e são contados uma só vez. Custo estimado pelo preço do modelo, à parte da assinatura. ≥ indica custo parcial."),
        "All projects": localized(zhHant: "所有專案", ja: "すべてのプロジェクト", ko: "모든 프로젝트", es: "Todos los proyectos", fr: "Tous les projets", de: "Alle Projekte", pt: "Todos os projetos"),
        "Project path unavailable in log": localized(zhHant: "記錄未提供專案路徑", ja: "ログにプロジェクトのパスがありません", ko: "로그에 프로젝트 경로 없음", es: "El registro no contiene la ruta del proyecto", fr: "Chemin du projet absent du journal", de: "Projektpfad fehlt im Protokoll", pt: "Caminho do projeto ausente no registro"),
        "Show more projects": localized(zhHant: "顯示更多專案", ja: "プロジェクトをさらに表示", ko: "프로젝트 더 보기", es: "Mostrar más proyectos", fr: "Afficher plus de projets", de: "Mehr Projekte anzeigen", pt: "Mostrar mais projetos"),
        "No matching sessions.": localized(zhHant: "找不到相符的工作階段。", ja: "一致するセッションはありません。", ko: "일치하는 세션이 없습니다.", es: "No hay sesiones coincidentes.", fr: "Aucune session correspondante.", de: "Keine passenden Sitzungen.", pt: "Nenhuma sessão correspondente."),
        "Session ": localized(zhHant: "工作階段 ", ja: "セッション ", ko: "세션 ", es: "Sesión ", fr: "Session ", de: "Sitzung ", pt: "Sessão "),
        "Activity time unavailable": localized(zhHant: "無活動時間記錄", ja: "活動時刻の記録なし", ko: "활동 시간 기록 없음", es: "Hora de actividad desconocida", fr: "Heure d’activité inconnue", de: "Aktivitätszeit unbekannt", pt: "Horário da atividade indisponível"),
        "Local token scan progress": localized(zhHant: "本機 Token 掃描進度", ja: "ローカルのトークンスキャン進捗", ko: "로컬 토큰 스캔 진행률", es: "Progreso del análisis local de tokens", fr: "Progression de l’analyse locale des tokens", de: "Fortschritt des lokalen Token-Scans", pt: "Progresso da verificação local de tokens"),
        "Scan complete 100% · ": localized(zhHant: "掃描完成 100% · ", ja: "スキャン完了 100% · ", ko: "스캔 완료 100% · ", es: "Análisis completo 100% · ", fr: "Analyse terminée à 100% · ", de: "Scan abgeschlossen 100% · ", pt: "Verificação concluída 100% · "),
        "Preparing scan…": localized(zhHant: "準備掃描…", ja: "スキャン準備中…", ko: "스캔 준비 중…", es: "Preparando análisis…", fr: "Préparation de l’analyse…", de: "Scan wird vorbereitet…", pt: "Preparando verificação…"),
        "Discovering session files…": localized(zhHant: "正在尋找工作階段檔案…", ja: "セッションファイルを検索中…", ko: "세션 파일 찾는 중…", es: "Buscando archivos de sesión…", fr: "Recherche des fichiers de session…", de: "Sitzungsdateien werden gesucht…", pt: "Buscando arquivos de sessão…"),
        "Validating and saving results…": localized(zhHant: "正在核對並儲存結果…", ja: "結果を検証して保存中…", ko: "결과 확인 및 저장 중…", es: "Validando y guardando resultados…", fr: "Vérification et enregistrement des résultats…", de: "Ergebnisse werden geprüft und gespeichert…", pt: "Validando e salvando os resultados…"),
        "Scan complete": localized(zhHant: "掃描完成", ja: "スキャン完了", ko: "스캔 완료", es: "Análisis completo", fr: "Analyse terminée", de: "Scan abgeschlossen", pt: "Verificação concluída"),
        "Expand account details": localized(zhHant: "展開帳號詳細資料", ja: "アカウントの詳細を展開", ko: "계정 세부 정보 펼치기", es: "Mostrar detalles de la cuenta", fr: "Afficher les détails du compte", de: "Kontodetails einblenden", pt: "Exibir detalhes da conta"),
        "Other": localized(zhHant: "其他", ja: "その他", ko: "기타", es: "Otros", fr: "Autres", de: "Sonstige", pt: "Outros"),
        ": Incomplete usage": localized(zhHant: "：用量記錄不完整", ja: "：使用量が不完全です", ko: ": 사용량 기록 불완전", es: ": Uso incompleto", fr: ": Consommation incomplète", de: ": Unvollständige Nutzung", pt: ": Uso incompleto"),
        "Incomplete usage; confirmed subtotal only": localized(zhHant: "用量記錄不完整，僅顯示已確認的小計", ja: "使用量が不完全です。確認済みの小計のみ表示", ko: "사용량 기록이 불완전해 확인된 소계만 표시합니다", es: "Uso incompleto. Solo se muestra el subtotal confirmado", fr: "Données incomplètes. Seul le sous-total confirmé est affiché", de: "Unvollständige Daten. Nur bestätigte Zwischensumme", pt: "Uso incompleto. Apenas o subtotal confirmado"),
        "No model details": localized(zhHant: "無模型明細", ja: "モデルの詳細なし", ko: "모델 세부 정보 없음", es: "Sin detalles del modelo", fr: "Aucun détail sur le modèle", de: "Keine Modelldetails", pt: "Sem detalhes do modelo"),
        "Credit balance": localized(zhHant: "點數餘額", ja: "クレジット残高", ko: "크레딧 잔액", es: "Saldo de créditos", fr: "Solde de crédits", de: "Guthaben", pt: "Saldo de créditos"),
        "Monthly credits remaining": localized(zhHant: "本月剩餘點數", ja: "今月の残りクレジット", ko: "이번 달 남은 크레딧", es: "Créditos restantes del mes", fr: "Crédits restants du mois", de: "Verbleibendes Monatsguthaben", pt: "Créditos restantes no mês"),
        "Credit balance unavailable": localized(zhHant: "無法取得點數餘額", ja: "クレジット残高を取得できません", ko: "크레딧 잔액 확인 불가", es: "Saldo de créditos no disponible", fr: "Solde de crédits indisponible", de: "Guthaben nicht verfügbar", pt: "Saldo de créditos indisponível"),
        "c means credits. Click for balance and plan limits.": localized(zhHant: "c 代表點數。按一下即可查看餘額與方案額度。", ja: "c はクレジットです。クリックして残高とプランの上限を確認できます。", ko: "c는 크레딧입니다. 클릭하면 잔액과 요금제 한도를 확인할 수 있습니다.", es: "c indica créditos. Haz clic para ver el saldo y los límites del plan.", fr: "c signifie crédits. Cliquez pour voir le solde et les limites du forfait.", de: "c steht für Credits. Klicken, um Guthaben und Tariflimits zu sehen.", pt: "c significa créditos. Clique para ver o saldo e os limites do plano."),
        "No expiry": localized(zhHant: "無到期日", ja: "有効期限なし", ko: "만료일 없음", es: "Sin caducidad", fr: "Sans expiration", de: "Unbefristet", pt: "Sem vencimento"),
        "No credits available": localized(zhHant: "尚無可用的重設次數", ja: "利用可能なリセットなし", ko: "사용 가능한 초기화 횟수 없음", es: "Sin reinicios disponibles", fr: "Aucune réinitialisation disponible", de: "Keine Resets verfügbar", pt: "Nenhuma redefinição disponível"),
        "%1 left": localized(zhHant: "剩餘 %1", ja: "残り %1", ko: "잔여 %1", es: "Queda %1", fr: "Reste %1", de: "Verbleibend %1", pt: "Restam %1"),
        "Codex quota": localized(zhHant: "Codex 額度", ja: "Codex の利用枠", ko: "Codex 할당량", es: "Cuota de Codex", fr: "Quota Codex", de: "Codex-Kontingent", pt: "Cota do Codex"),
        "Monthly credit limit · ": localized(zhHant: "每月點數上限 · ", ja: "月間クレジット上限 · ", ko: "월간 크레딧 한도 · ", es: "Límite mensual de créditos · ", fr: "Plafond mensuel de crédits · ", de: "Monatliches Guthabenlimit · ", pt: "Limite mensal de créditos · "),
        "Credits ": localized(zhHant: "點數餘額 ", ja: "クレジット ", ko: "크레딧 ", es: "Créditos ", fr: "Crédits ", de: "Guthaben ", pt: "Créditos "),
        "Not signed in to Codex. Sign in with Codex or add an account.": localized(zhHant: "尚未登入 Codex。請登入 Codex 或新增帳號。", ja: "Codex に未ログインです。ログインするか、アカウントを追加してください。", ko: "Codex에 로그인하지 않았습니다. 로그인하거나 계정을 추가하세요.", es: "Sin sesión en Codex. Inicia sesión o añade una cuenta.", fr: "Aucune connexion à Codex. Connectez-vous ou ajoutez un compte.", de: "Nicht bei Codex angemeldet. Anmelden oder ein Konto hinzufügen.", pt: "Sem login no Codex. Entre ou adicione uma conta."),
        "Signed in with an API key; subscription quota is unavailable.": localized(zhHant: "目前以 API 金鑰登入，無法讀取訂閱額度。", ja: "API キーでログイン中のため、サブスクリプションの利用枠を取得できません。", ko: "API 키로 로그인해 구독 할당량을 확인할 수 없습니다.", es: "Has accedido con una clave de API. La cuota de suscripción no está disponible.", fr: "Connexion par clé API. Le quota d’abonnement est indisponible.", de: "Anmeldung per API-Schlüssel. Das Abo-Kontingent ist nicht verfügbar.", pt: "Login com chave de API. A cota da assinatura está indisponível."),
        "Sign-in expired. Sign in to Codex again.": localized(zhHant: "登入已過期。請重新登入 Codex。", ja: "ログインの有効期限が切れました。Codex に再ログインしてください。", ko: "로그인이 만료되었습니다. Codex에 다시 로그인하세요.", es: "La sesión ha caducado. Vuelve a entrar en Codex.", fr: "Session expirée. Reconnectez-vous à Codex.", de: "Anmeldung abgelaufen. Erneut bei Codex anmelden.", pt: "O login expirou. Entre novamente no Codex."),
        "Some logs are unavailable. Showing the last confirmed usage.": localized(zhHant: "部分記錄無法讀取，顯示上次確認的用量。", ja: "一部のログを読み取れません。前回確認した使用量を表示します。", ko: "일부 로그를 읽을 수 없어 마지막으로 확인된 사용량을 표시합니다.", es: "Algunos registros no están disponibles. Se muestra el último uso confirmado.", fr: "Certains journaux sont indisponibles. Dernière consommation confirmée affichée.", de: "Einige Protokolle sind nicht verfügbar. Angezeigt wird der letzte bestätigte Verbrauch.", pt: "Alguns registros estão indisponíveis. Exibindo o último uso confirmado."),
        "Some logs are unavailable. No confirmed usage yet.": localized(zhHant: "部分記錄無法讀取，尚無已確認的用量。", ja: "一部のログを読み取れません。確認済みの使用量はまだありません。", ko: "일부 로그를 읽을 수 없으며 아직 확인된 사용량이 없습니다.", es: "Algunos registros no están disponibles. Aún no hay uso confirmado.", fr: "Certains journaux sont indisponibles. Aucune consommation confirmée pour le moment.", de: "Einige Protokolle sind nicht verfügbar. Noch keine bestätigten Verbrauchsdaten.", pt: "Alguns registros estão indisponíveis. Ainda não há uso confirmado."),
        "Waiting for a local scan; unavailable usage does not mean zero.": localized(zhHant: "等待本機掃描。暫無資料不代表用量為零。", ja: "ローカルスキャンの待機中です。データがなくても使用量がゼロとは限りません。", ko: "로컬 스캔 대기 중입니다. 데이터가 없어도 사용량이 0인 것은 아닙니다.", es: "Esperando el análisis local. Que falten datos no significa que el uso sea cero.", fr: "Analyse locale en attente. L’absence de données ne signifie pas une consommation nulle.", de: "Lokaler Scan steht aus. Fehlende Daten bedeuten nicht, dass der Verbrauch null ist.", pt: "Aguardando a verificação local. A falta de dados não significa uso zero."),
        "Some records are incomplete. Only confirmed usage is shown.": localized(zhHant: "部分記錄不完整，僅顯示已確認的用量。", ja: "一部の記録が不完全です。確認済みの使用量のみ表示します。", ko: "일부 기록이 불완전해 확인된 사용량만 표시합니다.", es: "Hay registros incompletos. Solo se muestra el uso confirmado.", fr: "Certains relevés sont incomplets. Seule la consommation confirmée est affichée.", de: "Einige Datensätze sind unvollständig. Nur bestätigte Nutzung wird angezeigt.", pt: "Alguns registros estão incompletos. Apenas o uso confirmado é exibido."),
        "Last confirmed · ": localized(zhHant: "上次確認 · ", ja: "前回の確認 · ", ko: "마지막 확인 · ", es: "Última confirmación · ", fr: "Dernière confirmation · ", de: "Zuletzt bestätigt · ", pt: "Última confirmação · "),
        "Scan complete · ": localized(zhHant: "掃描完成 · ", ja: "スキャン完了 · ", ko: "스캔 완료 · ", es: "Análisis completo · ", fr: "Analyse terminée · ", de: "Scan abgeschlossen · ", pt: "Verificação concluída · "),
        "Read failed": localized(zhHant: "讀取失敗", ja: "読み取り失敗", ko: "읽기 실패", es: "Error de lectura", fr: "Échec de la lecture", de: "Lesefehler", pt: "Falha na leitura"),
        "Not scanned yet": localized(zhHant: "尚未掃描", ja: "未スキャン", ko: "아직 스캔하지 않음", es: "Sin analizar", fr: "Pas encore analysé", de: "Noch nicht gescannt", pt: "Ainda não verificado"),
        "No local Codex usage records in the last 30 days.": localized(zhHant: "近 30 天找不到本機 Codex 用量記錄。", ja: "過去30日間の Codex の使用記録がこの端末にありません。", ko: "최근 30일간 이 기기에 Codex 사용 기록이 없습니다.", es: "Sin registros locales de uso de Codex en los últimos 30 días.", fr: "Aucun usage local de Codex enregistré ces 30 derniers jours.", de: "Keine lokalen Codex-Nutzungsdaten für die letzten 30 Tage.", pt: "Nenhum registro local de uso do Codex nos últimos 30 dias."),
        "Add": localized(zhHant: "新增", ja: "追加", ko: "추가", es: "Añadir", fr: "Ajouter", de: "Hinzufügen", pt: "Adicionar"),
        "Waiting to refresh": localized(zhHant: "等待更新", ja: "更新待ち", ko: "새로 고침 대기 중", es: "Pendiente de actualizar", fr: "Actualisation en attente", de: "Aktualisierung ausstehend", pt: "Aguardando atualização"),
        "Sign in to Codex first": localized(zhHant: "請先登入 Codex", ja: "先に Codex にログインしてください", ko: "먼저 Codex에 로그인하세요", es: "Inicia sesión en Codex primero", fr: "Connectez-vous d’abord à Codex", de: "Zuerst bei Codex anmelden", pt: "Entre primeiro no Codex"),
        "Codex credentials are unavailable. Sign in to Codex and try again.": localized(zhHant: "無法取得 Codex 憑證。請登入 Codex 後重試。", ja: "Codex の認証情報を取得できません。Codex にログインして再試行してください。", ko: "Codex 인증 정보를 사용할 수 없습니다. Codex에 로그인한 뒤 다시 시도하세요.", es: "Credenciales de Codex no disponibles. Inicia sesión en Codex e inténtalo de nuevo.", fr: "Identifiants Codex indisponibles. Connectez-vous à Codex et réessayez.", de: "Codex-Anmeldedaten nicht verfügbar. Bei Codex anmelden und erneut versuchen.", pt: "Credenciais do Codex indisponíveis. Entre no Codex e tente de novo."),
        "Local Codex session logs grouped by project path, across accounts. Only confirmed scanned usage is included.": localized(zhHant: "依專案路徑彙總本機所有帳號的 Codex 工作階段記錄，僅計入掃描已確認的用量。", ja: "この端末の全アカウントの Codex セッションログをプロジェクトのパス別に集計します。スキャンで確認した使用量のみを含みます。", ko: "이 기기의 모든 계정에서 Codex 세션 로그를 프로젝트 경로별로 집계합니다. 스캔으로 확인된 사용량만 포함합니다.", es: "Registros locales de Codex de todas las cuentas por ruta de proyecto. Solo se incluye el uso confirmado por el análisis.", fr: "Journaux Codex locaux de tous les comptes regroupés par chemin de projet. Seule la consommation confirmée par l’analyse est incluse.", de: "Lokale Codex-Sitzungen aller Konten nach Projektpfad. Nur beim Scan bestätigter Verbrauch zählt.", pt: "Registros locais de sessões do Codex de todas as contas por caminho do projeto. Só entra o uso confirmado pela verificação."),
        "No Codex session usage in the last 30 days.": localized(zhHant: "近 30 天沒有可統計的 Codex 工作階段。", ja: "過去30日間に集計対象の Codex セッションはありません。", ko: "최근 30일간 집계할 Codex 세션이 없습니다.", es: "Sin uso registrado en sesiones de Codex en los últimos 30 días.", fr: "Aucun usage de session Codex enregistré ces 30 derniers jours.", de: "Keine Codex-Sitzungsnutzung in den letzten 30 Tagen erfasst.", pt: "Nenhum uso registrado em sessões do Codex nos últimos 30 dias."),
        "Local Claude session logs grouped by project path, across accounts. Only confirmed scanned usage is included.": localized(zhHant: "依專案路徑彙總本機所有帳號的 Claude 工作階段記錄，僅計入掃描已確認的用量。", ja: "この端末の全アカウントの Claude セッションログをプロジェクトのパス別に集計します。スキャンで確認した使用量のみを含みます。", ko: "이 기기의 모든 계정에서 Claude 세션 로그를 프로젝트 경로별로 집계합니다. 스캔으로 확인된 사용량만 포함합니다.", es: "Registros locales de Claude de todas las cuentas por ruta de proyecto. Solo se incluye el uso confirmado por el análisis.", fr: "Journaux Claude locaux de tous les comptes regroupés par chemin de projet. Seule la consommation confirmée par l’analyse est incluse.", de: "Lokale Claude-Sitzungen aller Konten nach Projektpfad. Nur beim Scan bestätigter Verbrauch zählt.", pt: "Registros locais de sessões do Claude de todas as contas por caminho do projeto. Só entra o uso confirmado pela verificação."),
        "No Claude session usage in the last 30 days.": localized(zhHant: "近 30 天沒有可統計的 Claude 工作階段。", ja: "過去30日間に集計対象の Claude セッションはありません。", ko: "최근 30일간 집계할 Claude 세션이 없습니다.", es: "Sin uso registrado en sesiones de Claude en los últimos 30 días.", fr: "Aucun usage de session Claude enregistré ces 30 derniers jours.", de: "Keine Claude-Sitzungsnutzung in den letzten 30 Tagen erfasst.", pt: "Nenhum uso registrado em sessões do Claude nos últimos 30 dias."),
        "%1 available": localized(zhHant: "可用 %1 次", ja: "残り %1 回", ko: "%1회 사용 가능", es: "Disponibles %1", fr: "Disponibles %1", de: "Verfügbar %1", pt: "Disponíveis %1"),
        "Input %1 · Cached %2 · Output %3": localized(zhHant: "輸入 %1 · 快取 %2 · 輸出 %3", ja: "入力 %1 · キャッシュ %2 · 出力 %3", ko: "입력 %1 · 캐시 %2 · 출력 %3", es: "Entrada %1 · Caché %2 · Salida %3", fr: "Entrée %1 · Cache %2 · Sortie %3", de: "Eingabe %1 · Cache %2 · Ausgabe %3", pt: "Entrada %1 · Cache %2 · Saída %3"),
        "Cache writes %1": localized(zhHant: "快取寫入 %1", ja: "キャッシュ書き込み %1", ko: "캐시 쓰기 %1", es: "Escrituras en caché %1", fr: "Écritures en cache %1", de: "Cache-Schreibvorgänge %1", pt: "Gravações em cache %1"),
        "Show more sessions (1 remaining)": localized(zhHant: "顯示更多工作階段（尚餘 1）", ja: "さらに表示（残り 1 件）", ko: "세션 더 보기(1개 남음)", es: "Mostrar más sesiones (queda 1)", fr: "Voir plus de sessions (1 restante)", de: "Weitere Sitzungen (noch 1)", pt: "Mostrar mais sessões (resta 1)"),
        "Show more sessions (%1 remaining)": localized(zhHant: "顯示更多工作階段（尚餘 %1）", ja: "さらに表示（残り %1 件）", ko: "세션 더 보기(%1개 남음)", es: "Mostrar más sesiones (quedan %1)", fr: "Voir plus de sessions (%1 restantes)", de: "Weitere Sitzungen (noch %1)", pt: "Mostrar mais sessões (restam %1)"),
        "Agent Activity": localized(zhHant: "Agent 執行詳情", ja: "Agent の実行状況", ko: "Agent 활동 세부 정보", es: "Actividad del Agent", fr: "Activité de l'agent", de: "Agentenaktivität", pt: "Atividade do Agent"),
        "Status": localized(zhHant: "狀態", ja: "状態", ko: "상태", es: "Estado", fr: "État", de: "Status", pt: "Status"),
        "Style": localized(zhHant: "樣式", ja: "スタイル", ko: "스타일", es: "Estilo", fr: "Style", de: "Stil", pt: "Estilo"),
        "Signals": localized(zhHant: "燈效", ja: "信号", ko: "신호", es: "Señales", fr: "Signaux", de: "Signale", pt: "Sinais"),
        "Effects": localized(zhHant: "燈效", ja: "エフェクト", ko: "등 효과", es: "Efectos", fr: "Effets", de: "Effekte", pt: "Efeitos"),
        "Connect": localized(zhHant: "連接", ja: "接続", ko: "연결", es: "Conectar", fr: "Connexion", de: "Verbinden", pt: "Conectar"),
        "Advanced": localized(zhHant: "進階", ja: "詳細", ko: "고급", es: "Avanzado", fr: "Avancé", de: "Erweitert", pt: "Avançado"),
        "Advanced Settings": localized(zhHant: "進階設定", ja: "詳細設定", ko: "고급 설정", es: "Ajustes avanzados", fr: "Réglages avancés", de: "Erweiterte Einstellungen", pt: "Configurações avançadas"),
        "About": localized(zhHant: "關於", ja: "情報", ko: "정보", es: "Acerca de", fr: "À propos", de: "Info", pt: "Sobre"),
        "Updated": localized(zhHant: "更新", ja: "更新", ko: "업데이트", es: "Actualizado", fr: "Mis à jour", de: "Aktualisiert", pt: "Atualizado"),
        "Live": localized(zhHant: "即時", ja: "ライブ", ko: "실시간", es: "En vivo", fr: "Direct", de: "Live", pt: "Ao vivo"),
        "Refresh": localized(zhHant: "重新整理", ja: "更新", ko: "새로고침", es: "Actualizar", fr: "Actualiser", de: "Aktualisieren", pt: "Atualizar"),
        "Live monitoring": localized(zhHant: "即時監控", ja: "ライブ監視", ko: "실시간 모니터링", es: "Supervisión en vivo", fr: "Surveillance en direct", de: "Live-Überwachung", pt: "Monitoramento ao vivo"),
        "sessions": localized(zhHant: "個會話", ja: "セッション", ko: "세션", es: "sesiones", fr: "sessions", de: "Sitzungen", pt: "sessões"),
        "Active Sessions": localized(zhHant: "目前會話", ja: "現在のセッション", ko: "현재 세션", es: "Sesiones activas", fr: "Sessions actives", de: "Aktive Sitzungen", pt: "Sessões ativas"),
        "Recent Events": localized(zhHant: "最近事件", ja: "最近のイベント", ko: "최근 이벤트", es: "Eventos recientes", fr: "Événements récents", de: "Letzte Ereignisse", pt: "Eventos recentes"),
        "Recent Event": localized(zhHant: "最近事件", ja: "最近のイベント", ko: "최근 이벤트", es: "Evento reciente", fr: "Événement récent", de: "Letztes Ereignis", pt: "Evento recente"),
        "Session": localized(zhHant: "會話", ja: "セッション", ko: "세션", es: "Sesión", fr: "Session", de: "Sitzung", pt: "Sessão"),
        "The status bar updates automatically when an agent reports activity.": localized(zhHant: "收到 Agent 事件後，狀態列會自動更新。", ja: "Agent のイベントで自動更新します。", ko: "Agent 이벤트를 받으면 상태 막대가 자동으로 업데이트됩니다.", es: "La barra se actualiza automáticamente cuando un Agent informa actividad.", fr: "La barre se met à jour quand un agent signale une activité.", de: "Die Statusleiste aktualisiert sich, wenn ein Agent Aktivität meldet.", pt: "A barra atualiza automaticamente quando um Agent relata atividade."),
        "No recent events yet": localized(zhHant: "尚無最近事件", ja: "イベントなし", ko: "최근 이벤트가 아직 없습니다", es: "Aún no hay eventos recientes", fr: "Aucun événement récent", de: "Noch keine Ereignisse", pt: "Ainda sem eventos recentes"),
        "After connection, events from Codex, Claude Code, or other agents appear here.": localized(zhHant: "連接後，Codex、Claude Code 或其他 Agent 的事件會顯示在這裡。", ja: "接続後、Agent のイベントがここに表示されます。", ko: "연결 후 Codex, Claude Code 또는 다른 Agent의 이벤트가 여기에 표시됩니다.", es: "Tras conectar, aquí aparecerán eventos de Codex, Claude Code u otros agentes.", fr: "Après connexion, les événements de Codex, de Claude Code ou d’autres agents apparaissent ici.", de: "Nach der Verbindung erscheinen hier Ereignisse von Codex, Claude Code oder anderen Agents.", pt: "Depois de conectar, eventos do Codex, Claude Code ou outros agentes aparecem aqui."),
        "Start at login": localized(zhHant: "登入時啟動", ja: "ログイン時に起動", ko: "로그인 시 시작", es: "Iniciar al entrar", fr: "Lancer à l’ouverture de session", de: "Beim Anmelden starten", pt: "Iniciar no login"),
        "Open Agent Signal Bar automatically after macOS login": localized(zhHant: "登入 macOS 後自動開啟 Agent Signal Bar", ja: "macOS ログイン後に Agent Signal Bar を自動で開きます", ko: "macOS 로그인 후 Agent Signal Bar를 자동으로 엽니다", es: "Abrir Agent Signal Bar automáticamente al iniciar sesión en macOS", fr: "Ouvrir Agent Signal Bar automatiquement après la connexion macOS", de: "Agent Signal Bar nach der macOS-Anmeldung automatisch öffnen", pt: "Abrir Agent Signal Bar automaticamente após login no macOS"),
        "Low power mode": localized(zhHant: "低功耗模式", ja: "低電力モード", ko: "저전력 모드", es: "Modo de bajo consumo", fr: "Mode économie d'énergie", de: "Energiesparmodus", pt: "Modo de baixo consumo"),
        "Reduce background polling and animation refresh while the app stays running.": localized(zhHant: "降低背景輪詢和動畫更新頻率，適合長時間常駐。", ja: "常駐中のバックグラウンド確認とアニメーション更新を減らします。", ko: "앱이 계속 실행되는 동안 백그라운드 확인과 애니메이션 새로고침을 줄입니다.", es: "Reduce la comprobación en segundo plano y la actualización de animaciones mientras la app sigue abierta.", fr: "Réduit les vérifications en arrière-plan et le rafraîchissement des animations quand l’app reste ouverte.", de: "Reduziert Hintergrundabfragen und Animationsaktualisierungen, während die App weiterläuft.", pt: "Reduz a verificação em segundo plano e a atualização das animações enquanto o app continua aberto."),
        "New Zealand": localized(zhHant: "紐西蘭", ja: "ニュージーランド", ko: "뉴질랜드", es: "Nueva Zelanda", fr: "Nouvelle-Zélande", de: "Neuseeland", pt: "Nova Zelândia"),
        "New Zealand original mode": localized(zhHant: "紐西蘭原版模式", ja: "ニュージーランド原版モード", ko: "뉴질랜드 원본 모드", es: "Modo original de Nueva Zelanda", fr: "Mode original néo-zélandais", de: "Neuseeland-Originalmodus", pt: "Modo original da Nova Zelândia"),
        "Use the original New Zealand pedestrian crossing cadence and switch completion and blink sounds to New Zealand.": localized(zhHant: "依照紐西蘭行人紅綠燈節奏慢閃，並將完成音和閃爍音切換為紐西蘭。", ja: "ニュージーランドの歩行者信号の周期を使い、完了音と点滅音をニュージーランドに切り替えます。", ko: "뉴질랜드 보행자 신호등 박자로 느리게 깜박이고 완료음과 깜박임음을 뉴질랜드로 바꿉니다.", es: "Usa la cadencia original del cruce peatonal de Nueva Zelanda y cambia los sonidos de finalización y parpadeo a Nueva Zelanda.", fr: "Reprend le rythme des passages piétons néo-zélandais et applique le son Nouvelle-Zélande à la fin et au clignotement.", de: "Nutzt den originalen Neuseeland-Takt für Fußgängerampeln und stellt Abschluss- und Blinktöne auf Neuseeland um.", pt: "Usa a cadência original das travessias de pedestres da Nova Zelândia e muda os sons de conclusão e piscar para Nova Zelândia."),
        "Open Agent": localized(zhHant: "開啟 Agent", ja: "Agent を開く", ko: "Agent 열기", es: "Abrir Agent", fr: "Ouvrir l'agent", de: "Agent öffnen", pt: "Abrir Agent"),
        "Status Bar": localized(zhHant: "狀態列", ja: "ステータスバー", ko: "상태 막대", es: "Barra de estado", fr: "Barre d'état", de: "Statusleiste", pt: "Barra de status"),
        "Show status bar signal": localized(zhHant: "顯示狀態列信號", ja: "信号を表示", ko: "상태 막대 신호 표시", es: "Mostrar señal en la barra", fr: "Afficher le signal dans la barre", de: "Signal in der Statusleiste anzeigen", pt: "Mostrar sinal na barra"),
        "Hold Command and drag the status bar signal to move its position.": localized(zhHant: "按住 Command 並拖動狀態列信號燈，即可調整它在狀態列中的位置。", ja: "Command キーを押しながらステータスバー信号をドラッグすると位置を移動できます。", ko: "Command 키를 누른 채 상태 막대 신호를 드래그하면 위치를 옮길 수 있습니다.", es: "Mantén Command y arrastra la señal de la barra de estado para moverla.", fr: "Maintenez Command et faites glisser le signal de la barre d'état pour le déplacer.", de: "Halte Command gedrückt und ziehe das Signal in der Statusleiste, um es zu verschieben.", pt: "Segure Command e arraste o sinal da barra de status para mover a posição."),
        "Agent Sources": localized(zhHant: "Agent 來源", ja: "Agent ソース", ko: "Agent 소스", es: "Fuentes de Agent", fr: "Sources d'agent", de: "Agentenquellen", pt: "Fontes de Agent"),
        "Automatically detects local Codex activity": localized(zhHant: "自動識別本機 Codex 活動", ja: "ローカル Codex を自動検出", ko: "로컬 Codex 활동 자동 감지", es: "Detecta actividad local de Codex", fr: "Détecte l’activité locale de Codex", de: "Erkennt lokale Codex-Aktivität automatisch", pt: "Detecta atividade local do Codex"),
        "Automatically detect local Codex Desktop activity": localized(zhHant: "自動識別本機 Codex Desktop 活動", ja: "ローカル Codex Desktop を自動検出", ko: "로컬 Codex Desktop 활동 자동 감지", es: "Detectar actividad local de Codex Desktop", fr: "Détecter l’activité locale de Codex Desktop", de: "Lokale Aktivität von Codex Desktop automatisch erkennen", pt: "Detectar atividade local do Codex Desktop"),
        "Codex Desktop is detected automatically; Claude running state comes from Claude Code hooks": localized(zhHant: "Codex Desktop 自動識別；Claude 執行狀態來自 Claude Code Hook", ja: "Codex Desktop は自動検出、Claude は Hook から取得", ko: "Codex Desktop은 자동 감지되고 Claude 실행 상태는 Claude Code Hook에서 옵니다", es: "Codex Desktop se detecta automáticamente; Claude viene de hooks de Claude Code", fr: "Codex Desktop est détecté automatiquement. Les hooks de Claude Code indiquent l’état de Claude.", de: "Codex Desktop wird automatisch erkannt. Die Hooks von Claude Code melden den Status von Claude.", pt: "Codex Desktop é detectado automaticamente; Claude vem dos hooks do Claude Code"),
        "Monitor Codex Desktop": localized(zhHant: "監控 Codex Desktop", ja: "Codex Desktop を監視", ko: "Codex Desktop 모니터링", es: "Supervisar Codex Desktop", fr: "Surveiller Codex Desktop", de: "Codex Desktop überwachen", pt: "Monitorar Codex Desktop"),
        "Connected by hooks and merged into the same signal light": localized(zhHant: "透過 Hook 接入，狀態會彙總到同一個紅綠燈", ja: "Hook で接続し、同じ信号灯に統合します", ko: "Hook으로 연결되어 같은 신호등에 합쳐집니다", es: "Conectado por hooks y combinado en la misma luz", fr: "Connecté par hooks et fusionné dans le même signal", de: "Per Hooks verbunden und im selben Signal zusammengeführt", pt: "Conectado por hooks e combinado no mesmo sinal"),
        "Install": localized(zhHant: "安裝", ja: "インストール", ko: "설치", es: "Instalar", fr: "Installer", de: "Installieren", pt: "Instalar"),
        "Local Scripts / Other Agents": localized(zhHant: "本機腳本 / 其他 Agent", ja: "ローカルスクリプト / 他の Agent", ko: "로컬 스크립트 / 다른 Agent", es: "Scripts locales / Otros agentes", fr: "Scripts locaux / Autres agents", de: "Lokale Skripte / Andere Agents", pt: "Scripts locais / Outros agentes"),
        "Report state with the command or generic JSON events": localized(zhHant: "透過接入命令或通用 JSON 事件上報狀態", ja: "接続コマンドまたは汎用 JSON イベントで状態を送信", ko: "접속 명령 또는 일반 JSON 이벤트로 상태 보고", es: "Reporta estado con el comando o eventos JSON genéricos", fr: "Signaler l’état avec la commande ou des événements JSON génériques", de: "Status per Befehl oder mit allgemeinen JSON-Ereignissen melden", pt: "Envia estado com o comando ou eventos JSON genéricos"),
        "Copy Command": localized(zhHant: "複製接入命令", ja: "コマンドをコピー", ko: "명령 복사", es: "Copiar comando", fr: "Copier la commande", de: "Befehl kopieren", pt: "Copiar comando"),
        "Connection result": localized(zhHant: "連接結果", ja: "接続結果", ko: "연결 결과", es: "Resultado de conexión", fr: "Résultat de connexion", de: "Verbindungsergebnis", pt: "Resultado da conexão"),
        "Connected": localized(zhHant: "已連接", ja: "接続済み", ko: "연결됨", es: "Conectado", fr: "Connecté", de: "Verbunden", pt: "Conectado"),
        "Needs install": localized(zhHant: "需要安裝", ja: "インストールが必要", ko: "설치 필요", es: "Necesita instalación", fr: "Installation requise", de: "Installation nötig", pt: "Precisa instalar"),
        "Hook updated": localized(zhHant: "已更新", ja: "更新済み", ko: "업데이트됨", es: "Actualizado", fr: "Mis à jour", de: "Aktualisiert", pt: "Atualizado"),
        "Completed": localized(zhHant: "已完成", ja: "完了", ko: "완료", es: "Completado", fr: "Terminé", de: "Abgeschlossen", pt: "Concluído"),
        "Check complete": localized(zhHant: "檢查完成", ja: "確認完了", ko: "검사 완료", es: "Comprobación lista", fr: "Vérification terminée", de: "Prüfung abgeschlossen", pt: "Verificação concluída"),
        "Install complete": localized(zhHant: "安裝完成", ja: "インストール完了", ko: "설치 완료", es: "Instalación lista", fr: "Installation terminée", de: "Installation abgeschlossen", pt: "Instalação concluída"),
        "Uninstall complete": localized(zhHant: "卸載完成", ja: "アンインストール完了", ko: "제거 완료", es: "Desinstalación lista", fr: "Désinstallation terminée", de: "Deinstallation abgeschlossen", pt: "Desinstalação concluída"),
        "Removed": localized(zhHant: "已移除", ja: "削除済み", ko: "제거됨", es: "Eliminado", fr: "Supprimé", de: "Entfernt", pt: "Removido"),
        "Nothing to remove": localized(zhHant: "無需卸載", ja: "削除不要", ko: "제거할 항목 없음", es: "Nada que eliminar", fr: "Rien à supprimer", de: "Nichts zu entfernen", pt: "Nada para remover"),
        "Config file": localized(zhHant: "設定檔", ja: "設定ファイル", ko: "설정 파일", es: "Archivo de configuración", fr: "Fichier de configuration", de: "Konfigurationsdatei", pt: "Arquivo de configuração"),
        "No files were written. Click Install to apply changes.": localized(zhHant: "尚未寫入檔案，點擊安裝連接套用更改。", ja: "ファイルは未変更です。インストールで変更を適用します。", ko: "파일은 아직 쓰지 않았습니다. 설치를 눌러 적용하세요.", es: "No se escribieron archivos. Haz clic en Instalar para aplicar.", fr: "Aucun fichier écrit. Cliquez sur Installer pour appliquer.", de: "Keine Dateien geschrieben. Mit Installieren anwenden.", pt: "Nenhum arquivo foi escrito. Clique em Instalar para aplicar."),
        "Connections are ready.": localized(zhHant: "連接已準備好。", ja: "接続は準備できています。", ko: "연결이 준비되었습니다.", es: "Las conexiones están listas.", fr: "Les connexions sont prêtes.", de: "Verbindungen sind bereit.", pt: "Conexões prontas."),
        "Hooks are up to date.": localized(zhHant: "Hook 已是最新。", ja: "Hooks は最新です。", ko: "Hook이 최신 상태입니다.", es: "Los hooks están actualizados.", fr: "Les hooks sont à jour.", de: "Hooks sind aktuell.", pt: "Hooks atualizados."),
        "Hooks removed.": localized(zhHant: "Hook 已移除。", ja: "Hooks を削除しました。", ko: "Hook이 제거되었습니다.", es: "Hooks eliminados.", fr: "Hooks supprimés.", de: "Hooks entfernt.", pt: "Hooks removidos."),
        "Language": localized(zhHant: "語言", ja: "言語", ko: "언어", es: "Idioma", fr: "Langue", de: "Sprache", pt: "Idioma"),
        "Theme": localized(zhHant: "主題", ja: "テーマ", ko: "테마", es: "Tema", fr: "Thème", de: "Theme", pt: "Tema"),
        "Liquid glass": localized(zhHant: "液態玻璃", ja: "リキッドグラス", ko: "리퀴드 글래스", es: "Cristal líquido", fr: "Verre liquide", de: "Liquid Glass", pt: "Vidro líquido"),
        "Liquid glass strength": localized(zhHant: "液態玻璃強度", ja: "リキッドグラス強度", ko: "리퀴드 글래스 강도", es: "Intensidad del cristal líquido", fr: "Intensité du verre liquide", de: "Stärke von Liquid Glass", pt: "Intensidade do vidro líquido"),
        "Follow System": localized(zhHant: "跟隨系統", ja: "システム連動", ko: "시스템 따르기", es: "Seguir sistema", fr: "Suivre le système", de: "System folgen", pt: "Seguir sistema"),
        "Reduced": localized(zhHant: "減弱", ja: "控えめ", ko: "약하게", es: "Reducido", fr: "Réduit", de: "Reduziert", pt: "Reduzido"),
        "Enhanced": localized(zhHant: "增強", ja: "強調", ko: "강화", es: "Mejorado", fr: "Renforcé", de: "Verstärkt", pt: "Reforçado"),
        "Light": localized(zhHant: "淺色", ja: "ライト", ko: "밝게", es: "Claro", fr: "Clair", de: "Hell", pt: "Claro"),
        "Dark": localized(zhHant: "深色", ja: "ダーク", ko: "어둡게", es: "Oscuro", fr: "Sombre", de: "Dunkel", pt: "Escuro"),
        "Status bar style": localized(zhHant: "狀態列風格", ja: "表示スタイル", ko: "상태 막대 스타일", es: "Estilo de barra", fr: "Style de barre", de: "Statusleistenstil", pt: "Estilo da barra"),
        "Menu bar presentation": localized(zhHant: "選單列顯示方式", ja: "メニューバーの表示", ko: "메뉴 막대 표시 방식", es: "Vista de la barra de menús", fr: "Affichage de la barre des menus", de: "Menüleistendarstellung", pt: "Apresentação da barra de menus"),
        "System Menu": localized(zhHant: "系統選單", ja: "システムメニュー", ko: "시스템 메뉴", es: "Menú del sistema", fr: "Menu système", de: "Systemmenü", pt: "Menu do sistema"),
        "Card Panel": localized(zhHant: "卡片面板", ja: "カードパネル", ko: "카드 패널", es: "Panel de tarjetas", fr: "Panneau de cartes", de: "Kartenansicht", pt: "Painel de cartões"),
        "Direction": localized(zhHant: "方向", ja: "方向", ko: "방향", es: "Dirección", fr: "Direction", de: "Richtung", pt: "Direção"),
        "Dot breathing": localized(zhHant: "圓點呼吸強度", ja: "ドットの呼吸", ko: "점 호흡", es: "Respiración del punto", fr: "Respiration du point", de: "Punktatmung", pt: "Respiração do ponto"),
        "Effect Customization": localized(zhHant: "燈效自訂", ja: "効果設定", ko: "등 효과 사용자화", es: "Personalización de efectos", fr: "Personnalisation des effets", de: "Effektanpassung", pt: "Personalização de efeitos"),
        "Active effect": localized(zhHant: "執行燈效", ja: "実行効果", ko: "활성 효과", es: "Efecto activo", fr: "Effet actif", de: "Aktiver Effekt", pt: "Efeito ativo"),
        "Work effect speed": localized(zhHant: "工作燈效速度", ja: "作業速度", ko: "작업 효과 속도", es: "Velocidad del efecto de trabajo", fr: "Vitesse de l'effet de travail", de: "Arbeitseffekt-Tempo", pt: "Velocidade do efeito de trabalho"),
        "Alert flash speed": localized(zhHant: "提醒閃爍速度", ja: "通知速度", ko: "알림 깜박임 속도", es: "Velocidad de alerta", fr: "Vitesse de clignotement", de: "Warnblinktempo", pt: "Velocidade do alerta"),
        "Done effect": localized(zhHant: "完成燈效", ja: "完了効果", ko: "완료 효과", es: "Efecto de listo", fr: "Effet terminé", de: "Abschlusseffekt", pt: "Efeito concluído"),
        "Breathing strength": localized(zhHant: "呼吸強度", ja: "呼吸強度", ko: "호흡 강도", es: "Intensidad de respiración", fr: "Intensité de respiration", de: "Atemstärke", pt: "Intensidade da respiração"),
        "Light Agent": localized(zhHant: "燈效 Agent", ja: "信号対象", ko: "신호 Agent", es: "Agent de luz", fr: "Agent du signal", de: "Signal Agent", pt: "Agent do sinal"),
        "Horizontal dot size": localized(zhHant: "圓點橫向尺寸", ja: "横ドットサイズ", ko: "가로 점 크기", es: "Tamaño horizontal del punto", fr: "Taille horizontale du point", de: "Horizontale Punktgröße", pt: "Tamanho horizontal do ponto"),
        "Vertical lamp size": localized(zhHant: "燈牌直向尺寸", ja: "縦ランプサイズ", ko: "세로 램프 크기", es: "Tamaño vertical de la lámpara", fr: "Taille verticale du feu", de: "Vertikale Lampengröße", pt: "Tamanho vertical da lâmpada"),
        "Floating Signal": localized(zhHant: "懸浮信號燈", ja: "フローティング信号", ko: "플로팅 신호등", es: "Señal flotante", fr: "Signal flottant", de: "Schwebendes Signal", pt: "Sinal flutuante"),
        "Floating signal direction": localized(zhHant: "懸浮信號燈方向", ja: "フローティング信号の向き", ko: "플로팅 신호등 방향", es: "Dirección de la señal flotante", fr: "Direction du signal flottant", de: "Ausrichtung des schwebenden Signals", pt: "Direção do sinal flutuante"),
        "Floating signal size": localized(zhHant: "懸浮信號燈尺寸", ja: "フローティング信号のサイズ", ko: "플로팅 신호등 크기", es: "Tamaño de la señal flotante", fr: "Taille du signal flottant", de: "Größe des schwebenden Signals", pt: "Tamanho do sinal flutuante"),
        "Default": localized(zhHant: "預設", ja: "標準", ko: "기본", es: "Predeterminado", fr: "Par défaut", de: "Standard", pt: "Padrão"),
        "Small": localized(zhHant: "小", ja: "小", ko: "작게", es: "Pequeño", fr: "Petit", de: "Klein", pt: "Pequeno"),
        "Large": localized(zhHant: "大", ja: "大", ko: "크게", es: "Grande", fr: "Grand", de: "Groß", pt: "Grande"),
        "Custom": localized(zhHant: "自訂", ja: "カスタム", ko: "사용자 지정", es: "Personalizado", fr: "Personnalisé", de: "Benutzerdefiniert", pt: "Personalizado"),
        "Choose a size preset shared by horizontal and vertical layouts.": localized(zhHant: "選擇橫向與直向共用的尺寸預設。", ja: "横向きと縦向きで共通のサイズプリセットを選択します。", ko: "가로 및 세로 레이아웃에 공통으로 적용할 크기 프리셋을 선택합니다.", es: "Elige un tamaño preestablecido para los diseños horizontal y vertical.", fr: "Choisissez une taille commune aux dispositions horizontale et verticale.", de: "Wähle eine gemeinsame Größenvoreinstellung für horizontale und vertikale Layouts.", pt: "Escolha um tamanho predefinido para os layouts horizontal e vertical."),
        "Size presets apply to both horizontal and vertical layouts; drag the bottom-right handle for custom sizing.": localized(zhHant: "尺寸預設同時適用於橫向與直向；拖動右下角控制點可自由微調。", ja: "サイズプリセットは横向きと縦向きの両方に適用されます。右下のハンドルをドラッグして自由に調整できます。", ko: "크기 프리셋은 가로 및 세로 레이아웃에 모두 적용됩니다. 오른쪽 아래 핸들을 드래그해 자유롭게 조정할 수 있습니다.", es: "Los preajustes se aplican a los diseños horizontal y vertical; arrastra el control inferior derecho para ajustar el tamaño.", fr: "Les préréglages s'appliquent aux dispositions horizontale et verticale ; faites glisser la poignée en bas à droite pour ajuster la taille.", de: "Voreinstellungen gelten für horizontale und vertikale Layouts; ziehe den Griff unten rechts für eine freie Größenanpassung.", pt: "As predefinições valem para os layouts horizontal e vertical; arraste a alça inferior direita para ajustar o tamanho."),
        "Enable signal test": localized(zhHant: "啟用燈效測試", ja: "テスト有効", ko: "신호 테스트 켜기", es: "Activar prueba de señal", fr: "Activer le test du signal", de: "Signaltest aktivieren", pt: "Ativar teste de sinal"),
        "Turn this off to leave manual testing and return to live agent status.": localized(zhHant: "關閉後會退出手動測試，並恢復真實 Agent 狀態。", ja: "オフにすると手動テストを終了し、実際の Agent 状態に戻ります。", ko: "끄면 수동 테스트를 종료하고 실제 Agent 상태로 돌아갑니다.", es: "Desactívalo para salir de la prueba manual y volver al estado real del Agent.", fr: "Désactivez pour quitter le test manuel et revenir à l'état réel de l'agent.", de: "Deaktivieren beendet den manuellen Test und zeigt wieder den aktuellen Agentenstatus.", pt: "Desative para sair do teste manual e voltar ao status real do Agent."),
        "Idle": localized(zhHant: "空閒", ja: "待機中", ko: "유휴", es: "Inactivo", fr: "Inactif", de: "Leerlauf", pt: "Ocioso"),
        "Working": localized(zhHant: "工作中", ja: "作業中", ko: "작업 중", es: "Trabajando", fr: "En cours", de: "Arbeitet", pt: "Trabalhando"),
        "Needs Review": localized(zhHant: "需要查看", ja: "確認が必要", ko: "검토 필요", es: "Requiere revisión", fr: "À vérifier", de: "Prüfung nötig", pt: "Precisa de revisão"),
        "Done": localized(zhHant: "已完成", ja: "完了", ko: "완료", es: "Listo", fr: "Terminé", de: "Fertig", pt: "Concluído"),
        "Permission": localized(zhHant: "請求授權", ja: "権限", ko: "권한", es: "Permiso", fr: "Autorisation", de: "Berechtigung", pt: "Permissão"),
        "Blocked": localized(zhHant: "阻塞", ja: "ブロック", ko: "차단됨", es: "Bloqueado", fr: "Bloqué", de: "Blockiert", pt: "Bloqueado"),
        "Off": localized(zhHant: "關閉", ja: "オフ", ko: "꺼짐", es: "Apagado", fr: "Arrêt", de: "Aus", pt: "Desligado"),
        "Reset": localized(zhHant: "重設", ja: "リセット", ko: "재설정", es: "Restablecer", fr: "Réinitialiser", de: "Zurücksetzen", pt: "Redefinir"),
        "Advanced Signals": localized(zhHant: "進階信號", ja: "詳細信号", ko: "고급 신호", es: "Señales avanzadas", fr: "Signaux avancés", de: "Erweiterte Signale", pt: "Sinais avançados"),
        "Connections": localized(zhHant: "連接", ja: "接続", ko: "연결", es: "Conexiones", fr: "Connexions", de: "Verbindungen", pt: "Conexões"),
        "Automatic setup": localized(zhHant: "自動接入", ja: "自動セットアップ", ko: "자동 설정", es: "Configuración automática", fr: "Configuration automatique", de: "Automatische Einrichtung", pt: "Configuração automática"),
        "Codex and Claude Code": localized(zhHant: "Codex 和 Claude Code", ja: "Codex と Claude Code", ko: "Codex 및 Claude Code", es: "Codex y Claude Code", fr: "Codex et Claude Code", de: "Codex und Claude Code", pt: "Codex e Claude Code"),
        "Connect Codex CLI / Codex IDE events with project hooks": localized(zhHant: "透過專案 Hook 接入 Codex CLI / Codex IDE 事件", ja: "プロジェクト Hook で Codex CLI / Codex IDE イベントを接続", ko: "프로젝트 Hook으로 Codex CLI / Codex IDE 이벤트 연결", es: "Conecta eventos de Codex CLI / Codex IDE con hooks del proyecto", fr: "Relier les événements Codex CLI et Codex IDE aux hooks du projet", de: "Ereignisse von Codex CLI und Codex IDE über Projekt-Hooks einbinden", pt: "Conecta eventos do Codex CLI / Codex IDE com hooks do projeto"),
        "Codex Hook": localized(zhHant: "Codex Hook", ja: "Codex Hook", ko: "Codex Hook", es: "Hook de Codex", fr: "Hook Codex", de: "Codex Hook", pt: "Hook do Codex"),
        "Codex Desktop": localized(zhHant: "Codex Desktop", ja: "Codex Desktop", ko: "Codex Desktop", es: "Codex Desktop", fr: "Codex Desktop", de: "Codex Desktop", pt: "Codex Desktop"),
        "Supports Codex Desktop, CLI, VS Code, Xcode, and IDEA": localized(zhHant: "支援 Codex Desktop、CLI、VS Code、Xcode、IDEA", ja: "Codex Desktop、CLI、VS Code、Xcode、IDEA に対応", ko: "Codex Desktop, CLI, VS Code, Xcode, IDEA 지원", es: "Compatible con Codex Desktop, CLI, VS Code, Xcode e IDEA", fr: "Prend en charge Codex Desktop, CLI, VS Code, Xcode et IDEA", de: "Unterstützt Codex Desktop, CLI, VS Code, Xcode und IDEA", pt: "Suporta Codex Desktop, CLI, VS Code, Xcode e IDEA"),
        "Automatically detect Codex Desktop, CLI, VS Code, Xcode, and IDEA activity": localized(zhHant: "自動識別 Codex Desktop、CLI、VS Code、Xcode、IDEA 活動", ja: "Codex Desktop、CLI、VS Code、Xcode、IDEA の活動を自動検出", ko: "Codex Desktop, CLI, VS Code, Xcode, IDEA 활동 자동 감지", es: "Detectar automáticamente actividad de Codex Desktop, CLI, VS Code, Xcode e IDEA", fr: "Détecter automatiquement l'activité Codex Desktop, CLI, VS Code, Xcode et IDEA", de: "Aktivität von Codex Desktop, CLI, VS Code, Xcode und IDEA automatisch erkennen", pt: "Detectar automaticamente atividade do Codex Desktop, CLI, VS Code, Xcode e IDEA"),
        "Auto monitor": localized(zhHant: "自動監控", ja: "自動監視", ko: "자동 모니터링", es: "Monitor automático", fr: "Surveillance auto", de: "Auto-Überwachung", pt: "Monitor automático"),
        "Codex Hook (Optional)": localized(zhHant: "Codex Hook（可選）", ja: "Codex Hook（任意）", ko: "Codex Hook(선택 사항)", es: "Hook de Codex (opcional)", fr: "Hook Codex (facultatif)", de: "Codex Hook (optional)", pt: "Hook do Codex (opcional)"),
        "Optional enhancement for permission requests, lower latency, and compatibility": localized(zhHant: "可選增強：用於權限請求、低延遲和相容舊版本", ja: "任意の拡張: 権限リクエスト、低遅延、互換性向け", ko: "선택적 확장: 권한 요청, 낮은 지연 시간, 호환성용", es: "Mejora opcional para permisos, menor latencia y compatibilidad", fr: "Extension facultative pour autorisations, latence réduite et compatibilité", de: "Optionale Erweiterung für Berechtigungen, geringere Latenz und Kompatibilität", pt: "Melhoria opcional para permissões, menor latência e compatibilidade"),
        "Claude (Untested)": localized(zhHant: "Claude（尚未測試）", ja: "Claude（未テスト）", ko: "Claude(아직 테스트 안 됨)", es: "Claude (sin probar)", fr: "Claude (non testé)", de: "Claude (ungetestet)", pt: "Claude (não testado)"),
        "Claude Code (Untested)": localized(zhHant: "Claude Code（尚未測試）", ja: "Claude Code（未テスト）", ko: "Claude Code(아직 테스트 안 됨)", es: "Claude Code (sin probar)", fr: "Claude Code (non testé)", de: "Claude Code (ungetestet)", pt: "Claude Code (não testado)"),
        "Supports Claude Desktop": localized(zhHant: "支援 Claude Desktop", ja: "Claude Desktop に対応", ko: "Claude Desktop 지원", es: "Compatible con Claude Desktop", fr: "Prend en charge Claude Desktop", de: "Unterstützt Claude Desktop", pt: "Suporta Claude Desktop"),
        "Automatically detect Claude Desktop activity": localized(zhHant: "自動識別 Claude Desktop 活動", ja: "Claude Desktop の活動を自動検出", ko: "Claude Desktop 활동 자동 감지", es: "Detectar automáticamente actividad de Claude Desktop", fr: "Détecter automatiquement l'activité Claude Desktop", de: "Aktivität von Claude Desktop automatisch erkennen", pt: "Detectar automaticamente atividade do Claude Desktop"),
        "Claude Hook (Optional)": localized(zhHant: "Claude Hook（可選）", ja: "Claude Hook（任意）", ko: "Claude Hook(선택 사항)", es: "Hook de Claude (opcional)", fr: "Hook Claude (facultatif)", de: "Claude Hook (optional)", pt: "Hook do Claude (opcional)"),
        "Check Codex": localized(zhHant: "檢查 Codex", ja: "Codex を確認", ko: "Codex 확인", es: "Comprobar Codex", fr: "Vérifier Codex", de: "Codex prüfen", pt: "Verificar Codex"),
        "Install Codex": localized(zhHant: "安裝 Codex", ja: "Codex をインストール", ko: "Codex 설치", es: "Instalar Codex", fr: "Installer Codex", de: "Codex installieren", pt: "Instalar Codex"),
        "Uninstall": localized(zhHant: "解除安裝", ja: "アンインストール", ko: "제거", es: "Desinstalar", fr: "Désinstaller", de: "Deinstallieren", pt: "Desinstalar"),
        "Global Claude Code hooks for tools, permissions, notifications, subtasks, and stop failures": localized(zhHant: "透過 Claude Code Hook 全域接入，支援工具、權限、通知、子任務和停止失敗", ja: "Claude Code のグローバル Hook でツール、権限、通知、サブタスク、停止失敗に対応", ko: "Claude Code 전역 Hook으로 도구, 권한, 알림, 하위 작업, 중지 실패 지원", es: "Hooks globales de Claude Code para herramientas, permisos, notificaciones, subtareas y fallos al detener", fr: "Hooks globaux Claude Code pour outils, autorisations, notifications, sous-tâches et échecs d'arrêt", de: "Globale Hooks von Claude Code für Tools, Berechtigungen, Hinweise, Unteraufgaben und Fehler beim Beenden", pt: "Hooks globais do Claude Code para ferramentas, permissões, notificações, subtarefas e falhas ao parar"),
        "Claude Code global hooks can be checked or installed separately": localized(zhHant: "Claude Code 全域 Hook 可單獨檢查或安裝", ja: "Claude Code のグローバル Hook は個別に確認またはインストールできます", ko: "Claude Code 전역 Hook은 별도로 확인하거나 설치할 수 있습니다", es: "Los hooks globales de Claude Code se comprueban o instalan por separado", fr: "Les hooks globaux Claude Code se vérifient ou s'installent séparément", de: "Globale Hooks von Claude Code lassen sich separat prüfen oder installieren", pt: "Hooks globais do Claude Code podem ser verificados ou instalados separadamente"),
        "Install Claude": localized(zhHant: "安裝 Claude", ja: "Claude をインストール", ko: "Claude 설치", es: "Instalar Claude", fr: "Installer Claude", de: "Claude installieren", pt: "Instalar Claude"),
        "Check Claude": localized(zhHant: "檢查 Claude", ja: "Claude を確認", ko: "Claude 확인", es: "Comprobar Claude", fr: "Vérifier Claude", de: "Claude prüfen", pt: "Verificar Claude"),
        "Check or install Claude Code global hooks only": localized(zhHant: "單獨檢查或安裝 Claude Code 全域 Hook", ja: "Claude Code のグローバル Hook だけを確認またはインストール", ko: "Claude Code 전역 Hook만 확인하거나 설치", es: "Comprobar o instalar solo los hooks globales de Claude Code", fr: "Vérifier ou installer uniquement les hooks globaux Claude Code", de: "Nur globale Claude Code Hooks prüfen oder installieren", pt: "Verificar ou instalar apenas hooks globais do Claude Code"),
        "Check": localized(zhHant: "檢查", ja: "確認", ko: "확인", es: "Comprobar", fr: "Vérifier", de: "Prüfen", pt: "Verificar"),
        "Other agents": localized(zhHant: "其他 Agent", ja: "他の Agent", ko: "다른 Agent", es: "Otros agentes", fr: "Autres agents", de: "Andere Agents", pt: "Outros agentes"),
        "Local scripts, generic JSON events": localized(zhHant: "本機腳本、通用 JSON 事件", ja: "ローカルスクリプト、汎用 JSON イベント", ko: "로컬 스크립트, 일반 JSON 이벤트", es: "Scripts locales, eventos JSON genéricos", fr: "Scripts locaux, événements JSON génériques", de: "Lokale Skripte, allgemeine JSON-Ereignisse", pt: "Scripts locais, eventos JSON genéricos"),
        "Copy command": localized(zhHant: "複製接入命令", ja: "コマンドをコピー", ko: "명령 복사", es: "Copiar comando", fr: "Copier la commande", de: "Befehl kopieren", pt: "Copiar comando"),
        "Diagnostics": localized(zhHant: "診斷與版本", ja: "診断", ko: "진단", es: "Diagnóstico", fr: "Diagnostics", de: "Diagnose", pt: "Diagnóstico"),
        "Export diagnostics, state file, and version": localized(zhHant: "匯出診斷包、查看狀態檔案和版本", ja: "診断、状態ファイル、バージョンを表示", ko: "진단, 상태 파일, 버전 확인", es: "Exportar diagnóstico, archivo de estado y versión", fr: "Exporter diagnostics, fichier d'état et version", de: "Diagnose, Statusdatei und Version exportieren", pt: "Exportar diagnóstico, arquivo de estado e versão"),
        "Export": localized(zhHant: "匯出", ja: "書き出し", ko: "내보내기", es: "Exportar", fr: "Exporter", de: "Exportieren", pt: "Exportar"),
        "Export Diagnostics": localized(zhHant: "匯出診斷", ja: "診断出力", ko: "진단 내보내기", es: "Exportar diagnóstico", fr: "Exporter diagnostics", de: "Diagnose exportieren", pt: "Exportar diagnóstico"),
        "State File": localized(zhHant: "狀態檔案", ja: "状態ファイル", ko: "상태 파일", es: "Archivo de estado", fr: "Fichier d'état", de: "Statusdatei", pt: "Arquivo de estado"),
        "Copy Path": localized(zhHant: "複製路徑", ja: "パスをコピー", ko: "경로 복사", es: "Copiar ruta", fr: "Copier le chemin", de: "Pfad kopieren", pt: "Copiar caminho"),
        "Release": localized(zhHant: "版本", ja: "リリース", ko: "릴리스", es: "Versión", fr: "Version", de: "Release", pt: "Versão"),
        "Version": localized(zhHant: "版本", ja: "バージョン", ko: "버전", es: "Versión", fr: "Version", de: "Version", pt: "Versão"),
        "Updates": localized(zhHant: "更新", ja: "アップデート", ko: "업데이트", es: "Actualizaciones", fr: "Mises à jour", de: "Updates", pt: "Atualizações"),
        "Check for Updates": localized(zhHant: "檢查更新", ja: "アップデートを確認", ko: "업데이트 확인", es: "Buscar actualizaciones", fr: "Rechercher des mises à jour", de: "Nach Updates suchen", pt: "Buscar atualizações"),
        "Check for Updates...": localized(zhHant: "檢查更新...", ja: "アップデートを確認...", ko: "업데이트 확인...", es: "Buscar actualizaciones...", fr: "Rechercher des mises à jour...", de: "Nach Updates suchen...", pt: "Buscar atualizações..."),
        "Checking": localized(zhHant: "檢查中", ja: "確認中", ko: "확인 중", es: "Comprobando", fr: "Vérification", de: "Prüft", pt: "Verificando"),
        "Checking...": localized(zhHant: "檢查中...", ja: "確認中...", ko: "확인 중...", es: "Comprobando...", fr: "Vérification...", de: "Prüft...", pt: "Verificando..."),
        "Open Download Page": localized(zhHant: "開啟下載頁", ja: "ダウンロードページを開く", ko: "다운로드 페이지 열기", es: "Abrir descarga", fr: "Ouvrir le téléchargement", de: "Downloadseite öffnen", pt: "Abrir página de download"),
        "Automatically check for updates": localized(zhHant: "自動檢查更新", ja: "アップデートを自動確認", ko: "업데이트 자동 확인", es: "Buscar actualizaciones automáticamente", fr: "Vérifier automatiquement les mises à jour", de: "Automatisch nach Updates suchen", pt: "Verificar atualizações automaticamente"),
        "Send a macOS notification when a newer release is available. Updates are not installed automatically.": localized(zhHant: "偵測到新版本時發送 macOS 通知，不會自動安裝。", ja: "新しいリリースがあると macOS 通知を送ります。自動インストールはしません。", ko: "새 릴리스가 있으면 macOS 알림을 보냅니다. 자동 설치는 하지 않습니다.", es: "Envía una notificación de macOS cuando haya una versión nueva. No se instala automáticamente.", fr: "Envoie une notification macOS quand une nouvelle version est disponible. L'installation n'est pas automatique.", de: "Sendet eine macOS-Mitteilung, wenn eine neue Version verfügbar ist. Updates werden nicht automatisch installiert.", pt: "Envia uma notificação do macOS quando houver uma nova versão. Não instala automaticamente."),
        "Sends a notification when a newer release is available. Updates are not installed automatically.": localized(zhHant: "偵測到新版本時發送通知，不會自動安裝。", ja: "新しいリリースがあると通知します。自動インストールはしません。", ko: "새 릴리스가 있으면 알림을 보냅니다. 자동 설치는 하지 않습니다.", es: "Envía una notificación cuando haya una versión nueva. No se instala automáticamente.", fr: "Envoie une notification quand une nouvelle version est disponible. L'installation n'est pas automatique.", de: "Sendet eine Mitteilung, wenn eine neue Version verfügbar ist. Updates werden nicht automatisch installiert.", pt: "Envia uma notificação quando houver uma nova versão. Não instala automaticamente."),
        "Sparkle checks periodically and can download the update, then relaunch to install.": localized(zhHant: "Sparkle 會定期檢查更新，可直接下載並重新啟動安裝。", ja: "Sparkle が定期的にアップデートを確認し、ダウンロードして再起動後にインストールできます。", ko: "Sparkle이 주기적으로 업데이트를 확인하고 다운로드한 뒤 재실행하여 설치할 수 있습니다.", es: "Sparkle busca actualizaciones periódicamente y puede descargarlas, luego reiniciar para instalarlas.", fr: "Sparkle vérifie régulièrement les mises à jour, peut les télécharger et relancer l’app pour les installer.", de: "Sparkle sucht regelmäßig nach Updates, kann sie laden und die App zum Installieren neu starten.", pt: "O Sparkle verifica atualizações periodicamente, pode baixá-las e reiniciar para instalar."),
        "This debug build has no Sparkle configuration, so it opens the GitHub download page.": localized(zhHant: "目前除錯版本沒有 Sparkle 設定，會開啟 GitHub 下載頁。", ja: "このデバッグビルドには Sparkle 設定がないため、GitHub のダウンロードページを開きます。", ko: "이 디버그 빌드에는 Sparkle 구성이 없어 GitHub 다운로드 페이지를 엽니다.", es: "Esta compilación de depuración no tiene configuración de Sparkle, por lo que abre la página de descarga de GitHub.", fr: "Cette version de débogage n'a pas de configuration Sparkle et ouvre donc la page de téléchargement GitHub.", de: "Dieser Debug-Build hat keine Sparkle-Konfiguration und öffnet deshalb die GitHub-Downloadseite.", pt: "Esta compilação de depuração não tem configuração do Sparkle, então abre a página de download do GitHub."),
        "Automatic update checks are off.": localized(zhHant: "已關閉自動檢查更新。", ja: "アップデートの自動確認はオフです。", ko: "업데이트 자동 확인이 꺼져 있습니다.", es: "La búsqueda automática de actualizaciones está desactivada.", fr: "La vérification automatique des mises à jour est désactivée.", de: "Automatische Updateprüfung ist aus.", pt: "A verificação automática de atualizações está desativada."),
        "Checking GitHub Releases...": localized(zhHant: "正在檢查 GitHub Releases...", ja: "GitHub Releases を確認中...", ko: "GitHub Releases 확인 중...", es: "Comprobando GitHub Releases...", fr: "Vérification de GitHub Releases...", de: "GitHub Releases werden geprüft...", pt: "Verificando GitHub Releases..."),
        "Current version": localized(zhHant: "目前版本", ja: "現在のバージョン", ko: "현재 버전", es: "Versión actual", fr: "Version actuelle", de: "Aktuelle Version", pt: "Versão atual"),
        "No updates are available.": localized(zhHant: "暫無可用更新。", ja: "利用可能なアップデートはありません。", ko: "사용 가능한 업데이트가 없습니다.", es: "No hay actualizaciones disponibles.", fr: "Aucune mise à jour disponible.", de: "Keine Updates verfügbar.", pt: "Nenhuma atualização disponível."),
        "Diagnostics result": localized(zhHant: "診斷結果", ja: "診断結果", ko: "진단 결과", es: "Resultado de diagnóstico", fr: "Résultat du diagnostic", de: "Diagnoseergebnis", pt: "Resultado do diagnóstico"),
        "Copy release info": localized(zhHant: "複製版本資訊", ja: "リリース情報をコピー", ko: "릴리스 정보 복사", es: "Copiar info de versión", fr: "Copier les infos de version", de: "Versionsinfo kopieren", pt: "Copiar info da versão"),
        "Developer": localized(zhHant: "開發者", ja: "開発者", ko: "개발자", es: "Desarrollador", fr: "Développeur", de: "Entwickler", pt: "Desenvolvedor"),
        "Waiting for status": localized(zhHant: "等待狀態", ja: "状態待ち", ko: "상태 대기 중", es: "Esperando estado", fr: "En attente d'état", de: "Wartet auf Status", pt: "Aguardando status"),
        "Not Running": localized(zhHant: "尚未執行", ja: "未実行", ko: "실행 중 아님", es: "No se está ejecutando", fr: "Non lancé", de: "Läuft nicht", pt: "Não está em execução"),
        "Waiting to launch": localized(zhHant: "等待啟動", ja: "起動待ち", ko: "실행 대기 중", es: "Esperando inicio", fr: "En attente de lancement", de: "Wartet auf Start", pt: "Aguardando início"),
        "The selected agent is not running.": localized(zhHant: "目前選擇的 Agent 尚未執行。", ja: "選択中の Agent は実行されていません。", ko: "선택한 Agent가 실행 중이 아닙니다.", es: "El Agent seleccionado no está en ejecución.", fr: "L'agent sélectionné n'est pas en cours.", de: "Der ausgewählte Agent läuft nicht.", pt: "O Agent selecionado não está em execução."),
        "The selected agent is not running": localized(zhHant: "目前選擇的 Agent 尚未執行", ja: "選択中の Agent は実行されていません", ko: "선택한 Agent가 실행 중이 아닙니다", es: "El Agent seleccionado no está en ejecución", fr: "L'agent sélectionné n'est pas en cours", de: "Der ausgewählte Agent läuft nicht", pt: "O Agent selecionado não está em execução"),
        "Launch the selected agent to show live status here.": localized(zhHant: "啟動對應 Agent 後，這裡會顯示即時狀態。", ja: "選択した Agent を起動すると、ここにライブ状態が表示されます。", ko: "선택한 Agent를 실행하면 여기에 실시간 상태가 표시됩니다.", es: "Inicia el Agent seleccionado para ver aquí el estado en vivo.", fr: "Lancez l'agent sélectionné pour afficher son état ici.", de: "Starte den ausgewählten Agenten, um hier seinen Live-Status zu sehen.", pt: "Inicie o Agent selecionado para mostrar o status ao vivo aqui."),
        "Paused": localized(zhHant: "已暫停", ja: "一時停止中", ko: "일시 중지됨", es: "Pausado", fr: "En pause", de: "Pausiert", pt: "Pausado"),
        "No active agent sessions": localized(zhHant: "沒有執行中的 Agent", ja: "実行中の Agent なし", ko: "활성 Agent 세션 없음", es: "No hay sesiones activas", fr: "Aucune session d'agent active", de: "Keine aktiven Agentensitzungen", pt: "Nenhuma sessão ativa"),
        "No running agents": localized(zhHant: "沒有執行中的 Agent", ja: "実行中なし", ko: "실행 중인 Agent 없음", es: "No hay agentes en ejecución", fr: "Aucun agent en cours", de: "Keine laufenden Agents", pt: "Nenhum Agent em execução"),
        "Running Now": localized(zhHant: "正在執行", ja: "実行中", ko: "실행 중", es: "En ejecución", fr: "En cours", de: "Läuft gerade", pt: "Em execução"),
        "Recent": localized(zhHant: "最近", ja: "最近", ko: "최근", es: "Reciente", fr: "Récent", de: "Zuletzt", pt: "Recente"),
        "Settings": localized(zhHant: "設定", ja: "設定", ko: "설정", es: "Ajustes", fr: "Réglages", de: "Einstellungen", pt: "Configurações"),
        "Resume": localized(zhHant: "繼續監控", ja: "再開", ko: "재개", es: "Reanudar", fr: "Reprendre", de: "Fortsetzen", pt: "Retomar"),
        "Pause": localized(zhHant: "暫停監控", ja: "一時停止", ko: "일시 중지", es: "Pausar", fr: "Pause", de: "Pause", pt: "Pausar"),
        "Resume Monitoring": localized(zhHant: "繼續監控", ja: "監視を再開", ko: "모니터링 재개", es: "Reanudar supervisión", fr: "Reprendre la surveillance", de: "Überwachung fortsetzen", pt: "Retomar monitoramento"),
        "Pause Monitoring": localized(zhHant: "暫停監控", ja: "監視を一時停止", ko: "모니터링 일시 중지", es: "Pausar supervisión", fr: "Mettre la surveillance en pause", de: "Überwachung pausieren", pt: "Pausar monitoramento"),
        "When paused, the status bar light turns off and agent events stop refreshing.": localized(zhHant: "暫停後狀態列燈會熄滅，Agent 事件暫不刷新。", ja: "一時停止中はステータスバーのライトが消え、Agent イベントの更新を止めます。", ko: "일시 중지하면 상태 막대 불이 꺼지고 Agent 이벤트 새로고침이 멈춥니다.", es: "En pausa, la luz de la barra se apaga y los eventos dejan de actualizarse.", fr: "En pause, le voyant de la barre s’éteint et les événements des agents ne s’actualisent plus.", de: "Bei einer Pause erlischt das Statusleistenlicht und Agentenereignisse werden nicht aktualisiert.", pt: "Ao pausar, a luz da barra apaga e os eventos do Agent deixam de atualizar."),
        "Quit": localized(zhHant: "退出", ja: "終了", ko: "종료", es: "Salir", fr: "Quitter", de: "Beenden", pt: "Sair"),
        "Manual": localized(zhHant: "手動", ja: "手動", ko: "수동", es: "Manual", fr: "Manuel", de: "Manuell", pt: "Manual"),
        "Started": localized(zhHant: "開始", ja: "開始", ko: "시작됨", es: "Iniciado", fr: "Démarré", de: "Gestartet", pt: "Iniciado"),
        "Prompt Received": localized(zhHant: "收到任務", ja: "プロンプト受信", ko: "프롬프트 수신", es: "Prompt recibido", fr: "Prompt reçu", de: "Prompt empfangen", pt: "Prompt recebido"),
        "Running Step": localized(zhHant: "正在執行步驟", ja: "ステップ実行中", ko: "단계 실행 중", es: "Ejecutando paso", fr: "Exécution de l'étape", de: "Schritt wird ausgeführt", pt: "Executando etapa"),
        "Step Done": localized(zhHant: "步驟完成", ja: "ステップ完了", ko: "단계 완료", es: "Paso listo", fr: "Étape terminée", de: "Schritt fertig", pt: "Etapa concluída"),
        "Desktop app open": localized(zhHant: "桌面版已開啟", ja: "デスクトップ版が開いています", ko: "데스크톱 앱 열림", es: "App de escritorio abierta", fr: "App de bureau ouverte", de: "Desktop-App geöffnet", pt: "App desktop aberto"),
        "Desktop app running": localized(zhHant: "桌面版執行中", ja: "デスクトップ版実行中", ko: "데스크톱 앱 실행 중", es: "App de escritorio en ejecución", fr: "App de bureau en cours", de: "Desktop-App läuft", pt: "App desktop em execução"),
        "Desktop app is running": localized(zhHant: "桌面端正在執行", ja: "デスクトップ版が実行中", ko: "데스크톱 앱 실행 중", es: "La app de escritorio está en ejecución", fr: "L'app de bureau est en cours", de: "Desktop-App läuft", pt: "O app desktop está em execução"),
        "CLI / hook is running": localized(zhHant: "CLI / Hook 正在執行", ja: "CLI / Hook が実行中", ko: "CLI / Hook 실행 중", es: "CLI / hook en ejecución", fr: "CLI / hook en cours", de: "CLI / Hook läuft", pt: "CLI / hook em execução"),
        "Claude Code is running": localized(zhHant: "Claude Code 正在執行", ja: "Claude Code が実行中", ko: "Claude Code 실행 중", es: "Claude Code en ejecución", fr: "Claude Code en cours", de: "Claude Code läuft", pt: "Claude Code em execução"),
        "Local integration is running": localized(zhHant: "本機接入正在執行", ja: "ローカル連携が実行中", ko: "로컬 연동 실행 중", es: "Integración local en ejecución", fr: "Intégration locale en cours", de: "Lokale Integration läuft", pt: "Integração local em execução"),
        "Waiting for Permission": localized(zhHant: "等待授權", ja: "権限待ち", ko: "권한 대기 중", es: "Esperando permiso", fr: "Attente d'autorisation", de: "Wartet auf Berechtigung", pt: "Aguardando permissão"),
        "Manual Set": localized(zhHant: "手動設定", ja: "手動設定", ko: "수동 설정", es: "Ajuste manual", fr: "Réglage manuel", de: "Manuell gesetzt", pt: "Definido manualmente"),
        "Thinking": localized(zhHant: "思考中", ja: "考え中", ko: "생각 중", es: "Pensando", fr: "Réflexion", de: "Denkt", pt: "Pensando"),
        "Responding": localized(zhHant: "輸出中", ja: "応答中", ko: "응답 중", es: "Respondiendo", fr: "Réponse en cours", de: "Antwortet", pt: "Respondendo"),
        "No action needed": localized(zhHant: "不用處理", ja: "対応不要", ko: "조치 필요 없음", es: "No requiere acción", fr: "Aucune action requise", de: "Keine Aktion nötig", pt: "Nenhuma ação necessária"),
        "Review when available": localized(zhHant: "有空看一眼", ja: "時間があるときに確認", ko: "가능할 때 확인", es: "Revisar cuando puedas", fr: "Vérifier dès que possible", de: "Bei Gelegenheit prüfen", pt: "Revise quando puder"),
        "Needs action now": localized(zhHant: "馬上處理", ja: "今すぐ対応", ko: "지금 조치 필요", es: "Requiere acción ahora", fr: "Action requise maintenant", de: "Jetzt Aktion nötig", pt: "Precisa de ação agora"),
        "Confirm status": localized(zhHant: "確認狀態", ja: "状態を確認", ko: "상태 확인", es: "Confirmar estado", fr: "Confirmer l'état", de: "Status bestätigen", pt: "Confirmar status"),
        "Monitoring paused": localized(zhHant: "監控已暫停", ja: "監視は一時停止中", ko: "모니터링 일시 중지됨", es: "Supervisión pausada", fr: "Surveillance en pause", de: "Überwachung pausiert", pt: "Monitoramento pausado"),
        "Horizontal": localized(zhHant: "橫向", ja: "横向き", ko: "가로", es: "Horizontal", fr: "Horizontal", de: "Horizontal", pt: "Horizontal"),
        "Vertical": localized(zhHant: "直向", ja: "縦向き", ko: "세로", es: "Vertical", fr: "Vertical", de: "Vertikal", pt: "Vertical"),
        "Classic Lamp": localized(zhHant: "經典燈牌", ja: "クラシック", ko: "클래식 램프", es: "Lámpara clásica", fr: "Feu classique", de: "Klassische Lampe", pt: "Lâmpada clássica"),
        "Minimal Dots": localized(zhHant: "極簡圓點", ja: "ドット", ko: "미니멀 점", es: "Puntos mínimos", fr: "Points minimalistes", de: "Minimalpunkte", pt: "Pontos mínimos"),
        "Green breathe": localized(zhHant: "綠燈呼吸", ja: "緑呼吸", ko: "초록 호흡", es: "Verde respira", fr: "Vert respire", de: "Grün atmet", pt: "Verde respira"),
        "Green breathing": localized(zhHant: "綠燈呼吸", ja: "緑呼吸", ko: "초록 호흡", es: "Respiración verde", fr: "Respiration verte", de: "Grünes Atmen", pt: "Respiração verde"),
        "Thinking effect": localized(zhHant: "思考燈效", ja: "思考効果", ko: "생각 중 효과", es: "Efecto al pensar", fr: "Effet de réflexion", de: "Denkeffekt", pt: "Efeito pensando"),
        "Working effect": localized(zhHant: "工作燈效", ja: "作業効果", ko: "작업 중 효과", es: "Efecto trabajando", fr: "Effet travail", de: "Arbeitseffekt", pt: "Efeito trabalhando"),
        "R/Y/G sequence": localized(zhHant: "紅黃綠依序", ja: "赤黄緑順", ko: "빨강/노랑/초록 순서", es: "Secuencia R/A/V", fr: "Séquence R/J/V", de: "Rot-Gelb-Grün", pt: "Sequência V/A/V"),
        "Red yellow green sequence": localized(zhHant: "紅黃綠依序亮燈", ja: "赤黄緑順に点灯", ko: "빨강 노랑 초록 순차 점등", es: "Rojo amarillo verde secuencial", fr: "Séquence rouge, jaune, vert", de: "Rot, Gelb und Grün nacheinander", pt: "Vermelho amarelo verde sequencial"),
        "Slow": localized(zhHant: "慢", ja: "遅い", ko: "느림", es: "Lento", fr: "Lent", de: "Langsam", pt: "Lento"),
        "Fast": localized(zhHant: "快", ja: "速い", ko: "빠름", es: "Rápido", fr: "Rapide", de: "Schnell", pt: "Rápido"),
        "Green fast": localized(zhHant: "綠燈快閃", ja: "緑高速", ko: "초록 빠름", es: "Verde rápido", fr: "Vert rapide", de: "Grün schnell", pt: "Verde rápido"),
        "Green fast flash": localized(zhHant: "綠燈快閃", ja: "緑の速い点滅", ko: "초록 빠른 깜박임", es: "Verde rápido", fr: "Vert rapide", de: "Grün schnell blinkend", pt: "Verde rápido"),
        "Green slow": localized(zhHant: "綠燈慢閃", ja: "緑低速", ko: "초록 느림", es: "Verde lento", fr: "Vert lent", de: "Grün langsam", pt: "Verde lento"),
        "Green slow flash": localized(zhHant: "綠燈慢閃", ja: "緑のゆっくり点滅", ko: "초록 느린 깜박임", es: "Verde lento", fr: "Vert lent", de: "Grün langsam blinkend", pt: "Verde lento"),
        "Green steady": localized(zhHant: "綠燈常亮", ja: "緑点灯", ko: "초록 계속 켜짐", es: "Verde fijo", fr: "Vert fixe", de: "Grün dauerhaft", pt: "Verde fixo"),
        "Yellow slow": localized(zhHant: "黃燈慢閃", ja: "黄低速", ko: "노랑 느림", es: "Amarillo lento", fr: "Jaune lent", de: "Gelb langsam", pt: "Amarelo lento"),
        "Yellow slow flash": localized(zhHant: "黃燈慢閃", ja: "黄のゆっくり点滅", ko: "노랑 느린 깜박임", es: "Amarillo lento", fr: "Jaune lent", de: "Gelb langsam blinkend", pt: "Amarelo lento"),
        "Yellow steady": localized(zhHant: "黃燈常亮", ja: "黄点灯", ko: "노랑 계속 켜짐", es: "Amarillo fijo", fr: "Jaune fixe", de: "Gelb dauerhaft", pt: "Amarelo fixo"),
        "All steady": localized(zhHant: "三燈全亮", ja: "全点灯", ko: "모두 켜짐", es: "Todas fijas", fr: "Tout fixe", de: "Alle an", pt: "Todas fixas"),
        "All lights steady": localized(zhHant: "三燈全亮", ja: "全ライト点灯", ko: "세 조명 모두 켜짐", es: "Todas las luces fijas", fr: "Tous les feux fixes", de: "Alle Lichter dauerhaft", pt: "Todas as luzes fixas"),
        "All flash": localized(zhHant: "三燈同步閃", ja: "全点滅", ko: "모두 깜박임", es: "Todas parpadean", fr: "Tout clignote", de: "Alle blinken", pt: "Todas piscam"),
        "All lights flash together": localized(zhHant: "三燈同步閃", ja: "全ライト同時点滅", ko: "세 조명 동시 깜박임", es: "Todas las luces parpadean", fr: "Tous les feux clignotent", de: "Alle Lichter blinken zusammen", pt: "Todas as luzes piscam juntas"),
        "Soft": localized(zhHant: "弱", ja: "弱", ko: "약함", es: "Suave", fr: "Faible", de: "Schwach", pt: "Suave"),
        "Standard": localized(zhHant: "標準", ja: "標準", ko: "표준", es: "Estándar", fr: "Standard", de: "Standard", pt: "Padrão"),
        "Strong": localized(zhHant: "強", ja: "強", ko: "강함", es: "Fuerte", fr: "Fort", de: "Stark", pt: "Forte"),
        "Horizontal dot size: Small": localized(zhHant: "圓點橫向尺寸：小", ja: "横向きドットサイズ: 小", ko: "가로 점 크기: 작게", es: "Tamaño horizontal del punto: pequeño", fr: "Taille horizontale du point : petit", de: "Horizontale Punktgröße: klein", pt: "Tamanho horizontal do ponto: pequeno"),
        "Vertical lamp size: Large": localized(zhHant: "燈牌直向尺寸：大", ja: "縦向きランプサイズ: 大", ko: "세로 램프 크기: 크게", es: "Tamaño vertical de la lámpara: grande", fr: "Taille verticale du feu : grand", de: "Vertikale Lampengröße: groß", pt: "Tamanho vertical da lâmpada: grande"),
        "Codex auto monitoring is on": localized(zhHant: "Codex 自動監控已開啟", ja: "Codex 自動監視はオン", ko: "Codex 자동 모니터링 켜짐", es: "Supervisión automática de Codex activa", fr: "Surveillance automatique Codex active", de: "Codex-Autoüberwachung aktiv", pt: "Monitoramento automático do Codex ativo"),
        "Release info file was not found.": localized(zhHant: "找不到版本資訊檔案。", ja: "リリース情報ファイルが見つかりません。", ko: "릴리스 정보 파일을 찾을 수 없습니다.", es: "No se encontró el archivo de versión.", fr: "Fichier d'information de version introuvable.", de: "Datei mit Versionsinformationen nicht gefunden.", pt: "Arquivo de informações da versão não encontrado."),
        "Generic agent hook script was not found.": localized(zhHant: "找不到通用 Agent hook 腳本。", ja: "汎用 Agent hook スクリプトが見つかりません。", ko: "일반 Agent hook 스크립트를 찾을 수 없습니다.", es: "No se encontró el script hook genérico.", fr: "Script hook générique introuvable.", de: "Allgemeines Agenten-Hook-Skript nicht gefunden.", pt: "Script hook genérico não encontrado."),
        "Generic agent hook command copied.": localized(zhHant: "已複製通用 Agent Hook 命令。", ja: "汎用 Agent Hook コマンドをコピーしました。", ko: "일반 Agent Hook 명령을 복사했습니다.", es: "Comando hook genérico copiado.", fr: "Commande hook générique copiée.", de: "Allgemeiner Agenten-Hook-Befehl kopiert.", pt: "Comando hook genérico copiado."),
        "Exporting diagnostics...": localized(zhHant: "正在匯出診斷...", ja: "診断を書き出しています...", ko: "진단 내보내는 중...", es: "Exportando diagnóstico...", fr: "Export des diagnostics...", de: "Diagnose wird exportiert...", pt: "Exportando diagnóstico..."),
        "Processing hooks...": localized(zhHant: "正在處理 hooks...", ja: "Hooks を処理しています...", ko: "Hook 처리 중...", es: "Procesando hooks...", fr: "Traitement des hooks...", de: "Hooks werden verarbeitet...", pt: "Processando hooks...")
    ]

    // Supplementary UI translations (shared with the Windows resource generator).
    private static let supplemental: [String: [AppLanguage: String]] = [
        "Floating Signal Light": localized(zhHant: "懸浮信號燈", ja: "フローティングライト", ko: "플로팅 신호등", es: "Semáforo flotante", fr: "Feu flottant", de: "Schwebende Ampel", pt: "Sinal flutuante"),
        "Click to show floating signal status; drag to move the badge": localized(zhHant: "點一下查看懸浮燈狀態，拖曳可移動角標", ja: "クリックでライトの状態を表示、ドラッグでバッジを移動", ko: "클릭하여 플로팅 신호등 상태 보기, 드래그하여 배지 이동", es: "Haz clic para ver el estado del semáforo flotante o arrastra para mover la insignia.", fr: "Cliquez pour voir l’état du feu flottant ou faites glisser la pastille pour la déplacer.", de: "Klicken zeigt den Status der schwebenden Ampel. Zum Verschieben das Abzeichen ziehen.", pt: "Clique para ver o estado do sinal flutuante ou arraste para mover o indicador."),
        "Show floating signal status": localized(zhHant: "查看懸浮燈狀態", ja: "フローティングライトの状態を表示", ko: "플로팅 신호등 상태 보기", es: "Ver estado del semáforo flotante", fr: "Voir l’état du feu flottant", de: "Status der schwebenden Ampel anzeigen", pt: "Ver estado do sinal flutuante"),
        "Click to show agent quota; drag to move the badge": localized(zhHant: "點一下查看 Agent 剩餘額度，拖曳可移動角標", ja: "クリックでエージェントの残り利用枠を表示、ドラッグでバッジを移動", ko: "클릭하여 에이전트의 남은 할당량 보기, 드래그하여 배지 이동", es: "Haz clic para ver la cuota restante del agente o arrastra para mover la insignia.", fr: "Cliquez pour voir le quota restant de l’agent ou faites glisser la pastille pour la déplacer.", de: "Klicken zeigt das Restkontingent des Agenten. Zum Verschieben das Abzeichen ziehen.", pt: "Clique para ver a cota restante do agente ou arraste para mover o indicador."),
        "Drag to resize the floating signal": localized(zhHant: "拖曳可調整懸浮燈大小", ja: "ドラッグでフローティングライトのサイズを変更", ko: "드래그하여 플로팅 신호등 크기 조절", es: "Arrastra para ajustar el tamaño del semáforo flotante.", fr: "Faites glisser pour redimensionner le feu flottant.", de: "Ziehen, um die Größe der schwebenden Ampel zu ändern.", pt: "Arraste para redimensionar o sinal flutuante."),
        "Resize floating signal": localized(zhHant: "調整懸浮燈大小", ja: "フローティングライトのサイズを変更", ko: "플로팅 신호등 크기 조절", es: "Ajustar tamaño del semáforo flotante", fr: "Redimensionner le feu flottant", de: "Ampelgröße ändern", pt: "Redimensionar sinal flutuante"),
        "The primary quota source did not return this window": localized(zhHant: "主要額度來源未回傳此時段", ja: "メインの利用枠の取得元から、この期間の情報が返されませんでした。", ko: "기본 할당량 소스에서 이 기간의 정보를 반환하지 않았습니다.", es: "La fuente principal de cuotas no devolvió este período.", fr: "La source principale des quotas n’a pas renvoyé cette période.", de: "Die primäre Kontingentquelle hat für diesen Zeitraum keine Daten geliefert.", pt: "A fonte principal de cotas não retornou este período."),
        "Local session observation (not merged)": localized(zhHant: "本機工作階段觀測值（未合併）", ja: "ローカルセッションの観測値（未統合）", ko: "로컬 세션 관측값(미병합)", es: "Datos de la sesión local (sin combinar)", fr: "Données de session locale (non fusionnées)", de: "Lokale Sitzungsdaten (nicht zusammengeführt)", pt: "Dados da sessão local (não combinados)"),
        "Open Claude": localized(zhHant: "開啟 Claude", ja: "Claude を開く", ko: "Claude 열기", es: "Abrir Claude", fr: "Ouvrir Claude", de: "Claude öffnen", pt: "Abrir Claude"),
        "Running": localized(zhHant: "正在執行", ja: "実行中", ko: "실행 중", es: "En ejecución", fr: "En cours", de: "Läuft gerade", pt: "Em execução"),
        "Active": localized(zhHant: "活動中", ja: "アクティブ", ko: "활성 상태", es: "Activo", fr: "Actif", de: "Aktiv", pt: "Ativo"),
        "Compacting": localized(zhHant: "正在壓縮上下文", ja: "コンテキストを圧縮中", ko: "컨텍스트 압축 중", es: "Compactando contexto", fr: "Compression du contexte", de: "Kontext wird komprimiert", pt: "Compactando contexto"),
        "Canceled": localized(zhHant: "已取消", ja: "キャンセル済み", ko: "취소됨", es: "Cancelado", fr: "Annulé", de: "Abgebrochen", pt: "Cancelado"),
        "Turn on the status bar signal before closing this window, otherwise Settings cannot be reopened from the status bar.": localized(zhHant: "請先開啟狀態列信號燈，否則關閉此視窗後，將無法從狀態列重新開啟設定。", ja: "このウインドウを閉じる前にステータスバーのライトをオンにしてください。オフのまま閉じると、ステータスバーから設定を開けなくなります。", ko: "창을 닫기 전에 상태 막대 신호등을 켜세요. 꺼진 채로 창을 닫으면 상태 막대에서 설정을 다시 열 수 없습니다.", es: "Activa el semáforo de la barra de estado antes de cerrar esta ventana. De lo contrario, no podrás volver a abrir los ajustes desde la barra de estado.", fr: "Activez le feu de la barre d’état avant de fermer cette fenêtre. Sinon, vous ne pourrez plus ouvrir les réglages depuis la barre d’état.", de: "Aktivieren Sie vor dem Schließen die Ampel in der Statusleiste. Sonst können Sie die Einstellungen dort nicht wieder öffnen.", pt: "Ative o sinal da barra de status antes de fechar esta janela. Caso contrário, não será possível reabrir as configurações pela barra de status."),
        "Opening Codex login. If the browser does not open, run codex login in Terminal, then use Save Current.": localized(zhHant: "正在開啟 Codex 登入頁面。若瀏覽器未開啟，請在「終端機」執行 codex login，登入後按「儲存目前帳號」。", ja: "Codex のログイン画面を開いています。ブラウザが開かない場合は、ターミナルで codex login を実行し、ログイン後に「現在のアカウントを保存」を選択してください。", ko: "Codex 로그인 페이지를 여는 중입니다. 브라우저가 열리지 않으면 터미널에서 codex login을 실행한 후 ‘현재 계정 저장’을 누르세요.", es: "Abriendo el inicio de sesión de Codex. Si el navegador no se abre, ejecuta codex login en Terminal y pulsa «Guardar actual» tras iniciar sesión.", fr: "Ouverture de la connexion à Codex. Si le navigateur ne s’ouvre pas, exécutez codex login dans Terminal, puis cliquez sur « Enregistrer ce compte ».", de: "Die Codex-Anmeldung wird geöffnet. Bleibt der Browser geschlossen, führen Sie im Terminal codex login aus und wählen Sie danach „Aktuelles sichern“.", pt: "Abrindo a página de login do Codex. Se o navegador não abrir, execute codex login no Terminal e clique em “Salvar atual” após entrar."),
        "Saved account removed.": localized(zhHant: "已移除儲存的帳號。", ja: "保存済みアカウントを削除しました。", ko: "저장된 계정을 삭제했습니다.", es: "Se eliminó la cuenta guardada.", fr: "Compte enregistré supprimé.", de: "Gespeichertes Konto entfernt.", pt: "Conta salva removida."),
        "Could not find the codex command. Install Codex CLI. If codex login works in Terminal, finish it there, then return here and use Save Current.": localized(zhHant: "找不到 codex 指令。請安裝 Codex CLI。若能在「終端機」執行 codex login，請先在那裡登入，再回來按「儲存目前帳號」。", ja: "codex コマンドが見つかりません。Codex CLI をインストールしてください。ターミナルで codex login を実行できる場合は、そこでログインを済ませてから、ここで「現在のアカウントを保存」を選択してください。", ko: "codex 명령을 찾을 수 없습니다. Codex CLI를 설치하세요. 터미널에서 codex login을 실행할 수 있으면 거기서 로그인한 뒤 여기로 돌아와 ‘현재 계정 저장’을 누르세요.", es: "No se encontró el comando codex. Instala Codex CLI. Si codex login funciona en Terminal, inicia sesión allí y vuelve aquí para pulsar «Guardar actual».", fr: "Commande codex introuvable. Installez Codex CLI. Si codex login fonctionne dans Terminal, connectez-vous dans Terminal, puis revenez ici et cliquez sur « Enregistrer ce compte ».", de: "Befehl codex nicht gefunden. Installieren Sie Codex CLI. Falls codex login im Terminal funktioniert, melden Sie sich dort an und wählen Sie anschließend hier „Aktuelles sichern“.", pt: "Comando codex não encontrado. Instale o Codex CLI. Se codex login funcionar no Terminal, entre por lá, volte aqui e clique em “Salvar atual”."),
        "Could not unlock the login keychain. Open Keychain Access and unlock the login keychain, then try again. This needs your Mac keychain password, not your Codex password.": localized(zhHant: "無法解鎖「登入」鑰匙圈。請開啟「鑰匙圈存取」，解鎖「登入」鑰匙圈後再試。請使用 Mac 鑰匙圈密碼，請勿輸入 Codex 密碼。", ja: "ログインキーチェーンのロックを解除できません。「キーチェーンアクセス」でログインキーチェーンのロックを解除し、もう一度お試しください。必要なのは Mac のキーチェーンのパスワードです。Codex のパスワードは使用しません。", ko: "로그인 키체인의 잠금을 해제할 수 없습니다. ‘키체인 접근’에서 로그인 키체인을 잠금 해제한 후 다시 시도하세요. Mac 키체인 암호가 필요합니다. Codex 암호는 사용하지 마세요.", es: "No se pudo desbloquear el llavero de inicio de sesión. Desbloquéalo en Acceso a Llaveros y vuelve a intentarlo. Usa la contraseña del llavero del Mac, no la de Codex.", fr: "Impossible de déverrouiller le trousseau de session. Ouvrez Trousseaux d’accès, déverrouillez ce trousseau et réessayez. Utilisez le mot de passe du trousseau du Mac, pas celui de Codex.", de: "Der Anmeldeschlüsselbund ist gesperrt. Entsperren Sie ihn in der Schlüsselbundverwaltung und versuchen Sie es erneut. Verwenden Sie das Passwort des Mac-Schlüsselbunds, nicht das Codex-Passwort.", pt: "Não foi possível desbloquear as chaves de início de sessão. Abra o Acesso às Chaves, desbloqueie essas chaves e tente de novo. Use a senha das chaves do Mac, não a do Codex."),
        "Monitoring is paused; showing the last confirmed usage.": localized(zhHant: "監控已暫停，顯示上次確認的用量。", ja: "監視を一時停止中です。前回確認した使用量を表示しています。", ko: "모니터링이 일시 중지되어 마지막으로 확인한 사용량을 표시합니다.", es: "Supervisión en pausa. Se muestra el último uso confirmado.", fr: "Suivi en pause. Affichage de la dernière consommation confirmée.", de: "Überwachung pausiert. Die zuletzt bestätigte Nutzung wird angezeigt.", pt: "Monitoramento pausado. Exibindo o último uso confirmado."),
        "Codex auto monitoring is off. Showing the last confirmed usage.": localized(zhHant: "Codex 自動監控已關閉，顯示上次確認的用量。", ja: "Codex の自動監視はオフです。前回確認した使用量を表示しています。", ko: "Codex 자동 모니터링이 꺼져 있어 마지막으로 확인한 사용량을 표시합니다.", es: "Supervisión automática de Codex desactivada. Se muestra el último uso confirmado.", fr: "Suivi automatique de Codex désactivé. Affichage de la dernière consommation confirmée.", de: "Die automatische Codex-Überwachung ist aus. Die zuletzt bestätigte Nutzung wird angezeigt.", pt: "Monitoramento automático do Codex desativado. Exibindo o último uso confirmado."),
        "Includes unpriced live tokens; chart and costs show scanned history only.": localized(zhHant: "含尚未計價的即時 Token，圖表和費用僅涵蓋已掃描的歷史記錄。", ja: "料金未計算のリアルタイムトークンを含みます。グラフと費用にはスキャン済みの履歴のみ反映されます。", ko: "가격이 산정되지 않은 실시간 토큰이 포함됩니다. 차트와 비용에는 스캔한 기록만 반영됩니다.", es: "Incluye tokens en tiempo real aún sin valorar. El gráfico y los costes solo reflejan el historial analizado.", fr: "Le total inclut des tokens en direct dont le coût reste à calculer. Le graphique et les coûts couvrent uniquement l’historique analysé.", de: "Enthält noch nicht bepreiste Live-Token. Diagramm und Kosten zeigen nur den bereits eingelesenen Verlauf.", pt: "Inclui tokens em tempo real ainda sem preço. O gráfico e os custos abrangem apenas o histórico analisado."),
        "Codex auto monitoring is off": localized(zhHant: "Codex 自動監控已關閉", ja: "Codex の自動監視はオフです", ko: "Codex 자동 모니터링 꺼짐", es: "Supervisión automática de Codex desactivada", fr: "Suivi automatique de Codex désactivé", de: "Automatische Codex-Überwachung aus", pt: "Monitoramento automático do Codex desativado"),
        "Checking session directories…": localized(zhHant: "正在檢查工作階段目錄…", ja: "セッションフォルダを確認中…", ko: "세션 폴더 확인 중…", es: "Comprobando carpetas de sesiones…", fr: "Vérification des dossiers de session…", de: "Sitzungsordner werden geprüft…", pt: "Verificando pastas de sessões…"),
        "Cannot read directory: ": localized(zhHant: "無法讀取目錄： ", ja: "フォルダを読み込めません： ", ko: "폴더를 읽을 수 없음: ", es: "No se puede leer la carpeta: ", fr: "Impossible de lire le dossier : ", de: "Ordner nicht lesbar: ", pt: "Não foi possível ler a pasta: "),
        "No session directory found. Start a Codex task or select its data directory.": localized(zhHant: "找不到工作階段目錄。請啟動 Codex 任務，或選擇 Codex 的資料目錄。", ja: "セッションフォルダーが見つかりません。Codex でタスクを開始するか、Codex のデータフォルダーを選択してください。", ko: "세션 폴더를 찾을 수 없습니다. Codex 작업을 시작하거나 Codex 데이터 폴더를 선택하세요.", es: "No se encontró la carpeta de sesiones. Inicia una tarea en Codex o elige su carpeta de datos.", fr: "Dossier des sessions introuvable. Lancez une tâche dans Codex ou choisissez son dossier de données.", de: "Kein Sitzungsordner gefunden. Starten Sie eine Codex-Aufgabe oder wählen Sie den Codex-Datenordner.", pt: "Pasta de sessões não encontrada. Inicie uma tarefa no Codex ou selecione a pasta de dados do Codex."),
        "No session logs yet. Start a task in Codex.": localized(zhHant: "尚無工作階段記錄。請在 Codex 中啟動任務。", ja: "セッションログがまだありません。Codex でタスクを開始してください。", ko: "아직 세션 로그가 없습니다. Codex에서 작업을 시작하세요.", es: "Aún no hay registros de sesiones. Inicia una tarea en Codex.", fr: "Aucun journal de session pour le moment. Lancez une tâche dans Codex.", de: "Noch keine Sitzungsprotokolle. Starten Sie eine Aufgabe in Codex.", pt: "Ainda não há logs de sessões. Inicie uma tarefa no Codex."),
        "Connected · Last event: ": localized(zhHant: "已連線 · 最近事件： ", ja: "接続済み · 最新イベント： ", ko: "연결됨 · 최근 이벤트: ", es: "Conectado · Último evento: ", fr: "Connecté · Dernier événement : ", de: "Verbunden · Letztes Ereignis: ", pt: "Conectado · Último evento: "),
        "Logs found; waiting for an event. Start a task in Codex.": localized(zhHant: "已找到記錄，正在等待事件。請在 Codex 中啟動任務。", ja: "ログが見つかりました。イベントを待っています。Codex でタスクを開始してください。", ko: "로그를 찾았습니다. 이벤트를 기다리는 중입니다. Codex에서 작업을 시작하세요.", es: "Se encontraron registros. Esperando un evento. Inicia una tarea en Codex.", fr: "Journaux trouvés. En attente d’un événement. Lancez une tâche dans Codex.", de: "Protokolle gefunden. Warten auf ein Ereignis. Starten Sie eine Aufgabe in Codex.", pt: "Logs encontrados. Aguardando um evento. Inicie uma tarefa no Codex."),
        "Cannot check hooks: ": localized(zhHant: "無法檢查 Hook： ", ja: "フックを確認できません： ", ko: "훅을 확인할 수 없음: ", es: "No se pueden comprobar los hooks: ", fr: "Impossible de vérifier les hooks : ", de: "Hooks können nicht geprüft werden: ", pt: "Não foi possível verificar os hooks: "),
        "Hooks have not been checked": localized(zhHant: "尚未檢查 Hook", ja: "フックはまだ確認されていません", ko: "아직 훅을 확인하지 않았습니다", es: "Aún no se han comprobado los hooks", fr: "Les hooks n’ont pas encore été vérifiés", de: "Die Hooks wurden noch nicht geprüft", pt: "Os hooks ainda não foram verificados"),
        "Hooks are missing or need repair. Click Install.": localized(zhHant: "尚未設定 Hook 或需要修復。請按「安裝」。", ja: "フックが未設定か、修復が必要です。「インストール」をクリックしてください。", ko: "훅이 없거나 복구가 필요합니다. ‘설치’를 클릭하세요.", es: "Faltan hooks o necesitan reparación. Pulsa «Instalar».", fr: "Les hooks sont absents ou nécessitent une réparation. Cliquez sur « Installer ».", de: "Hooks fehlen oder müssen repariert werden. Klicken Sie auf „Installieren“.", pt: "Os hooks estão ausentes ou precisam de reparo. Clique em “Instalar”."),
        "Hooks configured · Last event: ": localized(zhHant: "已設定 Hook · 最近事件： ", ja: "フック設定済み · 最新イベント： ", ko: "훅 구성됨 · 최근 이벤트: ", es: "Hooks configurados · Último evento: ", fr: "Hooks configurés · Dernier événement : ", de: "Hooks eingerichtet · Letztes Ereignis: ", pt: "Hooks configurados · Último evento: "),
        "Hooks configured; no event received yet. Start a new Claude Code session and send a task.": localized(zhHant: "已設定 Hook，尚未收到事件。請新建 Claude Code 工作階段並傳送任務。", ja: "フックは設定済みですが、まだイベントを受信していません。Claude Code で新しいセッションを開いてタスクを送信してください。", ko: "훅은 설정됐지만 아직 이벤트를 받지 못했습니다. 새 Claude Code 세션을 열고 작업을 보내세요.", es: "Hooks configurados. Aún no se ha recibido ningún evento. Abre una sesión nueva de Claude Code y envía una tarea.", fr: "Hooks configurés. Aucun événement reçu pour le moment. Ouvrez une nouvelle session Claude Code et envoyez une tâche.", de: "Hooks eingerichtet. Noch kein Ereignis empfangen. Öffnen Sie eine neue Claude Code-Sitzung und senden Sie eine Aufgabe.", pt: "Hooks configurados. Nenhum evento recebido ainda. Abra uma nova sessão do Claude Code e envie uma tarefa."),
        "Select the Codex data directory containing the sessions folder": localized(zhHant: "選擇包含 sessions 資料夾的 Codex 資料目錄", ja: "sessions フォルダを含む Codex データフォルダを選択", ko: "sessions 폴더가 있는 Codex 데이터 폴더 선택", es: "Elige la carpeta de datos de Codex que contiene la carpeta sessions", fr: "Sélectionnez le dossier de données de Codex qui contient le dossier sessions", de: "Codex-Datenordner mit dem Unterordner sessions auswählen", pt: "Escolha a pasta de dados do Codex que contém a pasta sessions"),
        "Claude monitoring is off": localized(zhHant: "Claude 自動監控已關閉", ja: "Claude の自動監視はオフです", ko: "Claude 자동 모니터링 꺼짐", es: "Supervisión automática de Claude desactivada", fr: "Suivi automatique de Claude désactivé", de: "Automatische Claude-Überwachung aus", pt: "Monitoramento automático do Claude desativado"),
        "Cloud Code/Cowork may emit no local hooks. Enable desktop response detection if needed.": localized(zhHant: "雲端 Code／Cowork 可能不會觸發本機 Hook。需要時可開啟桌面版回覆偵測。", ja: "クラウド上の Code や Cowork ではローカルフックが動作しない場合があります。必要に応じてデスクトップ版の応答検出を有効にしてください。", ko: "클라우드의 Code 또는 Cowork에서는 로컬 훅이 실행되지 않을 수 있습니다. 필요한 경우 데스크톱 응답 감지를 켜세요.", es: "Code y Cowork en la nube pueden no activar hooks locales. Si lo necesitas, activa la detección de respuestas en la aplicación de escritorio.", fr: "Dans le cloud, Code et Cowork ne déclenchent pas toujours les hooks locaux. Si besoin, activez la détection des réponses dans l’app de bureau.", de: "Code und Cowork in der Cloud lösen möglicherweise keine lokalen Hooks aus. Aktivieren Sie bei Bedarf die Antworterkennung in der Desktop-App.", pt: "O Code e o Cowork na nuvem podem não acionar hooks locais. Se necessário, ative a detecção de respostas no app para computador."),
        "Enable Accessibility for Agent Signal Bar; no Keychain access is needed.": localized(zhHant: "請允許 Agent Signal Bar 使用「輔助使用」功能，無須授權存取鑰匙圈。", ja: "Agent Signal Bar に「アクセシビリティ」を許可してください。キーチェーンへのアクセスは不要です。", ko: "Agent Signal Bar에 손쉬운 사용 권한을 허용하세요. 키체인 접근 권한은 필요 없습니다.", es: "Concede a Agent Signal Bar el permiso de Accesibilidad. No se necesita acceso al llavero.", fr: "Autorisez Agent Signal Bar dans Accessibilité. Aucun accès au trousseau n’est requis.", de: "Erlauben Sie Agent Signal Bar den Zugriff unter „Bedienungshilfen“. Kein Zugriff auf den Schlüsselbund erforderlich.", pt: "Autorize o Agent Signal Bar em Acessibilidade. Não é preciso dar acesso às Chaves."),
        "Claude is responding. Select the Claude activity card if the light is pinned to Codex.": localized(zhHant: "Claude 正在回覆。若信號燈固定顯示 Codex，請選取 Claude 活動卡片。", ja: "Claude が応答中です。ライトが Codex に固定されている場合は、Claude のアクティビティカードを選択してください。", ko: "Claude가 응답 중입니다. 신호등이 Codex에 고정되어 있으면 Claude 활동 카드를 선택하세요.", es: "Claude está respondiendo. Si el semáforo está fijado en Codex, selecciona la tarjeta de actividad de Claude.", fr: "Claude répond. Si le feu reste associé à Codex, sélectionnez la carte d’activité de Claude.", de: "Claude antwortet. Ist die Ampel auf Codex festgelegt, wählen Sie die Aktivitätskarte von Claude.", pt: "O Claude está respondendo. Se o sinal estiver fixado no Codex, selecione o cartão de atividade do Claude."),
        "No response observed in the current window; background completion is unknown.": localized(zhHant: "目前視窗未偵測到回覆，無法判斷背景任務是否完成。", ja: "現在のウインドウでは応答を検出していません。バックグラウンド処理が完了したかは不明です。", ko: "현재 창에서 응답이 감지되지 않았습니다. 백그라운드 작업의 완료 여부는 알 수 없습니다.", es: "No se detecta respuesta en esta ventana. Se desconoce si la tarea en segundo plano ha terminado.", fr: "Aucune réponse détectée dans cette fenêtre. Impossible de savoir si la tâche en arrière-plan est terminée.", de: "Im aktuellen Fenster ist keine Antwort erkennbar. Ob die Hintergrundaufgabe abgeschlossen ist, ist unklar.", pt: "Nenhuma resposta detectada nesta janela. Não é possível saber se a tarefa em segundo plano terminou."),
        "Claude desktop is not running": localized(zhHant: "Claude 桌面版未執行", ja: "Claude デスクトップアプリは起動していません", ko: "Claude 데스크톱 앱이 실행 중이 아닙니다", es: "La aplicación de escritorio de Claude no está abierta", fr: "L’app de bureau Claude n’est pas ouverte", de: "Claude Desktop läuft nicht", pt: "O app do Claude para computador não está aberto"),
        "Cannot read Claude window status. Open the task conversation; background state is unknown.": localized(zhHant: "無法讀取 Claude 視窗狀態。請開啟任務對話，背景狀態仍未知。", ja: "Claude ウインドウの状態を読み取れません。タスクの会話を開いてください。バックグラウンドの状態は不明です。", ko: "Claude 창 상태를 읽을 수 없습니다. 작업 대화를 여세요. 백그라운드 상태는 알 수 없습니다.", es: "No se puede leer el estado de la ventana de Claude. Abre la conversación de la tarea. Se desconoce el estado en segundo plano.", fr: "Impossible de lire l’état de la fenêtre Claude. Ouvrez la conversation de la tâche. L’état en arrière-plan reste inconnu.", de: "Der Status des Claude-Fensters ist nicht lesbar. Öffnen Sie den Chat zur Aufgabe. Der Hintergrundstatus ist unbekannt.", pt: "Não foi possível ler o estado da janela do Claude. Abra a conversa da tarefa. O estado em segundo plano é desconhecido."),
        "No log yet.": localized(zhHant: "尚無記錄。", ja: "まだログがありません。", ko: "아직 로그가 없습니다.", es: "Aún no hay registros.", fr: "Aucun journal pour le moment.", de: "Noch kein Protokoll vorhanden.", pt: "Ainda não há logs."),
        "Usage cache cleared.": localized(zhHant: "已清除用量與費用快取。", ja: "使用量と費用のキャッシュを消去しました。", ko: "사용량 및 비용 캐시를 지웠습니다.", es: "Se borró la caché de uso y costes.", fr: "Cache de consommation et de coûts vidé.", de: "Cache für Nutzung und Kosten geleert.", pt: "Cache de uso e custos limpo."),
        "Saved OpenAI Cookie cleared.": localized(zhHant: "已清除儲存的 OpenAI Cookie。", ja: "保存済みの OpenAI Cookie を消去しました。", ko: "저장된 OpenAI Cookie를 삭제했습니다.", es: "Se eliminó la cookie guardada de OpenAI.", fr: "Cookie OpenAI enregistré supprimé.", de: "Gespeichertes OpenAI-Cookie gelöscht.", pt: "Cookie salvo da OpenAI removido."),
        "Bundled agent-signal-light CLI was not found. Rebuild or install the packaged app first.": localized(zhHant: "找不到內建的 agent-signal-light CLI。請先重新建置或安裝封裝版應用程式。", ja: "同梱の agent-signal-light CLI が見つかりません。先にアプリを再ビルドするか、パッケージ版をインストールしてください。", ko: "내장된 agent-signal-light CLI를 찾을 수 없습니다. 먼저 앱을 다시 빌드하거나 패키지 버전을 설치하세요.", es: "No se encontró la CLI integrada agent-signal-light. Vuelve a compilar la aplicación o instala la versión empaquetada.", fr: "La CLI intégrée agent-signal-light est introuvable. Recompilez l’app ou installez la version distribuée.", de: "Die mitgelieferte CLI agent-signal-light fehlt. Erstellen Sie die App neu oder installieren Sie das App-Paket.", pt: "A CLI integrada agent-signal-light não foi encontrada. Compile o app novamente ou instale a versão empacotada."),
        "Installing agent-signal-light CLI...": localized(zhHant: "正在安裝 agent-signal-light CLI...", ja: "agent-signal-light CLI をインストール中...", ko: "agent-signal-light CLI 설치 중...", es: "Instalando la CLI agent-signal-light...", fr: "Installation de la CLI agent-signal-light...", de: "CLI agent-signal-light wird installiert...", pt: "Instalando a CLI agent-signal-light..."),
        "Showing ": localized(zhHant: "暫時顯示 ", ja: "一時表示 · ", ko: "임시 표시 · ", es: "Mostrando temporalmente ", fr: "Affichage temporaire · ", de: "Vorübergehend angezeigt · ", pt: "Exibindo temporariamente "),
        "Following ": localized(zhHant: "自動跟隨 · ", ja: "自動追従 · ", ko: "자동 추적 · ", es: "Seguimiento automático · ", fr: "Suivi automatique · ", de: "Automatisch folgen · ", pt: "Seguir automaticamente · "),
        "Open the About page or download page to update.": localized(zhHant: "請開啟「關於」或下載頁面進行更新。", ja: "「情報」またはダウンロードページを開いて更新してください。", ko: "‘정보’ 또는 다운로드 페이지에서 업데이트하세요.", es: "Abre «Acerca de» o la página de descargas para actualizar.", fr: "Pour mettre à jour, ouvrez « À propos » ou la page de téléchargement.", de: "Öffnen Sie zum Aktualisieren „Info“ oder die Downloadseite.", pt: "Abra “Sobre” ou a página de download para atualizar."),
        "Update Available": localized(zhHant: "有可用的更新", ja: "アップデートがあります", ko: "업데이트 가능", es: "Actualización disponible", fr: "Mise à jour disponible", de: "Update verfügbar", pt: "Atualização disponível"),
        "Agent Signal Bar Is Up to Date": localized(zhHant: "Agent Signal Bar 已是最新版本", ja: "Agent Signal Bar は最新です", ko: "Agent Signal Bar가 최신 버전입니다", es: "Agent Signal Bar está actualizado", fr: "Agent Signal Bar est à jour", de: "Agent Signal Bar ist aktuell", pt: "O Agent Signal Bar está atualizado"),
        "Later": localized(zhHant: "稍後", ja: "後で", ko: "나중에", es: "Más tarde", fr: "Plus tard", de: "Später", pt: "Mais tarde"),
        "OK": localized(zhHant: "好", ja: "OK", ko: "확인", es: "Aceptar", fr: "OK", de: "OK", pt: "OK"),
        "Update Check Failed": localized(zhHant: "檢查更新失敗", ja: "アップデートの確認に失敗しました", ko: "업데이트 확인 실패", es: "No se pudieron buscar actualizaciones", fr: "Échec de la recherche de mises à jour", de: "Update-Prüfung fehlgeschlagen", pt: "Falha ao verificar atualizações"),
        "Syncing latest usage; confirmed usage and live counters are retained. Retrying automatically.": localized(zhHant: "正在同步最新用量。已保留確認的用量與即時計數，稍後會自動重試。", ja: "最新の使用量を同期中です。確認済みの使用量とリアルタイムのカウントを保持したまま、自動で再試行します。", ko: "최신 사용량을 동기화하고 있습니다. 확인된 사용량과 실시간 집계는 유지되며 자동으로 다시 시도합니다.", es: "Sincronizando el uso más reciente. Se conservan el uso confirmado y los contadores en tiempo real. Se reintentará automáticamente.", fr: "Synchronisation de la consommation récente. Les données confirmées et les compteurs en direct sont conservés. Nouvelle tentative automatique.", de: "Aktuelle Nutzung wird synchronisiert. Bestätigte Werte und Live-Zähler bleiben erhalten. Der Vorgang wird automatisch wiederholt.", pt: "Sincronizando o uso mais recente. O uso confirmado e os contadores em tempo real foram mantidos. Nova tentativa automática."),
        "Token history scan failed; confirmed usage and live counters are retained.": localized(zhHant: "Token 歷史記錄掃描失敗，已保留確認的用量與即時計數。", ja: "トークン履歴のスキャンに失敗しました。確認済みの使用量とリアルタイムのカウントは保持されます。", ko: "토큰 기록 스캔에 실패했습니다. 확인된 사용량과 실시간 집계는 유지됩니다.", es: "No se pudo analizar el historial de tokens. Se conservan el uso confirmado y los contadores en tiempo real.", fr: "Échec de l’analyse de l’historique des tokens. Les données confirmées et les compteurs en direct sont conservés.", de: "Token-Verlauf konnte nicht eingelesen werden. Bestätigte Werte und Live-Zähler bleiben erhalten.", pt: "Falha ao analisar o histórico de tokens. O uso confirmado e os contadores em tempo real foram mantidos."),
        "Some sessions are still changing; reconciling history while retaining live tokens.": localized(zhHant: "部分工作階段仍在變動。正在核對歷史記錄，並保留即時 Token。", ja: "一部のセッションは更新中です。リアルタイムのトークン数を保持して履歴を照合しています。", ko: "일부 세션이 계속 변경되고 있습니다. 실시간 토큰 수를 유지하면서 기록을 대조하고 있습니다.", es: "Algunas sesiones siguen cambiando. Se comprueba el historial sin perder el recuento de tokens en tiempo real.", fr: "Certaines sessions évoluent encore. L’historique est vérifié en conservant le nombre de tokens en direct.", de: "Einige Sitzungen ändern sich noch. Der Verlauf wird abgeglichen, die Live-Tokenzahl bleibt erhalten.", pt: "Algumas sessões ainda estão mudando. O histórico está sendo conferido sem perder a contagem de tokens em tempo real."),
        "The saved Codex credentials are invalid. Sign in again and retry.": localized(zhHant: "儲存的 Codex 憑證無效。請重新登入後再試。", ja: "保存済みの Codex 認証情報が無効です。再度ログインしてお試しください。", ko: "저장된 Codex 인증 정보가 유효하지 않습니다. 다시 로그인한 후 재시도하세요.", es: "Las credenciales guardadas de Codex no son válidas. Vuelve a iniciar sesión e inténtalo de nuevo.", fr: "Les identifiants Codex enregistrés sont invalides. Reconnectez-vous et réessayez.", de: "Die gespeicherten Codex-Anmeldedaten sind ungültig. Melden Sie sich erneut an und versuchen Sie es noch einmal.", pt: "As credenciais salvas do Codex são inválidas. Entre novamente e tente de novo."),
        "The OpenAI Cookie header is empty or invalid.": localized(zhHant: "OpenAI Cookie 標頭為空或格式無效。", ja: "OpenAI の Cookie ヘッダーが空か無効です。", ko: "OpenAI Cookie 헤더가 비어 있거나 유효하지 않습니다.", es: "La cabecera de cookie de OpenAI está vacía o no es válida.", fr: "L’en-tête Cookie d’OpenAI est vide ou invalide.", de: "Der Cookie-Header von OpenAI ist leer oder ungültig.", pt: "O cabeçalho de cookie da OpenAI está vazio ou é inválido."),
        "No usable browser Cookie was found for the selected Codex account.": localized(zhHant: "找不到適用於所選 Codex 帳號的瀏覽器 Cookie。", ja: "選択した Codex アカウントで使えるブラウザの Cookie が見つかりません。", ko: "선택한 Codex 계정에서 사용할 수 있는 브라우저 Cookie를 찾지 못했습니다.", es: "No se encontró ninguna cookie del navegador válida para la cuenta de Codex elegida.", fr: "Aucun cookie de navigateur utilisable pour le compte Codex sélectionné.", de: "Für das ausgewählte Codex-Konto wurde kein verwendbares Browser-Cookie gefunden.", pt: "Nenhum cookie do navegador pôde ser usado com a conta do Codex selecionada."),
        "The OpenAI Cookie does not match the selected Codex account.": localized(zhHant: "OpenAI Cookie 與所選 Codex 帳號不符。", ja: "OpenAI の Cookie が選択した Codex アカウントと一致しません。", ko: "OpenAI Cookie가 선택한 Codex 계정과 일치하지 않습니다.", es: "La cookie de OpenAI no corresponde a la cuenta de Codex elegida.", fr: "Le cookie OpenAI ne correspond pas au compte Codex sélectionné.", de: "Das OpenAI-Cookie gehört nicht zum ausgewählten Codex-Konto.", pt: "O cookie da OpenAI não corresponde à conta do Codex selecionada."),
        "Codex returned an invalid usage response.": localized(zhHant: "Codex 回傳的用量資料無效。", ja: "Codex から無効な使用量データが返されました。", ko: "Codex에서 유효하지 않은 사용량 데이터를 반환했습니다.", es: "Codex devolvió datos de uso no válidos.", fr: "Codex a renvoyé des données de consommation invalides.", de: "Codex hat ungültige Nutzungsdaten zurückgegeben.", pt: "O Codex retornou dados de uso inválidos."),
        "Codex rejected the saved credentials. Sign in again and retry.": localized(zhHant: "Codex 拒絕了儲存的憑證。請重新登入後再試。", ja: "保存済みの認証情報が Codex に拒否されました。再度ログインしてお試しください。", ko: "Codex가 저장된 인증 정보를 거부했습니다. 다시 로그인한 후 재시도하세요.", es: "Codex rechazó las credenciales guardadas. Vuelve a iniciar sesión e inténtalo de nuevo.", fr: "Codex a refusé les identifiants enregistrés. Reconnectez-vous et réessayez.", de: "Codex hat die gespeicherten Anmeldedaten abgelehnt. Melden Sie sich erneut an und versuchen Sie es noch einmal.", pt: "O Codex recusou as credenciais salvas. Entre novamente e tente de novo."),
        "Limit reset credits require Codex OAuth credentials.": localized(zhHant: "重置限額點數需要 Codex OAuth 憑證。", ja: "利用上限のリセット用クレジットには Codex OAuth の認証情報が必要です。", ko: "한도 초기화 크레딧에는 Codex OAuth 인증 정보가 필요합니다.", es: "Los créditos para restablecer límites requieren credenciales de Codex OAuth.", fr: "Les crédits de réinitialisation des limites nécessitent des identifiants Codex OAuth.", de: "Guthaben zum Zurücksetzen von Limits erfordert Codex OAuth-Anmeldedaten.", pt: "Os créditos para redefinir limites exigem credenciais do Codex OAuth."),
        "Codex OAuth credentials could not be refreshed right now. Cached data is retained.": localized(zhHant: "暫時無法更新 Codex OAuth 憑證，已保留快取資料。", ja: "現在 Codex OAuth の認証情報を更新できません。キャッシュは保持されています。", ko: "지금은 Codex OAuth 인증 정보를 갱신할 수 없습니다. 캐시된 데이터는 유지됩니다.", es: "No se han podido renovar las credenciales de Codex OAuth. Se conservan los datos en caché.", fr: "Impossible d’actualiser les identifiants Codex OAuth pour le moment. Les données en cache sont conservées.", de: "Codex OAuth-Anmeldedaten können derzeit nicht erneuert werden. Die Daten im Cache bleiben erhalten.", pt: "Não foi possível atualizar as credenciais do Codex OAuth agora. Os dados em cache foram mantidos."),
        "Codex rejected the OAuth refresh token. Sign in again and retry.": localized(zhHant: "Codex 拒絕了 OAuth 重新整理權杖。請重新登入後再試。", ja: "OAuth 更新トークンが Codex に拒否されました。再度ログインしてお試しください。", ko: "Codex가 OAuth 갱신 토큰을 거부했습니다. 다시 로그인한 후 재시도하세요.", es: "Codex rechazó el token de actualización de OAuth. Vuelve a iniciar sesión e inténtalo de nuevo.", fr: "Codex a refusé le jeton d’actualisation OAuth. Reconnectez-vous et réessayez.", de: "Codex hat das OAuth-Aktualisierungstoken abgelehnt. Melden Sie sich erneut an und versuchen Sie es noch einmal.", pt: "O Codex recusou o token de atualização do OAuth. Entre novamente e tente de novo."),
        "The Codex account changed during refresh. Usage will be fetched again for the current account.": localized(zhHant: "更新期間 Codex 帳號已切換，將重新取得目前帳號的用量。", ja: "更新中に Codex アカウントが切り替わりました。現在のアカウントの使用量を再取得します。", ko: "새로 고침 중에 Codex 계정이 바뀌었습니다. 현재 계정의 사용량을 다시 가져옵니다.", es: "La cuenta de Codex cambió durante la actualización. Se volverá a consultar el uso de la cuenta actual.", fr: "Le compte Codex a changé pendant l’actualisation. La consommation du compte actuel va être récupérée à nouveau.", de: "Das Codex-Konto hat sich beim Aktualisieren geändert. Die Nutzung wird für das aktuelle Konto neu abgerufen.", pt: "A conta do Codex mudou durante a atualização. O uso da conta atual será consultado novamente."),
        "Codex did not return rate-limit data for this account.": localized(zhHant: "Codex 未回傳此帳號的用量限制資料。", ja: "このアカウントの利用制限データが Codex から返されませんでした。", ko: "Codex가 이 계정의 사용 한도 데이터를 반환하지 않았습니다.", es: "Codex no devolvió datos de límites de uso para esta cuenta.", fr: "Codex n’a pas renvoyé les limites d’utilisation de ce compte.", de: "Codex hat für dieses Konto keine Daten zu Nutzungslimits geliefert.", pt: "O Codex não retornou dados de limites de uso desta conta."),
        "The selected agent is not running. Other agents are running; switch in Light Agent if needed.": localized(zhHant: "所選 Agent 尚未執行。其他 Agent 正在執行，必要時可在「燈效 Agent」切換。", ja: "選択したエージェントは実行されていません。他のエージェントは実行中です。必要に応じて「信号対象」で切り替えてください。", ko: "선택한 에이전트는 실행 중이 아닙니다. 다른 에이전트가 실행 중이므로 필요한 경우 ‘신호 Agent’에서 전환하세요.", es: "El agente elegido no está en ejecución. Hay otros agentes activos. Si lo necesitas, cambia en «Agent de luz».", fr: "L’agent sélectionné est inactif. D’autres agents sont actifs. Si besoin, changez d’agent dans « Agent du signal ».", de: "Der gewählte Agent läuft nicht. Andere Agenten sind aktiv. Wechseln Sie bei Bedarf unter „Signal Agent“.", pt: "O agente selecionado não está em execução. Há outros agentes ativos. Se necessário, altere a seleção em “Agent do sinal”."),
        "Desktop running": localized(zhHant: "桌面版執行中", ja: "デスクトップ版実行中", ko: "데스크톱 앱 실행 중", es: "App de escritorio en ejecución", fr: "App de bureau en cours", de: "Desktop-App läuft", pt: "App desktop em execução"),
        "Terminal detected": localized(zhHant: "已偵測到終端機", ja: "ターミナルを検出", ko: "터미널 감지됨", es: "Se detectó la terminal", fr: "Terminal détecté", de: "Terminal erkannt", pt: "Terminal detectado"),
        "Terminal running": localized(zhHant: "終端機執行中", ja: "ターミナル実行中", ko: "터미널 실행 중", es: "Terminal en ejecución", fr: "Terminal actif", de: "Terminal läuft", pt: "Terminal em execução"),
        "IDE detected": localized(zhHant: "已偵測到 IDE", ja: "IDE を検出", ko: "IDE 감지됨", es: "IDE detectado", fr: "IDE détecté", de: "IDE erkannt", pt: "IDE detectado"),
        "IDE running": localized(zhHant: "IDE 執行中", ja: "IDE 起動中", ko: "IDE 실행 중", es: "IDE en ejecución", fr: "IDE en cours d’exécution", de: "IDE läuft", pt: "IDE em execução"),
        "Local detected": localized(zhHant: "已偵測到本機整合", ja: "ローカル連携を検出", ko: "로컬 연동 감지됨", es: "Integración local detectada", fr: "Intégration locale détectée", de: "Lokale Integration erkannt", pt: "Integração local detectada"),
        "Local running": localized(zhHant: "本機接入正在執行", ja: "ローカル連携が実行中", ko: "로컬 연동 실행 중", es: "Integración local en ejecución", fr: "Intégration locale en cours", de: "Lokale Integration läuft", pt: "Integração local em execução"),
        "now": localized(zhHant: "現在", ja: "今", ko: "지금", es: "ahora", fr: "maintenant", de: "jetzt", pt: "agora"),
        "Awaiting refresh": localized(zhHant: "等待重新整理", ja: "更新待ち", ko: "새로 고침 대기 중", es: "Esperando actualización", fr: "En attente d’actualisation", de: "Warten auf Aktualisierung", pt: "Aguardando atualização"),
        "Scope unavailable": localized(zhHant: "額度範圍未知", ja: "利用枠の範囲が不明", ko: "할당량 범위 알 수 없음", es: "Ámbito de cuota desconocido", fr: "Portée du quota inconnue", de: "Kontingentbereich unbekannt", pt: "Escopo da cota desconhecido"),
        "Saved account": localized(zhHant: "已儲存的帳號", ja: "保存済みアカウント", ko: "저장된 계정", es: "Cuenta guardada", fr: "Compte enregistré", de: "Gespeichertes Konto", pt: "Conta salva"),
        "Source unavailable": localized(zhHant: "來源不明", ja: "取得元不明", ko: "출처 알 수 없음", es: "Fuente no disponible", fr: "Source indisponible", de: "Quelle nicht verfügbar", pt: "Fonte indisponível"),
        "Manual Cookie": localized(zhHant: "手動輸入的 Cookie", ja: "手動入力の Cookie", ko: "수동 Cookie", es: "Cookie manual", fr: "Cookie manuel", de: "Manuelles Cookie", pt: "Cookie manual"),
        "Browser Cookie": localized(zhHant: "瀏覽器 Cookie", ja: "ブラウザの Cookie", ko: "브라우저 Cookie", es: "Cookie del navegador", fr: "Cookie du navigateur", de: "Browser-Cookie", pt: "Cookie do navegador"),
        "Local session": localized(zhHant: "本機工作階段", ja: "ローカルセッション", ko: "로컬 세션", es: "Sesión local", fr: "Session locale", de: "Lokale Sitzung", pt: "Sessão local"),
        "Top Left": localized(zhHant: "左上", ja: "左上", ko: "왼쪽 위", es: "Arriba a la izquierda", fr: "En haut à gauche", de: "Oben links", pt: "Superior esquerdo"),
        "Top Right": localized(zhHant: "右上", ja: "右上", ko: "오른쪽 위", es: "Arriba a la derecha", fr: "En haut à droite", de: "Oben rechts", pt: "Superior direito"),
        "Bottom Left": localized(zhHant: "左下", ja: "左下", ko: "왼쪽 아래", es: "Abajo a la izquierda", fr: "En bas à gauche", de: "Unten links", pt: "Inferior esquerdo"),
        "Loud": localized(zhHant: "響亮", ja: "大きめ", ko: "크게", es: "Fuerte", fr: "Fort", de: "Laut", pt: "Alto"),
        "Bright": localized(zhHant: "清亮", ja: "明るい音", ko: "맑게", es: "Brillante", fr: "Clair", de: "Hell", pt: "Brilhante"),
        "Glass Bell": localized(zhHant: "玻璃鈴", ja: "ガラスのベル", ko: "유리 종", es: "Campana de cristal", fr: "Cloche de verre", de: "Glasglöckchen", pt: "Sino de vidro"),
        "Marimba": localized(zhHant: "木琴", ja: "マリンバ", ko: "마림바", es: "Marimba", fr: "Marimba", de: "Marimba", pt: "Marimba"),
        "Bubbles": localized(zhHant: "氣泡", ja: "泡", ko: "거품", es: "Burbujas", fr: "Bulles", de: "Blasen", pt: "Bolhas"),
        "Tick": localized(zhHant: "短促", ja: "短い音", ko: "짧게", es: "Tic", fr: "Tic", de: "Tick", pt: "Tique"),
        "Round": localized(zhHant: "圓潤", ja: "まろやか", ko: "부드럽게", es: "Redondo", fr: "Rond", de: "Rund", pt: "Encorpado"),
        "Wood Block": localized(zhHant: "木擊", ja: "ウッドブロック", ko: "우드블록", es: "Caja china", fr: "Bloc de bois", de: "Holzblock", pt: "Bloco de madeira"),
        "Droplet": localized(zhHant: "水滴", ja: "しずく", ko: "물방울", es: "Gota", fr: "Goutte", de: "Wassertropfen", pt: "Gota"),
        "Soft Tap": localized(zhHant: "輕觸", ja: "軽いタップ", ko: "가벼운 탭", es: "Toque suave", fr: "Toc léger", de: "Leises Tippen", pt: "Toque suave"),
        "Single Lamp": localized(zhHant: "單燈", ja: "1灯", ko: "단일 램프", es: "Una luz", fr: "Un feu", de: "Ein Licht", pt: "Uma luz"),
        "Slow flash": localized(zhHant: "慢閃", ja: "ゆっくり点滅", ko: "느린 깜박임", es: "Parpadeo lento", fr: "Clignotement lent", de: "Langsam blinken", pt: "Piscar lento"),
        "Steady": localized(zhHant: "恆亮", ja: "常時点灯", ko: "계속 켜짐", es: "Luz fija", fr: "Fixe", de: "Dauerlicht", pt: "Luz fixa"),
        "Fast flash": localized(zhHant: "快閃", ja: "速く点滅", ko: "빠른 깜박임", es: "Parpadeo rápido", fr: "Clignotement rapide", de: "Schnell blinken", pt: "Piscar rápido"),
        "Breathe": localized(zhHant: "呼吸", ja: "ゆっくり明滅", ko: "숨쉬기", es: "Pulsación", fr: "Pulsation", de: "Pulsieren", pt: "Pulsar"),
        "Red": localized(zhHant: "紅燈", ja: "赤", ko: "빨간색", es: "Rojo", fr: "Rouge", de: "Rot", pt: "Vermelho"),
        "Yellow": localized(zhHant: "黃燈", ja: "黄", ko: "노란색", es: "Amarillo", fr: "Jaune", de: "Gelb", pt: "Amarelo"),
        "Green": localized(zhHant: "綠燈", ja: "緑", ko: "초록색", es: "Verde", fr: "Vert", de: "Grün", pt: "Verde"),
        "Codex CLI": localized(zhHant: "Codex CLI", ja: "Codex CLI", ko: "Codex CLI", es: "Codex CLI", fr: "Codex CLI", de: "Codex CLI", pt: "Codex CLI"),
        "Claude Desktop": localized(zhHant: "Claude 桌面版", ja: "Claude デスクトップ版", ko: "Claude 데스크톱", es: "Claude Desktop", fr: "Claude Desktop", de: "Claude Desktop", pt: "Claude Desktop"),
        "Select Agent": localized(zhHant: "選擇 Agent", ja: "エージェントを選択", ko: "에이전트 선택", es: "Elegir agente", fr: "Choisir un agent", de: "Agent auswählen", pt: "Selecionar agente"),
        "All Agents": localized(zhHant: "全部 Agent", ja: "すべてのエージェント", ko: "모든 에이전트", es: "Todos los agentes", fr: "Tous les agents", de: "Alle Agenten", pt: "Todos os agentes"),
        "Tool Failed": localized(zhHant: "工具執行失敗", ja: "ツール失敗", ko: "도구 실패", es: "Error de herramienta", fr: "Échec de l’outil", de: "Werkzeug fehlgeschlagen", pt: "Falha da ferramenta"),
        "Config Changed": localized(zhHant: "設定已變更", ja: "設定を変更", ko: "설정 변경됨", es: "Configuración modificada", fr: "Configuration modifiée", de: "Konfiguration geändert", pt: "Configuração alterada"),
        "Directory Changed": localized(zhHant: "目錄已變更", ja: "ディレクトリを変更", ko: "디렉터리 변경됨", es: "Directorio cambiado", fr: "Dossier modifié", de: "Verzeichnis geändert", pt: "Diretório alterado"),
        "Input Requested": localized(zhHant: "要求輸入", ja: "入力を要求", ko: "입력 요청됨", es: "Entrada solicitada", fr: "Saisie demandée", de: "Eingabe angefordert", pt: "Entrada solicitada"),
        "Input Returned": localized(zhHant: "已收到輸入", ja: "入力を受信", ko: "입력 수신됨", es: "Entrada recibida", fr: "Saisie reçue", de: "Eingabe erhalten", pt: "Entrada recebida"),
        "File Changed": localized(zhHant: "檔案已變更", ja: "ファイルを変更", ko: "파일 변경됨", es: "Archivo modificado", fr: "Fichier modifié", de: "Datei geändert", pt: "Arquivo alterado"),
        "Instructions Loaded": localized(zhHant: "指示已載入", ja: "指示を読み込み済み", ko: "지침 로드됨", es: "Instrucciones cargadas", fr: "Instructions chargées", de: "Anweisungen geladen", pt: "Instruções carregadas"),
        "Task Created": localized(zhHant: "任務已建立", ja: "タスクを作成", ko: "작업 생성됨", es: "Tarea creada", fr: "Tâche créée", de: "Aufgabe erstellt", pt: "Tarefa criada"),
        "Task Completed": localized(zhHant: "任務已完成", ja: "タスク完了", ko: "작업 완료", es: "Tarea completada", fr: "Tâche terminée", de: "Aufgabe abgeschlossen", pt: "Tarefa concluída"),
        "Teammate Idle": localized(zhHant: "團隊成員閒置中", ja: "チームメンバーが待機中", ko: "팀원 대기 중", es: "Miembro del equipo inactivo", fr: "Membre de l’équipe inactif", de: "Teammitglied inaktiv", pt: "Membro da equipe ocioso"),
        "Prompt Expanded": localized(zhHant: "提示詞已展開", ja: "プロンプトを展開", ko: "프롬프트 확장됨", es: "Prompt ampliado", fr: "Prompt développé", de: "Prompt erweitert", pt: "Prompt expandido"),
        "Tool Batch Done": localized(zhHant: "工具批次已完成", ja: "ツールの一括実行が完了", ko: "도구 일괄 실행 완료", es: "Lote de herramientas finalizado", fr: "Lot d’outils terminé", de: "Werkzeuggruppe abgeschlossen", pt: "Lote de ferramentas concluído"),
        "Compacted": localized(zhHant: "上下文已壓縮", ja: "コンテキストを圧縮済み", ko: "컨텍스트 압축됨", es: "Contexto compactado", fr: "Contexte compressé", de: "Kontext komprimiert", pt: "Contexto compactado"),
        "Permission Denied": localized(zhHant: "授權遭拒", ja: "権限が拒否されました", ko: "권한 거부됨", es: "Permiso denegado", fr: "Autorisation refusée", de: "Berechtigung verweigert", pt: "Permissão negada"),
        "Stop Failed": localized(zhHant: "停止失敗", ja: "停止に失敗", ko: "중지 실패", es: "No se pudo detener", fr: "Échec de l’arrêt", de: "Anhalten fehlgeschlagen", pt: "Falha ao parar"),
        "Worktree Created": localized(zhHant: "已建立工作樹", ja: "ワークツリーを作成", ko: "작업 트리 생성됨", es: "Árbol de trabajo creado", fr: "Arbre de travail créé", de: "Arbeitsbaum erstellt", pt: "Árvore de trabalho criada"),
        "Worktree Removed": localized(zhHant: "已移除工作樹", ja: "作業ツリーを削除", ko: "작업 트리 삭제됨", es: "Árbol de trabajo eliminado", fr: "Arbre de travail supprimé", de: "Arbeitsbaum entfernt", pt: "Árvore de trabalho removida"),
        "Compacting Context": localized(zhHant: "正在壓縮上下文", ja: "コンテキストを圧縮中", ko: "컨텍스트 압축 중", es: "Compactando el contexto", fr: "Compression du contexte", de: "Kontext wird komprimiert", pt: "Compactando o contexto"),
        "Switching account…": localized(zhHant: "正在切換帳號…", ja: "アカウントを切り替え中…", ko: "계정 전환 중…", es: "Cambiando de cuenta…", fr: "Changement de compte…", de: "Konto wird gewechselt…", pt: "Trocando de conta…"),
        "Waiting for sign-in…": localized(zhHant: "正在等待登入完成…", ja: "ログインの完了を待っています…", ko: "로그인 완료 대기 중…", es: "Esperando a que se inicie sesión…", fr: "En attente de connexion…", de: "Warten auf Anmeldung…", pt: "Aguardando o login…"),
        "No verified quota. Choose a source and sign in in Usage settings.": localized(zhHant: "尚未驗證額度。請在「用量」設定中選擇來源並登入。", ja: "利用枠を確認できません。「使用量」設定で取得元を選び、ログインしてください。", ko: "확인된 한도가 없습니다. 사용량 설정에서 출처를 선택하고 로그인하세요.", es: "No hay cuota verificada. Elige una fuente e inicia sesión en los ajustes de uso.", fr: "Aucun quota vérifié. Choisissez une source et connectez-vous dans les réglages de consommation.", de: "Kein bestätigtes Kontingent. Wähle in den Nutzungseinstellungen eine Quelle und melde dich an.", pt: "Nenhuma cota verificada. Escolha uma fonte e faça login nas configurações de uso."),
        "Prepaid balance; separate from monthly budget and cloud credits.": localized(zhHant: "預付餘額，與每月預算及雲端額度分開計算。", ja: "前払い残高です。月間予算やクラウドクレジットとは別に扱われます。", ko: "선불 잔액은 월 예산 및 클라우드 크레딧과 별도로 계산됩니다.", es: "El saldo de prepago es independiente del presupuesto mensual y de los créditos en la nube.", fr: "Le solde prépayé est distinct du budget mensuel et des crédits cloud.", de: "Das Prepaid-Guthaben ist unabhängig vom Monatsbudget und vom Cloud-Guthaben.", pt: "O saldo pré-pago é separado do orçamento mensal e dos créditos na nuvem."),
        "Remaining monthly extra usage budget, separate from subscription quota.": localized(zhHant: "每月額外用量預算的剩餘比例，與訂閱額度分開計算。", ja: "追加使用分の月間予算の残り割合です。サブスクリプションの利用枠とは別です。", ko: "추가 사용량 월 예산의 잔여 비율로, 구독 한도와는 별개입니다.", es: "Porcentaje restante del presupuesto mensual para uso adicional, independiente de la cuota de la suscripción.", fr: "Part du budget mensuel restante pour la consommation supplémentaire, distincte du quota d’abonnement.", de: "Verbleibender Anteil des Monatsbudgets für zusätzliche Nutzung, unabhängig vom Abo-Kontingent.", pt: "Percentual restante do orçamento mensal para uso extra, separado da cota da assinatura."),
        "Selected window unavailable. Choose another window below.": localized(zhHant: "所選週期暫無資料。請在下方選擇其他週期。", ja: "選んだ期間のデータがありません。下から別の期間を選んでください。", ko: "선택한 기간의 데이터가 없습니다. 아래에서 다른 기간을 선택하세요.", es: "El periodo elegido no está disponible. Elige otro más abajo.", fr: "La période sélectionnée est indisponible. Choisissez-en une autre ci-dessous.", de: "Der gewählte Zeitraum ist nicht verfügbar. Wähle unten einen anderen.", pt: "O período selecionado não está disponível. Escolha outro abaixo."),
        "Previous snapshot; awaiting refresh.": localized(zhHant: "上次讀取的結果，等待更新。", ja: "前回の取得結果です。更新を待っています。", ko: "이전 조회 결과입니다. 새로 고침 대기 중입니다.", es: "Lectura anterior, pendiente de actualización.", fr: "Relevé précédent, en attente d’actualisation.", de: "Letzter Abruf, Aktualisierung ausstehend.", pt: "Leitura anterior, aguardando atualização."),
        "Current account subscription quota": localized(zhHant: "目前帳號的訂閱額度", ja: "現在のアカウントの契約利用枠", ko: "현재 계정의 구독 한도", es: "Cuota de suscripción de la cuenta actual", fr: "Quota d’abonnement du compte actuel", de: "Abo-Kontingent des aktuellen Kontos", pt: "Cota da assinatura da conta atual"),
        "Today’s and historical costs use the latest available rate. Account extra usage keeps its billing currency.": localized(zhHant: "今日與過往費用均依最新可用匯率估算。帳號的額外用量保留原計費幣別。", ja: "今日と過去の費用は、取得できた最新の為替レートで換算します。アカウントの追加使用分は請求通貨で表示します。", ko: "오늘과 과거 비용은 가장 최근에 확인한 환율로 계산됩니다. 계정의 추가 사용량은 청구 통화로 표시됩니다.", es: "Los costes de hoy y los anteriores se calculan con el último tipo de cambio disponible. El uso adicional de la cuenta conserva la moneda de facturación.", fr: "Les coûts du jour et des jours précédents sont estimés au dernier taux disponible. La consommation supplémentaire du compte reste dans la devise de facturation.", de: "Heutige und frühere Kosten werden zum letzten verfügbaren Wechselkurs berechnet. Zusätzliche Kontonutzung wird in der Abrechnungswährung angezeigt.", pt: "Os custos de hoje e dos dias anteriores usam a taxa de câmbio mais recente disponível. O uso extra da conta mantém a moeda de cobrança."),
        "Refresh exchange rates": localized(zhHant: "更新匯率", ja: "為替レートを更新", ko: "환율 새로 고침", es: "Actualizar tipos de cambio", fr: "Actualiser les taux de change", de: "Wechselkurse aktualisieren", pt: "Atualizar taxas de câmbio"),
        "Refresh exchange rates (updated daily)": localized(zhHant: "更新匯率（每日更新）", ja: "為替レートを更新（毎日更新）", ko: "환율 새로 고침(매일 업데이트)", es: "Actualizar tipos de cambio (actualización diaria)", fr: "Actualiser les taux de change (mise à jour quotidienne)", de: "Wechselkurse aktualisieren (täglich)", pt: "Atualizar taxas de câmbio (atualização diária)"),
        "Exchange rate source, updated once a day": localized(zhHant: "匯率來源，每天更新一次", ja: "為替レートの取得元（1 日 1 回更新）", ko: "환율 출처, 하루 한 번 업데이트", es: "Fuente del tipo de cambio, actualizada una vez al día", fr: "Source des taux de change, mise à jour une fois par jour", de: "Quelle der Wechselkurse, täglich aktualisiert", pt: "Fonte das taxas de câmbio, atualizada uma vez por dia"),
        "Fetching exchange rates; showing USD for now": localized(zhHant: "正在取得匯率，暫以 USD 顯示", ja: "為替レートを取得中です。現在は USD で表示しています", ko: "환율을 가져오는 중입니다. 일시적으로 USD로 표시합니다", es: "Obteniendo tipos de cambio. De momento se muestra en USD", fr: "Récupération des taux de change. Affichage provisoire en USD", de: "Wechselkurse werden abgerufen. Anzeige vorerst in USD", pt: "Buscando taxas de câmbio. Exibição temporária em USD"),
        "Exchange rate unavailable; showing USD": localized(zhHant: "匯率暫時無法取得，以 USD 顯示", ja: "為替レートを取得できないため、USD で表示しています", ko: "환율을 가져올 수 없어 USD로 표시합니다", es: "Tipo de cambio no disponible. Se muestra en USD", fr: "Taux de change indisponible. Affichage en USD", de: "Wechselkurs nicht verfügbar. Anzeige in USD", pt: "Taxa de câmbio indisponível. Exibição em USD"),
        " · update failed, using cache": localized(zhHant: " · 更新失敗，使用快取", ja: " · 更新に失敗したためキャッシュを使用", ko: " · 업데이트 실패, 캐시 사용", es: " · Error al actualizar, se usa la caché", fr: " · Échec de la mise à jour, utilisation du cache", de: " · Aktualisierung fehlgeschlagen, gespeicherter Kurs wird verwendet", pt: " · Falha ao atualizar, usando o cache"),
        " · cached rate": localized(zhHant: " · 快取匯率", ja: " · キャッシュ済みの為替レート", ko: " · 캐시된 환율", es: " · Tipo de cambio en caché", fr: " · Taux en cache", de: " · Gespeicherter Kurs", pt: " · Taxa em cache"),
        "Export diagnostics package?": localized(zhHant: "要匯出診斷套件嗎？", ja: "診断パッケージを書き出しますか？", ko: "진단 패키지를 내보낼까요?", es: "¿Exportar el paquete de diagnóstico?", fr: "Exporter le paquet de diagnostic ?", de: "Diagnosepaket exportieren?", pt: "Exportar pacote de diagnóstico?"),
        "Cancel": localized(zhHant: "取消", ja: "キャンセル", ko: "취소", es: "Cancelar", fr: "Annuler", de: "Abbrechen", pt: "Cancelar"),
        "The diagnostics package includes status snapshots and local paths such as project root, state file, and export path. It does not copy Codex or Claude credential configuration.": localized(zhHant: "診斷套件包含狀態快照與本機路徑，例如專案根目錄、狀態檔及匯出路徑。系統不會複製 Codex 或 Claude 的憑證設定。", ja: "診断パッケージには状態のスナップショットと、プロジェクトのルート、状態ファイル、書き出し先などのローカルパスが含まれます。Codex や Claude の認証情報の設定はコピーされません。", ko: "진단 패키지에는 상태 스냅샷과 프로젝트 루트, 상태 파일, 내보내기 위치 등의 로컬 경로가 포함됩니다. Codex 또는 Claude의 인증 정보 설정은 복사하지 않습니다.", es: "El paquete incluye instantáneas de estado y rutas locales como la raíz del proyecto, el archivo de estado y el destino de la exportación. No se copia la configuración de credenciales de Codex ni de Claude.", fr: "Le paquet contient des instantanés d’état et des chemins locaux, dont la racine du projet, le fichier d’état et le chemin d’exportation. Les paramètres d’authentification de Codex et de Claude ne sont pas copiés.", de: "Das Diagnosepaket enthält Statusaufnahmen und lokale Pfade wie Projektstamm, Statusdatei und Exportziel. Die Einstellungen für die Zugangsdaten von Codex und Claude werden nicht kopiert.", pt: "O pacote inclui registros do estado atual e caminhos locais, como a raiz do projeto, o arquivo de estado e o destino da exportação. As configurações de credenciais do Codex e do Claude não são copiadas."),
        "Settings pages": localized(zhHant: "設定頁面", ja: "設定ページ", ko: "설정 페이지", es: "Páginas de ajustes", fr: "Pages de réglages", de: "Einstellungsseiten", pt: "Páginas de configurações"),
        "Appearance & Language": localized(zhHant: "外觀與語言", ja: "外観と言語", ko: "모양 및 언어", es: "Apariencia e idioma", fr: "Apparence et langue", de: "Darstellung und Sprache", pt: "Aparência e idioma"),
        "Startup": localized(zhHant: "啟動與執行", ja: "起動と動作", ko: "시작 및 실행", es: "Inicio", fr: "Démarrage", de: "Startverhalten", pt: "Inicialização"),
        "Rhythm": localized(zhHant: "燈光節奏", ja: "点灯リズム", ko: "점멸 리듬", es: "Ritmo de las luces", fr: "Rythme des voyants", de: "Blinkrhythmus", pt: "Ritmo das luzes"),
        "Sound": localized(zhHant: "聲音", ja: "サウンド", ko: "소리", es: "Sonido", fr: "Son", de: "Ton", pt: "Som"),
        "The light follows the most active agent": localized(zhHant: "指示燈會跟隨最活躍的 Agent", ja: "ランプは最もアクティブなエージェントに追従します", ko: "가장 활발한 에이전트에 맞춰 표시등이 바뀝니다", es: "El indicador sigue al agente más activo", fr: "Le voyant suit l’agent le plus actif", de: "Die Ampel folgt dem aktivsten Agenten", pt: "O indicador acompanha o agente mais ativo"),
        "Follow": localized(zhHant: "跟隨", ja: "追従先", ko: "추적 대상", es: "Seguimiento", fr: "Suivi", de: "Folgen", pt: "Seguir"),
        "While the selected agent is idle, the light can follow another agent. Usage and quota stay with the selected provider.": localized(zhHant: "所選 Agent 閒置時，燈號可暫時跟隨其他 Agent。用量與額度仍顯示所選平台的資料。", ja: "選択したエージェントが待機中のときは、別のエージェントに合わせてランプが点灯します。使用量と利用枠は選択したサービスのままです。", ko: "선택한 에이전트가 유휴 상태일 때 표시등이 다른 에이전트를 따라갈 수 있습니다. 사용량과 한도는 선택한 서비스의 데이터를 계속 표시합니다.", es: "Si el agente elegido está inactivo, la luz puede seguir a otro agente. El uso y la cuota siguen correspondiendo al proveedor elegido.", fr: "Quand l’agent sélectionné est inactif, le voyant peut suivre un autre agent. La consommation et le quota restent ceux du service sélectionné.", de: "Ist der gewählte Agent inaktiv, kann die Leuchte einem anderen Agenten folgen. Nutzung und Kontingent beziehen sich weiterhin auf den gewählten Anbieter.", pt: "Quando o agente selecionado está ocioso, a luz pode acompanhar outro agente. O uso e a cota continuam sendo os do provedor selecionado."),
        "Light debug mode": localized(zhHant: "燈號偵錯模式", ja: "ランプのデバッグモード", ko: "표시등 디버그 모드", es: "Modo de prueba de luces", fr: "Mode de test des voyants", de: "Leuchtentest", pt: "Modo de teste de luzes"),
        "Normal agent lighting is paused; the status bar and floating light are driven by debug controls.": localized(zhHant: "一般 Agent 燈效已暫停。狀態列和浮動燈號目前由偵錯控制項控制。", ja: "通常のエージェント表示を一時停止しています。ステータスバーとフローティングランプはデバッグ操作で制御されます。", ko: "일반 에이전트 표시등이 일시 중지되었습니다. 디버그 제어로 상태 막대와 플로팅 표시등을 조작합니다.", es: "Las luces normales de los agentes están en pausa. Los controles de prueba manejan la barra de estado y la luz flotante.", fr: "Les voyants habituels des agents sont en pause. Les commandes de test pilotent la barre d’état et le voyant flottant.", de: "Die normale Agentenanzeige ist pausiert. Die Teststeuerung übernimmt die Statusleiste und die schwebende Leuchte.", pt: "As luzes normais dos agentes estão em pausa. Os controles de teste comandam a barra de status e a luz flutuante."),
        "Switch usage platform": localized(zhHant: "切換用量平台", ja: "使用量を表示するサービスを切り替え", ko: "사용량 표시 서비스 전환", es: "Cambiar el proveedor de uso", fr: "Changer de service suivi", de: "Anbieter für die Nutzungsanzeige wechseln", pt: "Trocar provedor de uso"),
        "Automatic mode falls back to an available source if the preferred source fails.": localized(zhHant: "若首選來源失敗，自動模式會改用其他可用來源。", ja: "自動モードでは、優先する取得元で失敗した場合に別の利用可能な取得元に切り替えます。", ko: "자동 모드에서는 기본 출처를 사용할 수 없으면 다른 출처로 전환합니다.", es: "En modo automático, si falla la fuente preferida, se usa otra disponible.", fr: "En mode automatique, si la source préférée échoue, une autre source disponible prend le relais.", de: "Ist die bevorzugte Quelle nicht erreichbar, wechselt der Automatikmodus zu einer verfügbaren Quelle.", pt: "No modo automático, se a fonte preferida falhar, outra fonte disponível será usada."),
        "Monitoring": localized(zhHant: "監控", ja: "監視", ko: "모니터링", es: "Supervisión", fr: "Surveillance", de: "Überwachung", pt: "Monitoramento"),
        "Usage Status": localized(zhHant: "用量狀態", ja: "使用量の取得状況", ko: "사용량 상태", es: "Estado del uso", fr: "État de la consommation", de: "Nutzungsstatus", pt: "Status do uso"),
        "Actual Source": localized(zhHant: "實際來源", ja: "使用中の取得元", ko: "실제 출처", es: "Fuente utilizada", fr: "Source utilisée", de: "Verwendete Quelle", pt: "Fonte usada"),
        "Usage Updated": localized(zhHant: "用量更新時間", ja: "使用量の更新日時", ko: "사용량 갱신 시각", es: "Última actualización del uso", fr: "Consommation mise à jour le", de: "Nutzung aktualisiert", pt: "Última atualização do uso"),
        "Reset Credits": localized(zhHant: "額度重設次數", ja: "利用枠のリセット回数", ko: "한도 초기화 횟수", es: "Reinicios de cuota", fr: "Réinitialisations du quota", de: "Kontingent-Resets", pt: "Redefinições de cota"),
        "CLI Version": localized(zhHant: "CLI 版本", ja: "CLI バージョン", ko: "CLI 버전", es: "Versión de la CLI", fr: "Version de la CLI", de: "CLI-Version", pt: "Versão da CLI"),
        "Service Status": localized(zhHant: "服務狀態", ja: "サービスの状態", ko: "서비스 상태", es: "Estado del servicio", fr: "État du service", de: "Dienststatus", pt: "Status do serviço"),
        "Usage refresh failed": localized(zhHant: "用量更新失敗", ja: "使用量の更新に失敗しました", ko: "사용량 새로 고침 실패", es: "Error al actualizar el uso", fr: "Échec de l’actualisation de la consommation", de: "Nutzung konnte nicht aktualisiert werden", pt: "Falha ao atualizar o uso"),
        "Reset credits refresh failed": localized(zhHant: "額度重設次數更新失敗", ja: "利用枠のリセット回数を更新できませんでした", ko: "한도 초기화 횟수 새로 고침 실패", es: "Error al actualizar los reinicios de cuota", fr: "Échec de l’actualisation des réinitialisations du quota", de: "Kontingent-Resets konnten nicht aktualisiert werden", pt: "Falha ao atualizar as redefinições de cota"),
        "Choose Codex usage data source": localized(zhHant: "選擇 Codex 用量資料來源", ja: "Codex の使用量の取得元を選択", ko: "Codex 사용량 데이터 출처 선택", es: "Elegir la fuente de datos de uso de Codex", fr: "Choisir la source des données de consommation de Codex", de: "Quelle für Codex-Nutzungsdaten wählen", pt: "Escolher a fonte dos dados de uso do Codex"),
        "Choose OpenAI cookie mode": localized(zhHant: "選擇 OpenAI Cookie 模式", ja: "OpenAI の Cookie モードを選択", ko: "OpenAI 쿠키 모드 선택", es: "Elegir el modo de cookies de OpenAI", fr: "Choisir le mode de gestion des cookies OpenAI", de: "Cookie-Modus für OpenAI wählen", pt: "Escolher o modo de cookies da OpenAI"),
        "Codex credentials are selected; Cookie settings are not used.": localized(zhHant: "目前使用 Codex 憑證，不會套用 Cookie 設定。", ja: "Codex の認証情報を使用します。Cookie の設定は適用されません。", ko: "Codex 인증 정보를 사용하며 쿠키 설정은 적용되지 않습니다.", es: "Se usan las credenciales de Codex. Los ajustes de cookies no se aplican.", fr: "Les identifiants Codex sont utilisés. Les réglages des cookies ne s’appliquent pas.", de: "Die Codex-Zugangsdaten sind ausgewählt. Die Cookie-Einstellungen werden nicht verwendet.", pt: "As credenciais do Codex estão selecionadas. As configurações de cookies não se aplicam."),
        "Paste the Cookie header from a chatgpt.com request.": localized(zhHant: "貼上 chatgpt.com 請求中的 Cookie 標頭。", ja: "chatgpt.com へのリクエストから Cookie ヘッダーを貼り付けてください。", ko: "chatgpt.com 요청의 Cookie 헤더를 붙여넣으세요.", es: "Pega la cabecera Cookie de una solicitud a chatgpt.com.", fr: "Collez l’en-tête Cookie d’une requête adressée à chatgpt.com.", de: "Füge den Cookie-Header einer Anfrage an chatgpt.com ein.", pt: "Cole o cabeçalho Cookie de uma solicitação ao chatgpt.com."),
        "Automatically reads browser cookies; falls back to Codex credentials when unavailable.": localized(zhHant: "自動讀取瀏覽器 Cookie，無法取得時改用 Codex 憑證。", ja: "ブラウザーの Cookie を自動で読み取ります。取得できない場合は Codex の認証情報を使用します。", ko: "브라우저 쿠키를 자동으로 읽습니다. 사용할 수 없으면 Codex 인증 정보를 사용합니다.", es: "Lee las cookies del navegador automáticamente. Si no están disponibles, usa las credenciales de Codex.", fr: "Lit automatiquement les cookies du navigateur. S’ils sont indisponibles, utilise les identifiants Codex.", de: "Liest Browser-Cookies automatisch aus. Sind sie nicht verfügbar, werden die Codex-Zugangsdaten verwendet.", pt: "Lê os cookies do navegador automaticamente. Se estiverem indisponíveis, usa as credenciais do Codex."),
        "Browser cookies are disabled; usage uses Codex credentials.": localized(zhHant: "已停用瀏覽器 Cookie，改用 Codex 憑證讀取用量。", ja: "ブラウザーの Cookie は無効です。使用量の取得には Codex の認証情報を使用します。", ko: "브라우저 쿠키가 꺼져 있어 Codex 인증 정보로 사용량을 조회합니다.", es: "Las cookies del navegador están desactivadas. El uso se consulta con las credenciales de Codex.", fr: "Les cookies du navigateur sont désactivés. La consommation est relevée avec les identifiants Codex.", de: "Browser-Cookies sind deaktiviert. Die Nutzung wird mit den Codex-Zugangsdaten abgerufen.", pt: "Os cookies do navegador estão desativados. O uso é consultado com as credenciais do Codex."),
        "Paste the full Cookie header, for example Cookie: key=value; ...": localized(zhHant: "貼上完整的 Cookie 標頭，例如 Cookie: key=value; ...", ja: "Cookie ヘッダー全体を貼り付けてください。例：Cookie: key=value; ...", ko: "Cookie 헤더 전체를 붙여넣으세요. 예: Cookie: key=value; ...", es: "Pega la cabecera Cookie completa, por ejemplo Cookie: key=value; ...", fr: "Collez l’en-tête Cookie complet, par exemple Cookie: key=value; ...", de: "Füge den vollständigen Cookie-Header ein, z. B. Cookie: key=value; ...", pt: "Cole o cabeçalho Cookie completo, por exemplo Cookie: key=value; ..."),
        "Debug mode": localized(zhHant: "偵錯模式", ja: "デバッグモード", ko: "디버그 모드", es: "Modo de depuración", fr: "Mode de débogage", de: "Debugmodus", pt: "Modo de depuração"),
        "Normal agent lighting is paused.": localized(zhHant: "一般 Agent 燈效已暫停。", ja: "通常のエージェント表示を一時停止しています。", ko: "일반 에이전트 표시등이 일시 중지되었습니다.", es: "Las luces normales de los agentes están en pausa.", fr: "Les voyants habituels des agents sont en pause.", de: "Die normale Agentenanzeige ist pausiert.", pt: "As luzes normais dos agentes estão em pausa."),
        "Driven by light debug controls": localized(zhHant: "由燈號偵錯按鈕控制", ja: "ランプのデバッグ操作で制御中", ko: "표시등 디버그 버튼으로 제어 중", es: "Controlado por la prueba de luces", fr: "Piloté par les commandes de test des voyants", de: "Über den Leuchtentest gesteuert", pt: "Controlado pelos botões de teste das luzes"),
        "No Claude session data": localized(zhHant: "暫無 Claude 工作階段資料", ja: "Claude のセッションデータはありません", ko: "Claude 세션 데이터 없음", es: "Sin datos de sesiones de Claude", fr: "Aucune donnée de session Claude", de: "Keine Claude-Sitzungsdaten", pt: "Sem dados de sessões do Claude"),
        "Claude session usage API is not connected in this version.": localized(zhHant: "此版本尚未連接 Claude 工作階段用量 API。", ja: "このバージョンでは Claude のセッション使用量 API に接続していません。", ko: "이 버전에서는 Claude 세션 사용량 API가 아직 연결되지 않았습니다.", es: "Esta versión aún no se conecta a la API de uso de sesiones de Claude.", fr: "Cette version n’est pas encore reliée à l’API de consommation des sessions Claude.", de: "Diese Version ist noch nicht mit der API für die Claude-Sitzungsnutzung verbunden.", pt: "Esta versão ainda não se conecta à API de uso das sessões do Claude."),
        "No Codex login found": localized(zhHant: "找不到 Codex 登入資訊", ja: "Codex のログイン情報が見つかりません", ko: "Codex 로그인 정보를 찾을 수 없음", es: "No se encontró una sesión de Codex", fr: "Aucune connexion à Codex détectée", de: "Keine Codex-Anmeldung gefunden", pt: "Nenhum login do Codex encontrado"),
        "Refresh Codex account, session, and token usage": localized(zhHant: "更新 Codex 帳號、工作階段及 Token 用量", ja: "Codex のアカウント、セッション、トークン使用量を更新", ko: "Codex 계정, 세션 및 토큰 사용량 새로 고침", es: "Actualizar la cuenta, las sesiones y el uso de tokens de Codex", fr: "Actualiser le compte, les sessions et la consommation de jetons de Codex", de: "Codex-Konto, Sitzungen und Token-Nutzung aktualisieren", pt: "Atualizar a conta, as sessões e o uso de tokens do Codex"),
        "Switch saved Codex account": localized(zhHant: "切換已儲存的 Codex 帳號", ja: "保存済みの Codex アカウントを切り替え", ko: "저장된 Codex 계정 전환", es: "Cambiar de cuenta de Codex guardada", fr: "Changer de compte Codex enregistré", de: "Gespeichertes Codex-Konto wechseln", pt: "Trocar de conta salva do Codex"),
        "Remove saved account": localized(zhHant: "移除已儲存的帳號", ja: "保存済みアカウントを削除", ko: "저장된 계정 삭제", es: "Eliminar cuenta guardada", fr: "Retirer le compte enregistré", de: "Gespeichertes Konto entfernen", pt: "Remover conta salva"),
        "Enabled": localized(zhHant: "已啟用", ja: "有効", ko: "사용 중", es: "Activado", fr: "Activé", de: "Aktiviert", pt: "Ativado"),
        "Disabled": localized(zhHant: "已停用", ja: "無効", ko: "사용 안 함", es: "Desactivado", fr: "Désactivé", de: "Deaktiviert", pt: "Desativado"),
        "Unknown": localized(zhHant: "未知", ja: "不明", ko: "알 수 없음", es: "Desconocido", fr: "Inconnu", de: "Unbekannt", pt: "Desconhecido"),
        "Detecting": localized(zhHant: "偵測中", ja: "検出中", ko: "감지 중", es: "Detectando", fr: "Détection en cours", de: "Erkennung läuft", pt: "Detectando"),
        "Refreshing": localized(zhHant: "更新中", ja: "更新中", ko: "새로 고침 중", es: "Actualizando", fr: "Actualisation en cours", de: "Aktualisierung läuft", pt: "Atualizando"),
        "Refresh failed · Showing cached data": localized(zhHant: "更新失敗 · 顯示快取資料", ja: "更新に失敗 · キャッシュを表示中", ko: "새로 고침 실패 · 캐시된 데이터 표시 중", es: "Error al actualizar · Se muestran datos en caché", fr: "Échec de l’actualisation · Données en cache", de: "Aktualisierung fehlgeschlagen · Gespeicherte Daten", pt: "Falha ao atualizar · Exibindo dados em cache"),
        "Fetch failed": localized(zhHant: "取得失敗", ja: "取得に失敗", ko: "가져오기 실패", es: "Error al obtener datos", fr: "Échec de la récupération", de: "Abruf fehlgeschlagen", pt: "Falha ao obter dados"),
        "Cached data": localized(zhHant: "快取資料", ja: "キャッシュ済みデータ", ko: "캐시된 데이터", es: "Datos en caché", fr: "Données en cache", de: "Zwischengespeicherte Daten", pt: "Dados em cache"),
        "Up to date": localized(zhHant: "已是最新", ja: "最新", ko: "최신 상태", es: "Al día", fr: "À jour", de: "Aktuell", pt: "Atualizado"),
        "Codex Credentials": localized(zhHant: "Codex 憑證", ja: "Codex の認証情報", ko: "Codex 인증 정보", es: "Credenciales de Codex", fr: "Identifiants Codex", de: "Codex-Zugangsdaten", pt: "Credenciais do Codex"),
        "Local session observation (not merged with account quota)": localized(zhHant: "本機工作階段觀測值（未與帳號額度合併）", ja: "ローカルセッションの観測値（アカウントの利用枠とは別）", ko: "로컬 세션 관측값(계정 한도와 별도)", es: "Datos de la sesión local (sin combinar con la cuota de la cuenta)", fr: "Relevé de session locale (distinct du quota du compte)", de: "Lokale Sitzungsdaten (getrennt vom Kontingent des Kontos)", pt: "Dados da sessão local (separados da cota da conta)"),
        "Usage scope": localized(zhHant: "統計範圍", ja: "集計範囲", ko: "집계 범위", es: "Alcance del cálculo", fr: "Périmètre de calcul", de: "Erfasste Nutzung", pt: "Escopo do cálculo"),
        "Totals from local Codex session logs. Switching accounts does not change the scope.": localized(zhHant: "彙總本機 Codex 工作階段記錄。切換帳號不會改變統計範圍。", ja: "この端末の Codex セッションログを集計します。アカウントを切り替えても集計範囲は変わりません。", ko: "이 기기의 Codex 세션 로그를 합산합니다. 계정을 바꿔도 집계 범위는 달라지지 않습니다.", es: "Los totales proceden de los registros locales de sesiones de Codex. Cambiar de cuenta no modifica el alcance del cálculo.", fr: "Les totaux proviennent des journaux de sessions Codex de cet appareil. Changer de compte ne modifie pas le périmètre de calcul.", de: "Die Summen stammen aus den lokalen Codex-Sitzungsprotokollen. Ein Kontowechsel ändert den erfassten Umfang nicht.", pt: "Os totais vêm dos registros locais de sessões do Codex. Trocar de conta não altera o escopo do cálculo."),
        "No Claude token data": localized(zhHant: "暫無 Claude Token 資料", ja: "Claude のトークンデータはありません", ko: "Claude 토큰 데이터 없음", es: "Sin datos de tokens de Claude", fr: "Aucune donnée sur les jetons Claude", de: "Keine Claude-Token-Daten", pt: "Sem dados de tokens do Claude"),
        "Claude local token usage scanning is not connected in this version.": localized(zhHant: "此版本尚未支援掃描本機 Claude Token 用量。", ja: "このバージョンでは、ローカルの Claude トークン使用量のスキャンにまだ対応していません。", ko: "이 버전에서는 Claude의 로컬 토큰 사용량 스캔을 아직 지원하지 않습니다.", es: "Esta versión aún no permite analizar el uso local de tokens de Claude.", fr: "Cette version ne permet pas encore d’analyser la consommation locale de jetons Claude.", de: "Diese Version unterstützt die lokale Erfassung der Claude-Token-Nutzung noch nicht.", pt: "Esta versão ainda não permite analisar o uso local de tokens do Claude."),
        "No agent is working right now": localized(zhHant: "目前沒有正在執行的 Agent", ja: "現在作業中のエージェントはいません", ko: "현재 작업 중인 에이전트가 없습니다", es: "No hay agentes trabajando ahora", fr: "Aucun agent n’est en activité", de: "Derzeit ist kein Agent aktiv", pt: "Nenhum agente está em atividade"),
        "Idle agents do not light the status bar or floating signal.": localized(zhHant: "Agent 閒置時，狀態列和浮動燈號不會亮起。", ja: "エージェントが待機中のとき、ステータスバーとフローティングランプは点灯しません。", ko: "에이전트가 유휴 상태이면 상태 막대와 플로팅 표시등이 켜지지 않습니다.", es: "Los agentes inactivos no encienden la luz de la barra de estado ni la luz flotante.", fr: "Les agents inactifs n’allument ni le voyant de la barre d’état ni le voyant flottant.", de: "Inaktive Agenten lassen weder die Statusleiste noch die schwebende Leuchte aufleuchten.", pt: "Agentes ociosos não acendem a luz da barra de status nem a luz flutuante."),
        "Show the draggable, resizable floating signal on the desktop": localized(zhHant: "在桌面顯示可拖曳及調整大小的浮動燈號", ja: "ドラッグやサイズ変更ができるフローティングランプをデスクトップに表示", ko: "바탕 화면에 드래그와 크기 조절이 가능한 플로팅 표시등 표시", es: "Mostrar en el escritorio una luz flotante que se puede mover y redimensionar", fr: "Afficher sur le bureau un voyant flottant déplaçable et redimensionnable", de: "Verschiebbare und skalierbare Leuchte auf dem Schreibtisch anzeigen", pt: "Mostrar na mesa uma luz flutuante que pode ser arrastada e redimensionada"),
        "Status bar direction": localized(zhHant: "狀態列方向", ja: "ステータスバーの向き", ko: "상태 막대 방향", es: "Orientación de la barra de estado", fr: "Orientation de la barre d’état", de: "Ausrichtung der Statusleiste", pt: "Orientação da barra de status"),
        "Badges": localized(zhHant: "角標", ja: "バッジ", ko: "배지", es: "Insignias", fr: "Pastilles", de: "Abzeichen", pt: "Indicadores"),
        "Running count badge": localized(zhHant: "執行數量角標", ja: "実行数バッジ", ko: "실행 수 배지", es: "Indicador de agentes activos", fr: "Badge du nombre d’agents actifs", de: "Anzeige aktiver Agenten", pt: "Indicador de agentes ativos"),
        "Show the number of active agents and click to view active agents.": localized(zhHant: "顯示執行中的 Agent 數量，按一下即可查看這些 Agent。", ja: "作業中のエージェント数を表示します。クリックすると一覧を確認できます。", ko: "실행 중인 에이전트 수를 표시합니다. 클릭하면 목록을 볼 수 있습니다.", es: "Muestra el número de agentes activos. Haz clic para verlos.", fr: "Affiche le nombre d’agents actifs. Cliquez pour voir la liste.", de: "Zeigt die Anzahl aktiver Agenten an. Klicke darauf, um sie anzuzeigen.", pt: "Mostra o número de agentes ativos. Clique para ver a lista."),
        "Quota badge": localized(zhHant: "額度角標", ja: "利用枠バッジ", ko: "한도 배지", es: "Indicador de cuota", fr: "Badge de quota", de: "Kontingentanzeige", pt: "Indicador de cota"),
        "Show remaining agent quota; -- appears when the selected window is unavailable. Click to choose an available window.": localized(zhHant: "顯示 Agent 剩餘額度的百分比。所選週期暫無資料時顯示 --，按一下可選擇其他可用週期。", ja: "エージェントの利用枠の残りを割合で表示します。選択した期間のデータがない場合は -- と表示されます。クリックして利用可能な期間を選べます。", ko: "에이전트의 잔여 한도를 백분율로 표시합니다. 선택한 기간의 데이터가 없으면 -- 로 표시됩니다. 클릭해 다른 기간을 선택하세요.", es: "Muestra el porcentaje de cuota restante del agente. Si el periodo elegido no está disponible, aparece --. Haz clic para elegir otro periodo disponible.", fr: "Affiche le pourcentage de quota restant de l’agent. Si la période choisie est indisponible, -- s’affiche. Cliquez pour choisir une période disponible.", de: "Zeigt das verbleibende Kontingent des Agenten in Prozent. Ist der gewählte Zeitraum nicht verfügbar, erscheint --. Klicke darauf, um einen verfügbaren Zeitraum zu wählen.", pt: "Mostra a cota restante do agente em porcentagem. Se o período selecionado estiver indisponível, aparece --. Clique para escolher outro período disponível."),
        "Token badge": localized(zhHant: "Token 角標", ja: "トークンバッジ", ko: "토큰 배지", es: "Indicador de tokens", fr: "Badge de jetons", de: "Token-Anzeige", pt: "Indicador de tokens"),
        "Show today or last-30-days token usage, with automatic K/M/B units.": localized(zhHant: "顯示今日或近 30 天的 Token 用量，自動切換 K/M/B 單位。", ja: "今日または過去 30 日間のトークン使用量を表示し、単位を K/M/B に自動で切り替えます。", ko: "오늘 또는 최근 30일의 토큰 사용량을 표시하며 K/M/B 단위를 자동으로 전환합니다.", es: "Muestra el uso de tokens de hoy o de los últimos 30 días y ajusta automáticamente las unidades K/M/B.", fr: "Affiche la consommation de jetons du jour ou des 30 derniers jours, avec sélection automatique des unités K/M/B.", de: "Zeigt die Token-Nutzung von heute oder der letzten 30 Tage an und wählt automatisch die Einheit K/M/B.", pt: "Mostra o uso de tokens de hoje ou dos últimos 30 dias e ajusta automaticamente as unidades K/M/B."),
        "Sound alert": localized(zhHant: "聲音提醒", ja: "通知音", ko: "소리 알림", es: "Aviso sonoro", fr: "Alerte sonore", de: "Akustischer Hinweis", pt: "Alerta sonoro"),
        "Completion sound": localized(zhHant: "完成提示音", ja: "完了音", ko: "완료 알림음", es: "Sonido de finalización", fr: "Son de fin", de: "Abschlusston", pt: "Som de conclusão"),
        "Green flash sound": localized(zhHant: "綠燈閃爍音", ja: "緑の点滅音", ko: "초록불 점멸음", es: "Sonido del parpadeo verde", fr: "Son du clignotement vert", de: "Ton beim grünen Blinken", pt: "Som da luz verde piscando"),
        "Sound volume": localized(zhHant: "提示音量", ja: "音量", ko: "알림 음량", es: "Volumen del sonido", fr: "Volume sonore", de: "Lautstärke", pt: "Volume do som"),
        "Command Line Tool": localized(zhHant: "命令列工具", ja: "コマンドラインツール", ko: "명령줄 도구", es: "Herramienta de línea de comandos", fr: "Outil en ligne de commande", de: "Befehlszeilenwerkzeug", pt: "Ferramenta de linha de comando"),
        "Install CLI": localized(zhHant: "安裝 CLI", ja: "CLI をインストール", ko: "CLI 설치", es: "Instalar CLI", fr: "Installer la CLI", de: "CLI installieren", pt: "Instalar CLI"),
        "Installs the agent-signal-light command into /opt/homebrew/bin or /usr/local/bin.": localized(zhHant: "將 agent-signal-light 指令安裝到 /opt/homebrew/bin 或 /usr/local/bin。", ja: "agent-signal-light コマンドを /opt/homebrew/bin または /usr/local/bin にインストールします。", ko: "agent-signal-light 명령을 /opt/homebrew/bin 또는 /usr/local/bin 경로에 설치합니다.", es: "Instala el comando agent-signal-light en /opt/homebrew/bin o /usr/local/bin.", fr: "Installe la commande agent-signal-light dans /opt/homebrew/bin ou /usr/local/bin.", de: "Installiert den Befehl agent-signal-light in /opt/homebrew/bin oder /usr/local/bin.", pt: "Instala o comando agent-signal-light em /opt/homebrew/bin ou /usr/local/bin."),
        "Show debug settings": localized(zhHant: "顯示偵錯設定", ja: "デバッグ設定を表示", ko: "디버그 설정 표시", es: "Mostrar ajustes de depuración", fr: "Afficher les réglages de débogage", de: "Debug-Einstellungen anzeigen", pt: "Mostrar opções de depuração"),
        "Shows a Debug page in the settings sidebar.": localized(zhHant: "在設定側邊欄顯示「偵錯」頁面。", ja: "設定のサイドバーに「デバッグ」ページを表示します。", ko: "설정 사이드바에 디버그 페이지를 표시합니다.", es: "Muestra la página de depuración en la barra lateral de ajustes.", fr: "Affiche la page Débogage dans la barre latérale des réglages.", de: "Zeigt die Seite „Debugging“ in der Seitenleiste der Einstellungen an.", pt: "Mostra a página de depuração na barra lateral das configurações."),
        "Logs": localized(zhHant: "記錄檔", ja: "ログ", ko: "로그", es: "Registros", fr: "Journaux", de: "Protokolle", pt: "Registros"),
        "Enable file logging": localized(zhHant: "將記錄寫入檔案", ja: "ログをファイルに保存", ko: "로그를 파일에 저장", es: "Guardar registros en un archivo", fr: "Enregistrer les journaux dans un fichier", de: "Protokolle in Datei speichern", pt: "Salvar registros em arquivo"),
        "Verbosity": localized(zhHant: "詳細程度", ja: "ログレベル", ko: "로그 수준", es: "Nivel de registro", fr: "Niveau de détail", de: "Protokollstufe", pt: "Nível de registro"),
        "Open Log File": localized(zhHant: "開啟記錄檔", ja: "ログを開く", ko: "로그 열기", es: "Abrir registro", fr: "Ouvrir le journal", de: "Protokoll öffnen", pt: "Abrir registro"),
        "Copy": localized(zhHant: "複製", ja: "コピー", ko: "복사", es: "Copiar", fr: "Copier", de: "Kopieren", pt: "Copiar"),
        "Light Debug": localized(zhHant: "燈號偵錯", ja: "ランプのデバッグ", ko: "표시등 디버그", es: "Prueba de luces", fr: "Test des voyants", de: "Leuchtentest", pt: "Teste de luzes"),
        "Enable light debug": localized(zhHant: "啟用燈號偵錯", ja: "ランプのデバッグを有効にする", ko: "표시등 디버그 활성화", es: "Activar la prueba de luces", fr: "Activer le test des voyants", de: "Leuchtentest aktivieren", pt: "Ativar teste de luzes"),
        "Temporarily trigger the status bar and floating signal to inspect red, yellow, and green light effects.": localized(zhHant: "暫時觸發狀態列和浮動燈號，檢查紅、黃、綠三色燈效。", ja: "ステータスバーとフローティングランプを一時的に点灯し、赤・黄・緑の点灯効果を確認します。", ko: "상태 막대와 플로팅 표시등을 일시적으로 켜서 빨간색, 노란색, 초록색 효과를 확인합니다.", es: "Activa temporalmente las luces de la barra de estado y la luz flotante para probar los efectos en rojo, amarillo y verde.", fr: "Active temporairement les voyants de la barre d’état et le voyant flottant pour tester les effets rouge, jaune et vert.", de: "Aktiviert vorübergehend die Statusleiste und die schwebende Leuchte, um die Effekte in Rot, Gelb und Grün zu prüfen.", pt: "Aciona temporariamente as luzes da barra de status e a luz flutuante para testar os efeitos em vermelho, amarelo e verde."),
        "Floating Light": localized(zhHant: "浮動燈號", ja: "フローティングランプ", ko: "플로팅 표시등", es: "Luz flotante", fr: "Voyant flottant", de: "Schwebende Leuchte", pt: "Luz flutuante"),
        "Yellow fast": localized(zhHant: "黃燈快閃", ja: "黄・速く点滅", ko: "노란불 빠르게", es: "Amarillo rápido", fr: "Jaune rapide", de: "Gelb, schnell", pt: "Amarelo rápido"),
        "Red slow": localized(zhHant: "紅燈慢閃", ja: "赤・ゆっくり点滅", ko: "빨간불 느리게", es: "Rojo lento", fr: "Rouge lent", de: "Rot, langsam", pt: "Vermelho lento"),
        "Red fast": localized(zhHant: "紅燈快閃", ja: "赤・速く点滅", ko: "빨간불 빠르게", es: "Rojo rápido", fr: "Rouge rapide", de: "Rot, schnell", pt: "Vermelho rápido"),
        "Green pulse": localized(zhHant: "綠燈脈衝", ja: "緑・脈動", ko: "초록불 맥동", es: "Pulso verde", fr: "Pulsation verte", de: "Grün pulsierend", pt: "Pulso verde"),
        "Probe Logs": localized(zhHant: "偵測記錄", ja: "検出ログ", ko: "감지 로그", es: "Registros de detección", fr: "Journaux de détection", de: "Erkennungsprotokolle", pt: "Registros de detecção"),
        "Fetch Log": localized(zhHant: "取得記錄", ja: "ログを取得", ko: "로그 가져오기", es: "Obtener registro", fr: "Charger le journal", de: "Protokoll abrufen", pt: "Obter registro"),
        "Rerun Detection": localized(zhHant: "重新偵測", ja: "再検出", ko: "다시 감지", es: "Volver a detectar", fr: "Relancer la détection", de: "Erneut erkennen", pt: "Detectar novamente"),
        "No log yet. Fetch to load.": localized(zhHant: "尚無記錄。請點選「取得記錄」載入。", ja: "まだログはありません。「ログを取得」で読み込めます。", ko: "아직 로그가 없습니다. ‘로그 가져오기’를 누르세요.", es: "Aún no hay registros. Pulsa «Obtener registro» para cargarlos.", fr: "Aucun journal pour le moment. Cliquez sur « Charger le journal ».", de: "Noch kein Protokoll. Klicke zum Laden auf „Protokoll abrufen“.", pt: "Ainda não há registro. Clique em “Obter registro” para carregá-lo."),
        "Fetch Strategy Debug": localized(zhHant: "資料取得策略偵錯", ja: "取得方法のデバッグ", ko: "데이터 가져오기 전략 디버그", es: "Depurar estrategia de obtención", fr: "Débogage de la stratégie de récupération", de: "Abrufstrategie prüfen", pt: "Depurar estratégia de obtenção"),
        "Provider": localized(zhHant: "服務供應商", ja: "プロバイダー", ko: "제공업체", es: "Proveedor", fr: "Fournisseur", de: "Anbieter", pt: "Provedor"),
        "Current OpenAI Cookie settings and availability. Cookie values are hidden.": localized(zhHant: "顯示目前 OpenAI Cookie 設定及可用性。Cookie 的值已隱藏。", ja: "現在の OpenAI Cookie の設定と利用状況です。Cookie の値は表示されません。", ko: "현재 OpenAI 쿠키 설정과 사용 가능 여부를 표시합니다. 쿠키 값은 숨겨집니다.", es: "Ajustes y disponibilidad de las cookies de OpenAI. Los valores de las cookies están ocultos.", fr: "Réglages actuels et disponibilité des cookies OpenAI. Les valeurs des cookies sont masquées.", de: "Aktuelle Einstellungen und Verfügbarkeit der OpenAI-Cookies. Cookie-Werte sind ausgeblendet.", pt: "Configurações atuais e disponibilidade dos cookies da OpenAI. Os valores dos cookies ficam ocultos."),
        "Caches": localized(zhHant: "快取", ja: "キャッシュ", ko: "캐시", es: "Cachés", fr: "Caches", de: "Zwischenspeicher", pt: "Caches"),
        "Clear cached cost scan results or browser cookie cache.": localized(zhHant: "清除快取的費用掃描結果或瀏覽器的 Cookie 快取。", ja: "費用のスキャン結果のキャッシュ、またはブラウザーの Cookie キャッシュを消去します。", ko: "저장된 비용 스캔 결과나 브라우저의 쿠키 캐시를 지웁니다.", es: "Borra los resultados del análisis de costes guardados en caché o la caché de cookies del navegador.", fr: "Efface les résultats en cache de l’analyse des coûts ou le cache des cookies du navigateur.", de: "Löscht die zwischengespeicherten Ergebnisse der Kostenanalyse oder den Cookie-Cache des Browsers.", pt: "Limpa os resultados da análise de custos em cache ou o cache de cookies do navegador."),
        "Clear Usage Cache": localized(zhHant: "清除費用快取", ja: "費用キャッシュを消去", ko: "비용 캐시 지우기", es: "Borrar caché de costes", fr: "Vider le cache des coûts", de: "Kosten-Cache leeren", pt: "Limpar cache de custos"),
        "Clear Cookie Cache": localized(zhHant: "清除 Cookie 快取", ja: "Cookie キャッシュを消去", ko: "쿠키 캐시 지우기", es: "Borrar caché de cookies", fr: "Vider le cache des cookies", de: "Cookie-Cache leeren", pt: "Limpar cache de cookies"),
        "Needs review effect": localized(zhHant: "待確認燈效", ja: "要確認時の点灯効果", ko: "검토 필요 효과", es: "Efecto de revisión pendiente", fr: "Effet de vérification requise", de: "Effekt bei Prüfbedarf", pt: "Efeito de revisão pendente"),
        "Permission effect": localized(zhHant: "授權請求燈效", ja: "権限要求時の点灯効果", ko: "권한 요청 효과", es: "Efecto de solicitud de permiso", fr: "Effet de demande d’autorisation", de: "Effekt bei Berechtigungsanfrage", pt: "Efeito de pedido de permissão"),
        "Blocked effect": localized(zhHant: "阻塞燈效", ja: "ブロック時の点灯効果", ko: "차단 시 효과", es: "Efecto de bloqueo", fr: "Effet de blocage", de: "Effekt bei Blockierung", pt: "Efeito de bloqueio"),
        "Exporting diagnostics…": localized(zhHant: "正在匯出診斷資料…", ja: "診断情報を書き出し中…", ko: "진단 정보 내보내는 중…", es: "Exportando diagnósticos…", fr: "Export des diagnostics en cours…", de: "Diagnosedaten werden exportiert…", pt: "Exportando diagnósticos…"),
        "Updating hooks…": localized(zhHant: "正在更新 Hook…", ja: "Hook を更新中…", ko: "Hook 업데이트 중…", es: "Actualizando Hooks…", fr: "Mise à jour des Hooks…", de: "Hooks werden aktualisiert…", pt: "Atualizando Hooks…"),
        "Show release info file": localized(zhHant: "顯示版本資訊檔", ja: "リリース情報ファイルを表示", ko: "릴리스 정보 파일 보기", es: "Mostrar archivo de la versión", fr: "Afficher le fichier d’informations sur la version", de: "Datei mit Versionsinformationen anzeigen", pt: "Mostrar arquivo de informações da versão"),
        "Choose Folder…": localized(zhHant: "選擇資料夾…", ja: "フォルダを選択…", ko: "폴더 선택…", es: "Elegir carpeta…", fr: "Choisir un dossier…", de: "Ordner wählen…", pt: "Escolher pasta…"),
        "Use Default": localized(zhHant: "使用預設目錄", ja: "既定に戻す", ko: "기본 폴더 사용", es: "Usar la predeterminada", fr: "Dossier par défaut", de: "Standardordner", pt: "Usar padrão"),
        "Check Connection": localized(zhHant: "檢查連線", ja: "接続を確認", ko: "연결 확인", es: "Probar conexión", fr: "Tester la connexion", de: "Verbindung prüfen", pt: "Testar conexão"),
        "Claude Code Desktop, CLI, and IDE; ordinary chat shows app activity": localized(zhHant: "支援 Claude Code Desktop、CLI 和 IDE。一般聊天顯示應用程式活動。", ja: "Claude Code Desktop、CLI、IDE に対応。通常のチャットではアプリの動作状況を表示します。", ko: "Claude Code Desktop, CLI 및 IDE를 지원합니다. 일반 채팅은 앱 활동을 표시합니다.", es: "Compatible con Claude Code Desktop, CLI e IDE. El chat normal muestra la actividad de la aplicación.", fr: "Compatible avec Claude Code Desktop, la CLI et les IDE. Le chat classique affiche l’activité de l’application.", de: "Unterstützt Claude Code Desktop, CLI und IDE. Im normalen Chat wird die App-Aktivität angezeigt.", pt: "Compatível com Claude Code Desktop, CLI e IDE. O chat comum mostra a atividade do aplicativo."),
        "Connect thinking, working, permission, and completion states": localized(zhHant: "顯示思考中、工作中、等待授權和已完成狀態", ja: "思考中、作業中、許可待ち、完了の状態を表示", ko: "생각 중, 작업 중, 권한 승인 대기, 완료 상태 표시", es: "Mostrar los estados de razonamiento, trabajo, espera de permiso y finalización", fr: "Afficher les états de réflexion, de travail, d’attente d’autorisation et de fin de tâche", de: "Status für Denkphase, Arbeit, ausstehende Freigabe und Abschluss anzeigen", pt: "Mostrar os estados de raciocínio, trabalho, espera por permissão e conclusão"),
        "Claude Desktop Response Status (Optional)": localized(zhHant: "Claude 桌面版回覆狀態（選用）", ja: "Claude デスクトップ版の応答状況（任意）", ko: "Claude 데스크톱 응답 상태(선택 사항)", es: "Estado de respuesta de Claude Desktop (opcional)", fr: "État de la réponse de Claude Desktop (facultatif)", de: "Antwortstatus von Claude Desktop (optional)", pt: "Status de resposta do Claude Desktop (opcional)"),
        "Read-only checks of response controls in Claude windows; no chat content is saved and background completion is not inferred.": localized(zhHant: "僅以唯讀方式檢查 Claude 視窗中的回覆按鈕。不儲存聊天內容，也不推斷背景工作是否完成。", ja: "Claude のウインドウで応答用ボタンの状態を読み取るだけです。チャットの内容は保存せず、バックグラウンド作業の完了も推測しません。", ko: "Claude 창의 응답 버튼 상태만 읽습니다. 대화 내용을 저장하거나 백그라운드 작업의 완료 여부를 추측하지 않습니다.", es: "Solo se consulta el estado de los controles de respuesta de las ventanas de Claude. No se guardan los chats ni se deduce si han terminado las tareas en segundo plano.", fr: "Seul l’état des commandes de réponse des fenêtres de Claude est lu. Les conversations ne sont pas enregistrées et la fin des tâches en arrière-plan n’est pas déduite.", de: "Liest nur den Status der Antwortschaltflächen in Claude-Fenstern. Chatinhalte werden nicht gespeichert. Ob Hintergrundaufgaben abgeschlossen sind, wird nicht abgeleitet.", pt: "Somente o estado dos controles de resposta nas janelas do Claude é lido. O conteúdo das conversas não é salvo e não se presume que tarefas em segundo plano tenham terminado."),
        "Read Claude desktop response status": localized(zhHant: "讀取 Claude 桌面版回覆狀態", ja: "Claude デスクトップ版の応答状況を読み取る", ko: "Claude 데스크톱 응답 상태 읽기", es: "Leer el estado de respuesta de Claude Desktop", fr: "Lire l’état de la réponse de Claude Desktop", de: "Antwortstatus von Claude Desktop auslesen", pt: "Ler o status de resposta do Claude Desktop"),
        "Accessibility…": localized(zhHant: "輔助使用設定…", ja: "アクセシビリティ設定…", ko: "접근성 설정…", es: "Configuración de accesibilidad…", fr: "Paramètres d’accessibilité…", de: "Einstellungen für Barrierefreiheit…", pt: "Configurações de acessibilidade…"),
        "Preview": localized(zhHant: "試聽", ja: "試聴", ko: "미리 듣기", es: "Escuchar", fr: "Écouter", de: "Probehören", pt: "Ouvir prévia"),
        "Details unavailable": localized(zhHant: "暫無明細", ja: "詳細を表示できません", ko: "세부 정보를 볼 수 없음", es: "Detalles no disponibles", fr: "Détails indisponibles", de: "Details nicht verfügbar", pt: "Detalhes indisponíveis"),
        "Expires %1": localized(zhHant: "到期日 %1", ja: "有効期限 %1", ko: "만료일 %1", es: "Vence el %1", fr: "Expire le %1", de: "Läuft am %1 ab", pt: "Expira em %1"),
        "%1 · 7 days": localized(zhHant: "%1 · 7 天", ja: "%1 · 7 日間", ko: "%1 · 7일", es: "%1 · 7 días", fr: "%1 · 7 jours", de: "%1 · 7 Tage", pt: "%1 · 7 dias"),
    ]

    // macOS-only messages, including templates with runtime values.
    private static let macMessages: [String: [AppLanguage: String]] = [
        "Saved %1.": [.zhHant: "已儲存 %1。", .japanese: "%1 を保存しました。", .korean: "%1 저장 완료.", .spanish: "Se ha guardado %1.", .french: "%1 a été enregistré.", .german: "%1 wurde gespeichert.", .portuguese: "%1 foi salvo."],
        "Added and switched to %1.": [.zhHant: "已新增並切換至 %1。", .japanese: "%1 を追加し、そのアカウントに切り替えました。", .korean: "%1 계정을 추가하고 해당 계정으로 전환했습니다.", .spanish: "Se ha añadido %1 y se ha cambiado a esa cuenta.", .french: "Le compte %1 a été ajouté et activé.", .german: "Das Konto %1 wurde hinzugefügt und aktiviert.", .portuguese: "A conta %1 foi adicionada e ativada."],
        "Switched to %1.": [.zhHant: "已切換至 %1。", .japanese: "%1 に切り替えました。", .korean: "%1 계정으로 전환했습니다.", .spanish: "Se ha cambiado a %1.", .french: "Compte actif : %1.", .german: "Zu %1 gewechselt.", .portuguese: "Conta ativa alterada para %1."],
        "%1 sessions have unfinished or conflicting records. History shows confirmed usage only. Live counters are retained.": [.zhHant: "有 %1 個工作階段的記錄尚未寫完或有衝突。歷史用量只列入已確認的記錄，即時計數仍會保留。", .japanese: "%1 件のセッションに未完了または競合する記録があります。履歴には確認済みの使用量のみを表示し、リアルタイムの集計値は保持します。", .korean: "세션 %1개에 미완성 기록이나 충돌이 있습니다. 기록에는 확인된 사용량만 표시하며 실시간 집계는 유지합니다.", .spanish: "Hay registros incompletos o en conflicto en %1 sesiones. El historial solo muestra el uso confirmado. Se conservan los contadores en tiempo real.", .french: "Des enregistrements sont incomplets ou en conflit dans %1 sessions. L’historique affiche uniquement la consommation confirmée. Les compteurs en temps réel sont conservés.", .german: "In %1 Sitzungen sind Einträge unvollständig oder widersprüchlich. Der Verlauf zeigt nur bestätigte Nutzung. Die Live-Zähler bleiben erhalten.", .portuguese: "Há registros incompletos ou conflitantes em %1 sessões. O histórico mostra apenas o uso confirmado. Os contadores em tempo real são mantidos."],
        "Could not clear OpenAI Cookie: %1": [.zhHant: "無法清除 OpenAI Cookie：%1", .japanese: "OpenAI Cookie を削除できませんでした：%1", .korean: "OpenAI 쿠키를 삭제할 수 없습니다. %1", .spanish: "No se pudo borrar la cookie de OpenAI: %1", .french: "Impossible de supprimer le cookie OpenAI : %1", .german: "OpenAI-Cookie konnte nicht gelöscht werden: %1", .portuguese: "Não foi possível apagar o cookie da OpenAI: %1"],
        "Could not save OpenAI Cookie: %1": [.zhHant: "無法儲存 OpenAI Cookie：%1", .japanese: "OpenAI Cookie を保存できませんでした：%1", .korean: "OpenAI 쿠키를 저장할 수 없습니다. %1", .spanish: "No se pudo guardar la cookie de OpenAI: %1", .french: "Impossible d’enregistrer le cookie OpenAI : %1", .german: "OpenAI-Cookie konnte nicht gespeichert werden: %1", .portuguese: "Não foi possível salvar o cookie da OpenAI: %1"],
        "Installed: %1": [.zhHant: "已安裝：%1", .japanese: "インストール済み：%1", .korean: "설치됨: %1", .spanish: "Instalado: %1", .french: "Installé : %1", .german: "Installiert: %1", .portuguese: "Instalado: %1"],
        "Install failed: %1": [.zhHant: "安裝失敗：%1", .japanese: "インストールに失敗しました：%1", .korean: "설치 실패: %1", .spanish: "Error al instalar: %1", .french: "Échec de l’installation : %1", .german: "Installation fehlgeschlagen: %1", .portuguese: "Falha na instalação: %1"],
        "Version %1 is available. Current version: %2.": [.zhHant: "有新版本 %1 可用，目前版本為 %2。", .japanese: "バージョン %1 が利用できます。現在のバージョンは %2 です。", .korean: "버전 %1을 사용할 수 있습니다. 현재 버전은 %2입니다.", .spanish: "La versión %1 está disponible. Versión actual: %2.", .french: "La version %1 est disponible. Version actuelle : %2.", .german: "Version %1 ist verfügbar. Aktuelle Version: %2.", .portuguese: "A versão %1 está disponível. Versão atual: %2."],
        "Automatic check complete: current version %1, you are up to date.": [.zhHant: "自動檢查完成，版本 %1 已是最新版本。", .japanese: "自動確認が完了しました。現在の %1 が最新バージョンです。", .korean: "자동 확인 완료. 현재 버전 %1이 최신 버전입니다.", .spanish: "Comprobación automática completada. La versión %1 es la más reciente.", .french: "Vérification automatique terminée. La version %1 est à jour.", .german: "Automatische Suche abgeschlossen. Version %1 ist aktuell.", .portuguese: "Verificação automática concluída. A versão %1 é a mais recente."],
        "Automatic update check failed: %1": [.zhHant: "自動檢查更新失敗：%1", .japanese: "アップデートの自動確認に失敗しました：%1", .korean: "자동 업데이트 확인 실패: %1", .spanish: "Error al buscar actualizaciones automáticamente: %1", .french: "Échec de la recherche automatique de mises à jour : %1", .german: "Automatische Update-Suche fehlgeschlagen: %1", .portuguese: "Falha na verificação automática de atualizações: %1"],
        "Version %1 is available": [.zhHant: "有新版本 %1 可用", .japanese: "バージョン %1 が利用できます", .korean: "버전 %1 사용 가능", .spanish: "Versión %1 disponible", .french: "Version %1 disponible", .german: "Version %1 verfügbar", .portuguese: "Versão %1 disponível"],
        "Current version %1. You are up to date.": [.zhHant: "目前版本為 %1，已是最新版本。", .japanese: "現在のバージョンは %1 です。最新版です。", .korean: "현재 버전은 %1입니다. 최신 버전입니다.", .spanish: "Versión actual: %1. Ya tienes la última versión.", .french: "Version actuelle : %1. Vous êtes à jour.", .german: "Aktuelle Version: %1. Sie sind auf dem neuesten Stand.", .portuguese: "Versão atual: %1. Você já tem a mais recente."],
        "Update check failed: %1": [.zhHant: "檢查更新失敗：%1", .japanese: "アップデートの確認に失敗しました：%1", .korean: "업데이트 확인 실패: %1", .spanish: "Error al buscar actualizaciones: %1", .french: "Échec de la recherche de mises à jour : %1", .german: "Update-Suche fehlgeschlagen: %1", .portuguese: "Falha ao verificar atualizações: %1"],
        "Current version %1 is already the latest version.": [.zhHant: "目前的 %1 已是最新版本。", .japanese: "現在のバージョン %1 はすでに最新です。", .korean: "현재 버전 %1이 이미 최신 버전입니다.", .spanish: "La versión actual %1 ya es la más reciente.", .french: "La version actuelle %1 est déjà la plus récente.", .german: "Die installierte Version %1 ist bereits aktuell.", .portuguese: "A versão atual %1 já é a mais recente."],
        "Codex usage request failed with HTTP status %1.": [.zhHant: "Codex 用量請求失敗（HTTP %1）。", .japanese: "Codex の使用量の取得に失敗しました（HTTP %1）。", .korean: "Codex 사용량 요청 실패(HTTP %1).", .spanish: "Error al consultar el uso de Codex (HTTP %1).", .french: "Échec de la demande de consommation Codex (HTTP %1).", .german: "Abruf der Codex-Nutzung fehlgeschlagen (HTTP %1).", .portuguese: "Falha ao consultar o uso do Codex (HTTP %1)."],
        "Usage was fetched, but local state could not be updated: %1": [.zhHant: "已取得用量，但無法更新本機狀態：%1", .japanese: "使用量を取得しましたが、ローカルの状態を更新できませんでした：%1", .korean: "사용량을 가져왔지만 로컬 상태를 업데이트하지 못했습니다. %1", .spanish: "Se obtuvo el uso, pero no se pudo actualizar el estado local: %1", .french: "Consommation récupérée, mais la mise à jour de l’état local a échoué : %1", .german: "Nutzung abgerufen. Lokaler Status konnte nicht aktualisiert werden: %1", .portuguese: "Os dados de uso foram obtidos, mas não foi possível atualizar o estado local: %1"],
        "The light shows %1 while your selection is idle. Usage stays with the selected provider.": [.zhHant: "所選 Agent 閒置時，狀態燈暫時顯示 %1。用量仍以所選平台為準。", .japanese: "選択中のエージェントが待機中の間、ランプは %1 の状態を表示します。使用量は選択中のプロバイダーのままです。", .korean: "선택한 에이전트가 대기 중이면 신호등에 %1 상태가 표시됩니다. 사용량은 선택한 제공자 기준으로 유지됩니다.", .spanish: "Mientras el agente elegido está inactivo, la luz muestra el estado de %1. El uso sigue siendo el del proveedor seleccionado.", .french: "Quand l’agent choisi est inactif, le voyant affiche l’état de %1. La consommation reste celle du fournisseur sélectionné.", .german: "Solange der gewählte Agent inaktiv ist, zeigt die Ampel den Status von %1. Die Nutzung bezieht sich weiter auf den gewählten Anbieter.", .portuguese: "Enquanto o agente escolhido está ocioso, o sinal mostra o estado de %1. O uso continua sendo o do provedor selecionado."],
        "Could not clear the previously saved quota: %1": [.zhHant: "無法清除先前儲存的額度：%1", .japanese: "保存済みの利用枠情報を削除できませんでした：%1", .korean: "이전에 저장한 한도 정보를 지울 수 없습니다. %1", .spanish: "No se pudo borrar la cuota guardada anteriormente: %1", .french: "Impossible d’effacer le quota enregistré précédemment : %1", .german: "Das zuvor gespeicherte Kontingent konnte nicht gelöscht werden: %1", .portuguese: "Não foi possível apagar a cota salva anteriormente: %1"],
        "%1.app was not found.": [.zhHant: "找不到 %1.app。", .japanese: "%1.app が見つかりません。", .korean: "%1.app을 찾을 수 없습니다.", .spanish: "No se encontró %1.app.", .french: "%1.app est introuvable.", .german: "%1.app wurde nicht gefunden.", .portuguese: "Não foi possível encontrar %1.app."],
        "cost %1": [.zhHant: "費用 %1", .japanese: "費用 %1", .korean: "비용 %1", .spanish: "Coste %1", .french: "Coût %1", .german: "Kosten %1", .portuguese: "Custo %1"],
        "%1 slow": [.zhHant: "%1慢閃", .japanese: "%1・ゆっくり点滅", .korean: "%1 느리게 깜박임", .spanish: "%1 intermitente lento", .french: "%1 à clignotement lent", .german: "%1 langsam blinkend", .portuguese: "%1 piscando devagar"],
        "%1 steady": [.zhHant: "%1恆亮", .japanese: "%1の点灯", .korean: "%1 계속 켜짐", .spanish: "%1 fijo", .french: "%1 fixe", .german: "%1 durchgehend", .portuguese: "%1 fixo"],
        "%1 fast": [.zhHant: "%1快閃", .japanese: "%1・速く点滅", .korean: "%1 빠르게 깜박임", .spanish: "%1 intermitente rápido", .french: "%1 à clignotement rapide", .german: "%1 schnell blinkend", .portuguese: "%1 piscando rápido"],
        "%1 breathe": [.zhHant: "%1呼吸", .japanese: "%1のゆるやかな明滅", .korean: "%1 서서히 깜박임", .spanish: "%1 pulsante", .french: "%1 pulsé", .german: "%1 pulsierend", .portuguese: "%1 pulsante"],
        "%1 selected": [.zhHant: "已選 %1 個", .japanese: "%1 件を選択中", .korean: "%1개 선택됨", .spanish: "Selección · %1", .french: "Sélection · %1", .german: "%1 ausgewählt", .portuguese: "Seleção · %1"],
        "Show all %1 accounts": [.zhHant: "顯示全部 %1 個帳號", .japanese: "全 %1 件のアカウントを表示", .korean: "계정 %1개 모두 보기", .spanish: "Mostrar las %1 cuentas", .french: "Afficher les %1 comptes", .german: "Alle %1 Konten anzeigen", .portuguese: "Mostrar todas as %1 contas"],
        "Organization %1": [.zhHant: "組織 %1", .japanese: "組織 %1", .korean: "조직 %1", .spanish: "Organización %1", .french: "Organisation %1", .german: "Organisation %1", .portuguese: "Organização %1"],
        "Checked %1/%2 files": [.zhHant: "已檢查 %1/%2 個檔案", .japanese: "%1/%2 ファイルを確認済み", .korean: "파일 %1/%2개 확인 완료", .spanish: "Archivos revisados: %1/%2", .french: "Fichiers vérifiés : %1/%2", .german: "%1/%2 Dateien geprüft", .portuguese: "Arquivos verificados: %1/%2"],
        "%1 requests have incomplete usage; totals include confirmed records only.": [.zhHant: "有 %1 筆請求的用量不完整，總計僅包含已確認的記錄。", .japanese: "%1 件のリクエストで使用量が不完全です。合計には確認済みの記録のみを含めています。", .korean: "요청 %1건의 사용량이 불완전합니다. 확인된 기록만 합산했습니다.", .spanish: "Hay %1 solicitudes con datos de uso incompletos. El total solo incluye registros confirmados.", .french: "Données de consommation incomplètes pour %1 requêtes. Seuls les enregistrements confirmés sont comptabilisés.", .german: "Bei %1 Anfragen sind die Nutzungsdaten unvollständig. Nur bestätigte Einträge zählen zur Summe.", .portuguese: "Há %1 solicitações com dados de uso incompletos. O total inclui apenas registros confirmados."],
        "Incomplete usage: %1 requests": [.zhHant: "用量不完整：%1 筆請求", .japanese: "使用量が不完全なリクエスト：%1 件", .korean: "사용량이 불완전한 요청 %1건", .spanish: "Uso incompleto: %1 solicitudes", .french: "Consommation incomplète : %1 requêtes", .german: "Unvollständige Nutzung: %1 Anfragen", .portuguese: "Uso incompleto: %1 solicitações"],
        "%1 used": [.zhHant: "已用 %1", .japanese: "%1 使用済み", .korean: "%1 사용", .spanish: "%1 usado", .french: "%1 utilisé", .german: "%1 verbraucht", .portuguese: "%1 usado"],
        "Writes logs to %1 for debugging.": [.zhHant: "將記錄寫入 %1 以便偵錯。", .japanese: "デバッグ用のログを %1 に書き込みます。", .korean: "디버깅용 로그를 %1 경로에 저장합니다.", .spanish: "Guarda los registros en %1 para facilitar la depuración.", .french: "Enregistre les journaux dans %1 pour le débogage.", .german: "Speichert die Protokolle zur Fehlersuche in %1.", .portuguese: "Salva os registros em %1 para depuração."],
        "%1 more quota windows in Usage settings.": [.zhHant: "另有 %1 個額度時段，詳見用量設定。", .japanese: "使用量の設定に、ほかの利用枠の期間が %1 件あります。", .korean: "사용량 설정에서 나머지 한도 기간 %1개를 확인하세요.", .spanish: "Hay %1 periodos de cuota más en los ajustes de uso.", .french: "%1 autres périodes de quota dans les paramètres de consommation.", .german: "%1 weitere Kontingentzeiträume in den Nutzungseinstellungen.", .portuguese: "Mais %1 períodos de cota nas configurações de uso."],
        "%1 quota is unavailable. Click to view available quota.": [.zhHant: "目前無法取得 %1 額度。按一下查看可用額度。", .japanese: "%1 の利用枠を取得できません。クリックして利用可能な枠を確認してください。", .korean: "%1 한도 정보를 가져올 수 없습니다. 클릭하여 사용 가능한 한도를 확인하세요.", .spanish: "Cuota de %1 no disponible. Haz clic para ver la cuota disponible.", .french: "Quota de %1 indisponible. Cliquez pour voir le quota disponible.", .german: "Kontingent für %1 nicht verfügbar. Klicken Sie hier, um das verfügbare Kontingent anzuzeigen.", .portuguese: "Cota de %1 indisponível. Clique para ver a cota disponível."],
        "%1 quota remaining %2 · %3": [.zhHant: "%1 剩餘額度 %2 · %3", .japanese: "%1 の残り利用枠 %2 · %3", .korean: "%1 남은 한도 %2 · %3", .spanish: "Cuota restante de %1: %2 · %3", .french: "Quota restant pour %1 : %2 · %3", .german: "Restkontingent für %1: %2 · %3", .portuguese: "Cota restante de %1: %2 · %3"],
        "%1 · Device token usage %2 · %3": [.zhHant: "%1 · 本機 Token 用量 %2 · %3", .japanese: "%1 · このデバイスのトークン使用量 %2 · %3", .korean: "%1 · 이 기기의 토큰 사용량 %2 · %3", .spanish: "%1 · Uso de tokens en este dispositivo: %2 · %3", .french: "%1 · Consommation de tokens sur cet appareil : %2 · %3", .german: "%1 · Token-Nutzung auf diesem Gerät: %2 · %3", .portuguese: "%1 · Uso de tokens neste dispositivo: %2 · %3"],
        "Show %1 signal lights": [.zhHant: "顯示 %1 的狀態燈", .japanese: "%1 のシグナルを表示", .korean: "%1 신호등 표시", .spanish: "Mostrar los semáforos de %1", .french: "Afficher les voyants de %1", .german: "Ampeln für %1 anzeigen", .portuguese: "Mostrar os sinais de %1"],
        "Info": [.zhHant: "資訊", .japanese: "情報", .korean: "정보", .spanish: "Información", .french: "Informations", .german: "Information", .portuguese: "Informação"],
        "Verbose": [.zhHant: "詳細", .japanese: "詳細", .korean: "상세", .spanish: "Detallado", .french: "Détaillé", .german: "Ausführlich", .portuguese: "Detalhado"],
        "%1 detected": [.zhHant: "已偵測到 %1", .japanese: "%1 を検出", .korean: "%1 감지됨", .spanish: "Se detectó %1", .french: "%1 détecté", .german: "%1 erkannt", .portuguese: "%1 detectado"],
        "%1 running": [.zhHant: "%1 執行中", .japanese: "%1 起動中", .korean: "%1 실행 중", .spanish: "%1 en ejecución", .french: "%1 en cours d’exécution", .german: "%1 läuft", .portuguese: "%1 em execução"],
        "This build does not include a Sparkle feed URL and public key. Automatic checks are available in release packages.": [.zhHant: "此版本未設定 Sparkle 更新來源和公開金鑰。正式發行版本可自動檢查更新。", .japanese: "このビルドには Sparkle のフィード URL と公開鍵がありません。リリース版では更新の自動確認が可能です。", .korean: "이 빌드에는 Sparkle 피드 URL과 공개 키가 없습니다. 정식 배포판에서 자동 업데이트 확인을 사용할 수 있습니다.", .spanish: "Esta compilación no incluye la URL del canal ni la clave pública de Sparkle. La versión publicada permite buscar actualizaciones automáticamente.", .french: "Cette version ne contient ni l’URL du flux Sparkle ni sa clé publique. Les versions publiées permettent la vérification automatique des mises à jour.", .german: "Die Feed-URL und der öffentliche Schlüssel für Sparkle fehlen in diesem Build. Offizielle Versionen können automatisch nach Updates suchen.", .portuguese: "Esta compilação não inclui o URL do feed nem a chave pública do Sparkle. A versão publicada pode verificar atualizações automaticamente."],
        "Current account": [.zhHant: "目前帳號", .japanese: "現在のアカウント", .korean: "현재 계정", .spanish: "Cuenta actual", .french: "Compte actuel", .german: "Aktuelles Konto", .portuguese: "Conta atual"],
        "Available": [.zhHant: "可切換", .japanese: "切り替え可能", .korean: "전환 가능", .spanish: "Disponible", .french: "Disponible", .german: "Verfügbar", .portuguese: "Disponível"],
        "API key account; no subscription quota": [.zhHant: "API 金鑰帳號，無訂閱額度", .japanese: "API キーのアカウントです。契約の利用枠はありません", .korean: "API 키 계정, 구독 한도 없음", .spanish: "Cuenta con clave de API, sin cuota de suscripción", .french: "Compte avec clé API, sans quota d’abonnement", .german: "Konto mit API-Schlüssel, kein Abo-Kontingent", .portuguese: "Conta com chave de API, sem cota de assinatura"],
        "Quota unavailable; switching available": [.zhHant: "額度暫無法取得，仍可切換", .japanese: "利用枠を取得できませんが、切り替えは可能です", .korean: "한도는 확인할 수 없지만 전환은 가능합니다", .spanish: "Cuota no disponible. Puedes cambiar a esta cuenta.", .french: "Quota indisponible. Vous pouvez choisir ce compte.", .german: "Kontingent nicht verfügbar. Kontowechsel möglich.", .portuguese: "Cota indisponível. É possível trocar para esta conta."],
        "Credential owner mismatch; switch again": [.zhHant: "憑證所屬帳號不符，請重新切換", .japanese: "認証情報が別のアカウントのものです。切り替え直してください", .korean: "인증 정보의 계정이 다릅니다. 다시 전환하세요.", .spanish: "Las credenciales son de otra cuenta. Vuelve a cambiar de cuenta.", .french: "Les identifiants appartiennent à un autre compte. Changez à nouveau de compte.", .german: "Die Zugangsdaten gehören zu einem anderen Konto. Wechsle erneut.", .portuguese: "As credenciais pertencem a outra conta. Troque de conta novamente."],
        "Login expired; restore it in cswap": [.zhHant: "登入已過期，請在 cswap 恢復登入", .japanese: "ログインの有効期限が切れました。cswap で復元してください", .korean: "로그인이 만료되었습니다. cswap에서 복구하세요.", .spanish: "Sesión caducada. Restáurala en cswap.", .french: "Session expirée. Rétablissez-la dans cswap.", .german: "Anmeldung abgelaufen. Stelle sie in cswap wieder her.", .portuguese: "Sessão expirada. Restaure-a no cswap."],
        "Sign in again in cswap": [.zhHant: "請在 cswap 重新登入", .japanese: "cswap で再度ログインしてください", .korean: "cswap에서 다시 로그인하세요.", .spanish: "Vuelve a iniciar sesión en cswap.", .french: "Reconnectez-vous dans cswap.", .german: "Melde dich in cswap erneut an.", .portuguese: "Faça login novamente no cswap."],
        "Keychain unavailable": [.zhHant: "無法讀取鑰匙圈", .japanese: "キーチェーンを利用できません", .korean: "키체인에 접근할 수 없음", .spanish: "Llavero no disponible", .french: "Trousseau indisponible", .german: "Schlüsselbund nicht verfügbar", .portuguese: "Chaves indisponíveis"],
        "No saved login for this account": [.zhHant: "此帳號沒有儲存的登入資訊", .japanese: "このアカウントのログイン情報は保存されていません", .korean: "이 계정에 저장된 로그인 정보가 없습니다", .spanish: "No hay un inicio de sesión guardado para esta cuenta", .french: "Aucun identifiant enregistré pour ce compte", .german: "Keine gespeicherte Anmeldung für dieses Konto", .portuguese: "Nenhum login salvo para esta conta"],
        "Unknown account status; switching unavailable": [.zhHant: "帳號狀態不明，目前無法切換", .japanese: "状態が不明なため、このアカウントに切り替えられません", .korean: "계정 상태를 알 수 없어 전환할 수 없습니다", .spanish: "Estado de cuenta desconocido. No puedes cambiar a esta cuenta.", .french: "État du compte inconnu. Impossible de choisir ce compte.", .german: "Kontostatus unbekannt. Wechsel nicht möglich.", .portuguese: "Estado da conta desconhecido. Não é possível trocar para esta conta."],
        "Sign in to Claude Code, then retry.": [.zhHant: "請先登入 Claude Code 再試一次。", .japanese: "Claude Code にログインしてから、もう一度お試しください。", .korean: "Claude Code에 로그인한 후 다시 시도하세요.", .spanish: "Inicia sesión en Claude Code y vuelve a intentarlo.", .french: "Connectez-vous à Claude Code, puis réessayez.", .german: "Melde dich bei Claude Code an und versuche es erneut.", .portuguese: "Faça login no Claude Code e tente novamente."],
        "Protected Claude credentials cannot be read silently; choose CLI instead.": [.zhHant: "無法在背景讀取受保護的 Claude 憑證，可改用 CLI。", .japanese: "保護された Claude の認証情報は許可なしに読み取れません。代わりに CLI を選んでください。", .korean: "보호된 Claude 인증 정보는 사용자 확인 없이 읽을 수 없습니다. 대신 CLI를 선택하세요.", .spanish: "No se pueden leer las credenciales protegidas de Claude sin pedir permiso. Elige la CLI.", .french: "La lecture des identifiants protégés de Claude exige une autorisation. Choisissez la CLI à la place.", .german: "Geschützte Claude-Zugangsdaten lassen sich nicht ohne Rückfrage lesen. Wähle stattdessen die CLI.", .portuguese: "Não é possível ler as credenciais protegidas do Claude sem pedir permissão. Escolha a CLI."],
        "Claude returned incomplete data.": [.zhHant: "Claude 傳回的資料不完整。", .japanese: "Claude から取得したデータが不完全です。", .korean: "Claude가 반환한 데이터가 불완전합니다.", .spanish: "Claude ha devuelto datos incompletos.", .french: "Claude a renvoyé des données incomplètes.", .german: "Claude hat unvollständige Daten zurückgegeben.", .portuguese: "O Claude retornou dados incompletos."],
        "Select the installed executable.": [.zhHant: "請選擇已安裝的執行檔。", .japanese: "インストール済みの実行ファイルを選んでください。", .korean: "설치된 실행 파일을 선택하세요.", .spanish: "Selecciona el archivo ejecutable instalado.", .french: "Sélectionnez l’exécutable installé.", .german: "Wähle die installierte ausführbare Datei aus.", .portuguese: "Selecione o arquivo executável instalado."],
        "Check sign-in status in Terminal.": [.zhHant: "請在「終端機」檢查登入狀態。", .japanese: "ターミナルでログイン状態を確認してください。", .korean: "터미널에서 로그인 상태를 확인하세요.", .spanish: "Comprueba el estado de la sesión en Terminal.", .french: "Vérifiez l’état de la connexion dans Terminal.", .german: "Prüfe den Anmeldestatus im Terminal.", .portuguese: "Verifique o status do login no Terminal."],
        "Timed out; previous results retained.": [.zhHant: "操作逾時，已保留上次結果。", .japanese: "タイムアウトしました。前回の結果を保持しています。", .korean: "시간이 초과되어 이전 결과를 유지했습니다.", .spanish: "Se agotó el tiempo de espera. Se conservan los resultados anteriores.", .french: "Délai dépassé. Les résultats précédents sont conservés.", .german: "Zeitüberschreitung. Die bisherigen Ergebnisse bleiben erhalten.", .portuguese: "O tempo de espera se esgotou. Os resultados anteriores foram mantidos."],
        "Command output exceeded the limit.": [.zhHant: "命令輸出超過上限。", .japanese: "コマンドの出力が上限を超えました。", .korean: "명령 출력이 한도를 초과했습니다.", .spanish: "La salida del comando superó el límite.", .french: "La sortie de la commande dépasse la limite.", .german: "Die Befehlsausgabe überschreitet das Limit.", .portuguese: "A saída do comando excedeu o limite."],
        "Claude is rate limited; retrying later.": [.zhHant: "Claude 暫時限制請求頻率，稍後會再試。", .japanese: "Claude のリクエスト制限に達しました。後でもう一度試します。", .korean: "Claude 요청 횟수 제한에 도달했습니다. 잠시 후 다시 시도합니다.", .spanish: "Se alcanzó el límite de solicitudes de Claude. Se volverá a intentar más tarde.", .french: "Limite de requêtes Claude atteinte. Nouvelle tentative ultérieure.", .german: "Das Anfragelimit von Claude ist erreicht. Ein neuer Versuch folgt später.", .portuguese: "O limite de solicitações do Claude foi atingido. Haverá uma nova tentativa mais tarde."],
        "Please retry later.": [.zhHant: "請稍後再試。", .japanese: "しばらくしてからもう一度お試しください。", .korean: "잠시 후 다시 시도하세요.", .spanish: "Vuelve a intentarlo más tarde.", .french: "Réessayez plus tard.", .german: "Versuche es später erneut.", .portuguese: "Tente novamente mais tarde."],
        "Sign in to Claude on the web and read the session again.": [.zhHant: "請登入 Claude 網頁版，再重新讀取工作階段。", .japanese: "ウェブ版 Claude にログインし、セッションを読み込み直してください。", .korean: "웹에서 Claude에 로그인한 후 세션을 다시 읽어오세요.", .spanish: "Inicia sesión en Claude en la web y vuelve a leer la sesión.", .french: "Connectez-vous à Claude sur le Web, puis relisez la session.", .german: "Melde dich bei Claude im Web an und lies die Sitzung erneut ein.", .portuguese: "Faça login no Claude na web e leia a sessão novamente."],
        "Web access requires a network challenge; use the Claude Code source.": [.zhHant: "網頁存取需要網路驗證，請改用 Claude Code 來源。", .japanese: "ウェブへのアクセスには追加の認証が必要です。取得元に Claude Code を選んでください。", .korean: "웹 접근에 추가 네트워크 확인이 필요합니다. 데이터 출처로 Claude Code를 사용하세요.", .spanish: "El acceso web requiere una verificación de red. Usa Claude Code como fuente.", .french: "L’accès Web nécessite une vérification réseau. Utilisez Claude Code comme source.", .german: "Der Webzugriff erfordert eine Netzwerkprüfung. Wähle Claude Code als Quelle.", .portuguese: "O acesso à web exige uma verificação de rede. Use o Claude Code como fonte."],
        "Select the organization for this web account.": [.zhHant: "請選擇此網頁帳號所屬的組織。", .japanese: "このウェブアカウントの組織を選んでください。", .korean: "이 웹 계정의 조직을 선택하세요.", .spanish: "Selecciona la organización de esta cuenta web.", .french: "Sélectionnez l’organisation de ce compte Web.", .german: "Wähle die Organisation für dieses Webkonto aus.", .portuguese: "Selecione a organização desta conta da web."],
        "Click Refresh to read the CLI; background probes are off.": [.zhHant: "背景偵測已關閉，請按「更新」讀取 CLI。", .japanese: "バックグラウンドでの確認はオフです。「更新」をクリックして CLI から読み取ってください。", .korean: "백그라운드 확인이 꺼져 있습니다. 새로 고침을 클릭해 CLI에서 읽어오세요.", .spanish: "La detección en segundo plano está desactivada. Pulsa Actualizar para consultar la CLI.", .french: "La détection en arrière-plan est désactivée. Cliquez sur Actualiser pour interroger la CLI.", .german: "Die Hintergrundprüfung ist deaktiviert. Klicke auf „Aktualisieren“, um die CLI abzufragen.", .portuguese: "A verificação em segundo plano está desativada. Clique em Atualizar para consultar a CLI."],
        "Account changed; refresh again.": [.zhHant: "帳號已變更，請重新整理。", .japanese: "アカウントが変更されました。もう一度更新してください。", .korean: "계정이 변경되었습니다. 다시 새로 고침하세요.", .spanish: "La cuenta ha cambiado. Vuelve a actualizar.", .french: "Le compte a changé. Actualisez à nouveau.", .german: "Das Konto wurde gewechselt. Aktualisiere erneut.", .portuguese: "A conta mudou. Atualize novamente."],
        "Enable access for the selected source first.": [.zhHant: "請先允許讀取所選來源。", .japanese: "先に選択した取得元へのアクセスを許可してください。", .korean: "먼저 선택한 출처에 대한 접근을 허용하세요.", .spanish: "Primero permite el acceso a la fuente seleccionada.", .french: "Autorisez d’abord l’accès à la source choisie.", .german: "Erlaube zuerst den Zugriff auf die gewählte Quelle.", .portuguese: "Primeiro, permita o acesso à fonte selecionada."],
        "Some records are unfinished or too large. Showing confirmed usage while other sessions keep updating.": [.zhHant: "部分記錄尚未寫入完成或過大。僅顯示已確認的用量，其他工作階段會繼續更新。", .japanese: "書き込み中または大きすぎる記録があります。確認済みの使用量のみを表示し、ほかのセッションの更新は続けます。", .korean: "일부 기록이 작성 중이거나 너무 큽니다. 확인된 사용량만 표시하며 다른 세션은 계속 업데이트합니다.", .spanish: "Algunos registros están incompletos o son demasiado grandes. Se muestra solo el uso confirmado y las demás sesiones siguen actualizándose.", .french: "Certains enregistrements sont incomplets ou trop volumineux. Seule la consommation confirmée est affichée. Les autres sessions continuent de s’actualiser.", .german: "Einige Einträge sind unvollständig oder zu groß. Angezeigt wird nur die bestätigte Nutzung. Andere Sitzungen werden weiter aktualisiert.", .portuguese: "Alguns registros estão incompletos ou são grandes demais. Apenas o uso confirmado é exibido e as outras sessões continuam sendo atualizadas."],
        "Local history unavailable; previous results retained.": [.zhHant: "暫時無法讀取本機記錄，已保留上次結果。", .japanese: "ローカル履歴を読み取れません。前回の結果を保持しています。", .korean: "로컬 기록을 읽을 수 없어 이전 결과를 유지했습니다.", .spanish: "El historial local no está disponible. Se conservan los resultados anteriores.", .french: "Historique local indisponible. Les résultats précédents sont conservés.", .german: "Der lokale Verlauf ist nicht verfügbar. Die bisherigen Ergebnisse bleiben erhalten.", .portuguese: "Histórico local indisponível. Os resultados anteriores foram mantidos."],
        "Syncing latest local history; previous results retained. Retrying on the next refresh.": [.zhHant: "正在同步最新的本機記錄。保留上次結果，下次更新時再試。", .japanese: "最新のローカル履歴を同期中です。前回の結果を保持し、次の更新時に再試行します。", .korean: "최신 로컬 기록을 동기화하고 있습니다. 이전 결과를 유지하고 다음 새로 고침 때 다시 시도합니다.", .spanish: "Sincronizando el historial local. Se conservan los resultados anteriores y se volverá a intentar en la próxima actualización.", .french: "Synchronisation de l’historique local. Les résultats précédents sont conservés. Nouvel essai à la prochaine actualisation.", .german: "Der lokale Verlauf wird synchronisiert. Die bisherigen Ergebnisse bleiben erhalten. Neuer Versuch bei der nächsten Aktualisierung.", .portuguese: "Sincronizando o histórico local. Os resultados anteriores serão mantidos até a próxima tentativa de atualização."],
        "Account switch is still running. Wait for it to finish before changing accounts.": [.zhHant: "帳號切換仍在進行。請等候切換完成後再變更帳號。", .japanese: "アカウントを切り替え中です。完了してから別のアカウントに切り替えてください。", .korean: "계정 전환 중입니다. 완료될 때까지 기다린 후 다시 변경하세요.", .spanish: "El cambio de cuenta sigue en curso. Espera a que termine antes de volver a cambiar de cuenta.", .french: "Changement de compte en cours. Attendez la fin de l’opération avant de changer à nouveau de compte.", .german: "Der Kontowechsel läuft noch. Warte, bis er abgeschlossen ist, bevor du erneut wechselst.", .portuguese: "A troca de conta ainda está em andamento. Aguarde a conclusão antes de trocar novamente."],
        "Claude Code was not found. Install it yourself (%1) or choose the installed executable in Details, then try again.": [.zhHant: "找不到 Claude Code。請自行安裝（%1），或在詳細資料中選擇已安裝的執行檔後再試。", .japanese: "Claude Code が見つかりません。ご自身でインストールするか（%1）、「詳細」でインストール済みの実行ファイルを選び、もう一度お試しください。", .korean: "Claude Code를 찾을 수 없습니다. 직접 설치하거나(%1) 세부 정보에서 설치된 실행 파일을 선택하고 다시 시도하세요.", .spanish: "No se encontró Claude Code. Instálalo manualmente (%1) o selecciona el ejecutable instalado en Detalles y vuelve a intentarlo.", .french: "Claude Code est introuvable. Installez-le vous-même (%1) ou sélectionnez l’exécutable installé dans Détails, puis réessayez.", .german: "Claude Code wurde nicht gefunden. Installiere es selbst (%1) oder wähle unter „Details“ die installierte ausführbare Datei aus und versuche es erneut.", .portuguese: "Claude Code não encontrado. Instale-o manualmente (%1) ou selecione o executável instalado em Detalhes e tente novamente."],
        "Login cancelled.": [.zhHant: "已取消登入。", .japanese: "ログインをキャンセルしました。", .korean: "로그인이 취소되었습니다.", .spanish: "Inicio de sesión cancelado.", .french: "Connexion annulée.", .german: "Anmeldung abgebrochen.", .portuguese: "Login cancelado."],
        "Opening browser sign-in through Claude Code. Account and usage refresh automatically after authorization.": [.zhHant: "正在透過 Claude Code 開啟瀏覽器登入頁面。授權後將自動更新帳號與用量。", .japanese: "Claude Code からブラウザーのログイン画面を開いています。認証後にアカウントと使用量が自動で更新されます。", .korean: "Claude Code를 통해 브라우저 로그인 화면을 여는 중입니다. 승인 후 계정과 사용량이 자동으로 갱신됩니다.", .spanish: "Claude Code está abriendo el inicio de sesión en el navegador. La cuenta y el uso se actualizarán automáticamente tras la autorización.", .french: "Claude Code ouvre la page de connexion dans le navigateur. Le compte et la consommation s’actualiseront automatiquement après autorisation.", .german: "Claude Code öffnet die Anmeldung im Browser. Nach der Autorisierung werden Konto und Nutzung automatisch aktualisiert.", .portuguese: "O Claude Code está abrindo o login no navegador. Após a autorização, a conta e o uso serão atualizados automaticamente."],
        "Signed in. Reading account and usage.": [.zhHant: "已登入。正在讀取帳號與用量。", .japanese: "ログインしました。アカウントと使用量を読み込み中です。", .korean: "로그인했습니다. 계정과 사용량을 불러오는 중입니다.", .spanish: "Sesión iniciada. Obteniendo la cuenta y el uso.", .french: "Connexion réussie. Chargement du compte et de la consommation.", .german: "Angemeldet. Konto und Nutzung werden abgerufen.", .portuguese: "Login concluído. Carregando a conta e o uso."],
        "Sign-in timed out. Please try again.": [.zhHant: "登入逾時，請再試一次。", .japanese: "ログインがタイムアウトしました。もう一度お試しください。", .korean: "로그인 시간이 초과되었습니다. 다시 시도하세요.", .spanish: "Se agotó el tiempo de inicio de sesión. Vuelve a intentarlo.", .french: "Délai de connexion dépassé. Réessayez.", .german: "Zeitüberschreitung bei der Anmeldung. Versuche es erneut.", .portuguese: "O tempo de login se esgotou. Tente novamente."],
        "Sign-in did not complete. Retry, or run claude auth login --claudeai in Terminal to diagnose.": [.zhHant: "登入未完成。請重試，或在「終端機」執行 claude auth login --claudeai 檢查原因。", .japanese: "ログインが完了しませんでした。再試行するか、ターミナルで claude auth login --claudeai を実行して原因を確認してください。", .korean: "로그인이 완료되지 않았습니다. 다시 시도하거나 터미널에서 claude auth login --claudeai 명령으로 원인을 확인하세요.", .spanish: "No se completó el inicio de sesión. Vuelve a intentarlo o ejecuta claude auth login --claudeai en Terminal para diagnosticar el problema.", .french: "La connexion n’a pas abouti. Réessayez ou lancez claude auth login --claudeai dans Terminal pour identifier le problème.", .german: "Die Anmeldung wurde nicht abgeschlossen. Versuche es erneut oder führe zur Diagnose im Terminal claude auth login --claudeai aus.", .portuguese: "O login não foi concluído. Tente novamente ou execute claude auth login --claudeai no Terminal para diagnosticar o problema."],
        "Operation failed; please retry.": [.zhHant: "操作失敗，請重試。", .japanese: "操作に失敗しました。もう一度お試しください。", .korean: "작업에 실패했습니다. 다시 시도하세요.", .spanish: "La operación falló. Vuelve a intentarlo.", .french: "Échec de l’opération. Réessayez.", .german: "Vorgang fehlgeschlagen. Versuche es erneut.", .portuguese: "Falha na operação. Tente novamente."],
    ]

    private static let signalNames: [String: [AppLanguage: String]] = [
        "Idle": uiText["Idle"] ?? [:],
        "Thinking": uiText["Thinking"] ?? [:],
        "Working": uiText["Working"] ?? [:],
        "Step Done": uiText["Step Done"] ?? [:],
        "Subagent Started": localized(zhHant: "子 Agent 開始", ja: "サブ Agent 開始", ko: "하위 Agent 시작", es: "Subagente iniciado", fr: "Sous-agent démarré", de: "Subagent gestartet", pt: "Subagente iniciado"),
        "Subagent Done": localized(zhHant: "子 Agent 完成", ja: "サブ Agent 完了", ko: "하위 Agent 완료", es: "Subagente listo", fr: "Sous-agent terminé", de: "Subagent fertig", pt: "Subagente concluído"),
        "Needs Review": uiText["Needs Review"] ?? [:],
        "Notification": localized(zhHant: "通知", ja: "通知", ko: "알림", es: "Notificación", fr: "Notification", de: "Benachrichtigung", pt: "Notificação"),
        "Done": uiText["Done"] ?? [:],
        "Permission Required": localized(zhHant: "請求授權", ja: "権限が必要", ko: "권한 필요", es: "Permiso requerido", fr: "Autorisation requise", de: "Berechtigung erforderlich", pt: "Permissão necessária"),
        "Waiting for Permission": uiText["Waiting for Permission"] ?? [:],
        "Blocked": uiText["Blocked"] ?? [:],
        "Failed": localized(zhHant: "失敗", ja: "失敗", ko: "실패", es: "Fallido", fr: "Échec", de: "Fehlgeschlagen", pt: "Falhou"),
        "Error": localized(zhHant: "錯誤", ja: "エラー", ko: "오류", es: "Error", fr: "Erreur", de: "Fehler", pt: "Erro"),
        "Exception": localized(zhHant: "例外", ja: "例外", ko: "예외", es: "Excepción", fr: "Exception", de: "Ausnahme", pt: "Exceção"),
        "Context Blocked": localized(zhHant: "上下文阻塞", ja: "コンテキストで停止", ko: "컨텍스트 차단", es: "Contexto bloqueado", fr: "Contexte bloqué", de: "Kontext blockiert", pt: "Contexto bloqueado"),
        "Stale": localized(zhHant: "狀態不可信", ja: "状態が古い", ko: "상태 오래됨", es: "Desactualizado", fr: "Obsolète", de: "Veraltet", pt: "Desatualizado"),
        "Session Started": localized(zhHant: "會話開始", ja: "セッション開始", ko: "세션 시작", es: "Sesión iniciada", fr: "Session démarrée", de: "Sitzung gestartet", pt: "Sessão iniciada"),
        "Session Ended": localized(zhHant: "會話結束", ja: "セッション終了", ko: "세션 종료", es: "Sesión terminada", fr: "Session terminée", de: "Sitzung beendet", pt: "Sessão encerrada"),
        "Turn Ended": localized(zhHant: "回合結束", ja: "ターン終了", ko: "턴 종료", es: "Turno terminado", fr: "Tour terminé", de: "Runde beendet", pt: "Turno encerrado"),
        "Off": uiText["Off"] ?? [:],
        "Paused": uiText["Paused"] ?? [:]
    ]

    private static let signalSummaries: [String: [AppLanguage: String]] = [
        "Agent is idle.": localized(zhHant: "Agent 空閒。", ja: "Agent は待機中です。", ko: "Agent가 유휴 상태입니다.", es: "El Agent está inactivo.", fr: "L'agent est inactif.", de: "Der Agent ist im Leerlauf.", pt: "O Agent está ocioso."),
        "Agent has received the task and is thinking.": localized(zhHant: "Agent 已收到任務，正在思考。", ja: "Agent はタスクを受け取り考えています。", ko: "Agent가 작업을 받고 생각 중입니다.", es: "El Agent recibió la tarea y está pensando.", fr: "L'agent a reçu la tâche et réfléchit.", de: "Der Agent hat die Aufgabe erhalten und denkt.", pt: "O Agent recebeu a tarefa e está pensando."),
        "Agent is reading files, running tools, or testing.": localized(zhHant: "Agent 正在讀寫檔案、執行工具或測試。", ja: "Agent はファイル確認、ツール実行、またはテスト中です。", ko: "Agent가 파일을 읽거나 도구를 실행하거나 테스트 중입니다.", es: "El Agent lee archivos, ejecuta herramientas o prueba.", fr: "L’agent lit des fichiers, lance des outils ou effectue des tests.", de: "Der Agent liest Dateien, führt Tools aus oder testet.", pt: "O Agent lê arquivos, executa ferramentas ou testa."),
        "A step finished; the workflow may continue.": localized(zhHant: "一個步驟已完成，工作流可能繼續。", ja: "ステップが完了し、作業は続く可能性があります。", ko: "단계가 끝났고 워크플로가 계속될 수 있습니다.", es: "Un paso terminó; el flujo puede continuar.", fr: "Une étape est terminée. Le processus peut continuer.", de: "Ein Schritt ist fertig; der Ablauf kann weitergehen.", pt: "Uma etapa terminou; o fluxo pode continuar."),
        "A tool call finished; the workflow may continue.": localized(zhHant: "一次工具呼叫完成，工作流可能繼續。", ja: "ツール呼び出しが完了し、作業は続く可能性があります。", ko: "도구 호출이 끝났고 워크플로가 계속될 수 있습니다.", es: "Una herramienta terminó; el flujo puede continuar.", fr: "Un appel d’outil est terminé. Le processus peut continuer.", de: "Ein Tool-Aufruf ist abgeschlossen. Der Ablauf kann weitergehen.", pt: "Uma ferramenta terminou; o fluxo pode continuar."),
        "A subagent is running.": localized(zhHant: "子 Agent 正在執行。", ja: "サブ Agent が実行中です。", ko: "하위 Agent가 실행 중입니다.", es: "Un subagente está en ejecución.", fr: "Un sous-agent est en cours.", de: "Ein Subagent läuft.", pt: "Um subagente está em execução."),
        "A subagent finished; the main workflow may continue.": localized(zhHant: "子 Agent 已完成，主工作流可能繼續。", ja: "サブ Agent が完了し、メイン作業は続く可能性があります。", ko: "하위 Agent가 완료되었고 주 흐름은 계속될 수 있습니다.", es: "Un subagente terminó. El flujo principal puede continuar.", fr: "Un sous-agent a terminé. Le processus principal peut continuer.", de: "Ein Subagent ist fertig; der Hauptablauf kann weitergehen.", pt: "Um subagente terminou. O fluxo principal pode continuar."),
        "Agent needs you to review or continue.": localized(zhHant: "Agent 需要你查看或繼續。", ja: "Agent は確認または続行を必要としています。", ko: "Agent가 검토 또는 계속 진행을 필요로 합니다.", es: "El Agent necesita que revises o continúes.", fr: "L’agent vous demande de vérifier ou de poursuivre.", de: "Der Agent bittet um Prüfung oder Fortsetzung.", pt: "O Agent precisa que você revise ou continue."),
        "Agent sent a notification that needs review.": localized(zhHant: "Agent 發出了需要查看的通知。", ja: "Agent が確認必要な通知を送信しました。", ko: "Agent가 검토가 필요한 알림을 보냈습니다.", es: "El Agent envió una notificación para revisar.", fr: "L'agent a envoyé une notification à vérifier.", de: "Der Agent hat eine zu prüfende Benachrichtigung gesendet.", pt: "O Agent enviou uma notificação para revisar."),
        "Task is complete.": localized(zhHant: "任務完成。", ja: "タスクは完了しました。", ko: "작업이 완료되었습니다.", es: "La tarea está completa.", fr: "La tâche est terminée.", de: "Die Aufgabe ist abgeschlossen.", pt: "A tarefa foi concluída."),
        "Agent is requesting permission or approval.": localized(zhHant: "Agent 正在請求權限或批准。", ja: "Agent は権限または承認を要求しています。", ko: "Agent가 권한 또는 승인을 요청 중입니다.", es: "El Agent solicita permiso o aprobación.", fr: "L'agent demande une autorisation.", de: "Der Agent fordert Berechtigung oder Zustimmung an.", pt: "O Agent pede permissão ou aprovação."),
        "Agent is waiting for user authorization.": localized(zhHant: "Agent 正在等待使用者授權。", ja: "Agent はユーザー承認を待っています。", ko: "Agent가 사용자 승인을 기다립니다.", es: "El Agent espera autorización del usuario.", fr: "L’agent attend votre autorisation.", de: "Der Agent wartet auf Benutzerfreigabe.", pt: "O Agent aguarda autorização do usuário."),
        "Agent hit a failure, blocker, or cannot continue.": localized(zhHant: "Agent 遇到失敗、阻塞或無法繼續。", ja: "Agent は失敗またはブロックで続行できません。", ko: "Agent가 실패, 차단 또는 진행 불가 상태입니다.", es: "El Agent encontró un fallo o bloqueo.", fr: "L’agent a rencontré un échec ou un blocage.", de: "Der Agent ist auf Fehler oder Blocker gestoßen.", pt: "O Agent encontrou falha ou bloqueio."),
        "Agent or tool reported a failure.": localized(zhHant: "Agent 或工具回報失敗。", ja: "Agent またはツールが失敗を報告しました。", ko: "Agent 또는 도구가 실패를 보고했습니다.", es: "El Agent o una herramienta informó un fallo.", fr: "L'agent ou un outil a signalé un échec.", de: "Agent oder Tool meldete einen Fehler.", pt: "O Agent ou ferramenta relatou falha."),
        "Agent or tool reported an error.": localized(zhHant: "Agent 或工具回報錯誤。", ja: "Agent またはツールがエラーを報告しました。", ko: "Agent 또는 도구가 오류를 보고했습니다.", es: "El Agent o una herramienta informó un error.", fr: "L'agent ou un outil a signalé une erreur.", de: "Agent oder Tool meldete einen Fehler.", pt: "O Agent ou ferramenta relatou erro."),
        "Agent or tool reported an exception.": localized(zhHant: "Agent 或工具回報例外。", ja: "Agent またはツールが例外を報告しました。", ko: "Agent 또는 도구가 예외를 보고했습니다.", es: "El Agent o una herramienta informó una excepción.", fr: "L'agent ou un outil a signalé une exception.", de: "Agent oder Tool meldete eine Ausnahme.", pt: "O Agent ou ferramenta relatou exceção."),
        "Agent cannot continue because of context or token limits.": localized(zhHant: "Agent 因上下文或 token 限制無法繼續。", ja: "Agent はコンテキストまたは token 制限で続行できません。", ko: "Agent가 컨텍스트 또는 token 제한으로 계속할 수 없습니다.", es: "El Agent no puede continuar por límites de contexto o tokens.", fr: "L’agent ne peut pas continuer à cause des limites de contexte ou de jetons.", de: "Der Agent kann wegen Kontext- oder Tokenlimits nicht fortfahren.", pt: "O Agent não pode continuar por limites de contexto ou tokens."),
        "The status file is stale, corrupt, or unreliable.": localized(zhHant: "狀態檔案過期、損壞，或目前狀態不可信。", ja: "状態ファイルが古い、壊れている、または信頼できません。", ko: "상태 파일이 오래되었거나 손상되었거나 신뢰할 수 없습니다.", es: "El archivo de estado está viejo, dañado o no es fiable.", fr: "Le fichier d'état est ancien, corrompu ou peu fiable.", de: "Die Statusdatei ist veraltet, beschädigt oder unzuverlässig.", pt: "O arquivo de status está antigo, corrompido ou não é confiável."),
        "Monitoring is paused.": localized(zhHant: "監控已暫停。", ja: "監視は一時停止中です。", ko: "모니터링이 일시 중지되었습니다.", es: "La supervisión está pausada.", fr: "La surveillance est en pause.", de: "Die Überwachung ist pausiert.", pt: "O monitoramento está pausado.")
    ]

    private static func englishSignalName(_ signal: AgentSignal) -> String {
        switch signal {
        case .idle:
            return "Idle"
        case .thinking:
            return "Thinking"
        case .working:
            return "Working"
        case .toolDone:
            return "Step Done"
        case .subagentStart:
            return "Subagent Started"
        case .subagentStop:
            return "Subagent Done"
        case .attention:
            return "Needs Review"
        case .notification:
            return "Notification"
        case .done:
            return "Done"
        case .permission:
            return "Permission Required"
        case .permissionRequest:
            return "Waiting for Permission"
        case .blocked:
            return "Blocked"
        case .failure:
            return "Failed"
        case .error:
            return "Error"
        case .exception:
            return "Exception"
        case .maxTokens:
            return "Context Blocked"
        case .stale:
            return "Stale"
        case .sessionStart:
            return "Session Started"
        case .sessionEnd:
            return "Session Ended"
        case .turnEnd:
            return "Turn Ended"
        case .off:
            return "Off"
        case .pause, .paused:
            return "Paused"
        }
    }

    private static func englishSignalSummary(_ signal: AgentSignal) -> String {
        switch signal {
        case .idle, .sessionStart, .sessionEnd, .turnEnd:
            return "Agent is idle."
        case .thinking:
            return "Agent has received the task and is thinking."
        case .working:
            return "Agent is reading files, running tools, or testing."
        case .toolDone:
            return "A step finished; the workflow may continue."
        case .subagentStart:
            return "A subagent is running."
        case .subagentStop:
            return "A subagent finished; the main workflow may continue."
        case .attention:
            return "Agent needs you to review or continue."
        case .notification:
            return "Agent sent a notification that needs review."
        case .done:
            return "Task is complete."
        case .permission:
            return "Agent is requesting permission or approval."
        case .permissionRequest:
            return "Agent is waiting for user authorization."
        case .blocked:
            return "Agent hit a failure, blocker, or cannot continue."
        case .failure:
            return "Agent or tool reported a failure."
        case .error:
            return "Agent or tool reported an error."
        case .exception:
            return "Agent or tool reported an exception."
        case .maxTokens:
            return "Agent cannot continue because of context or token limits."
        case .stale:
            return "The status file is stale, corrupt, or unreliable."
        case .off, .pause, .paused:
            return "Monitoring is paused."
        }
    }
}
