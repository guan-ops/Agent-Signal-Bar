import Foundation
import AgentSignalLightCore

/// Mirrors CodexBar's CodexConsumerProjection fallback: a binding exhausted lane,
/// or no rate windows, plus a positive verified balance. Reset credits are unrelated.
enum CodexCreditsDisplay {
    static func displayedRemaining(_ credits: CodexCreditStatus, now: Date) -> Double? {
        guard credits.remaining.isFinite, credits.remaining >= 0,
              !QuotaWindowPresentation.hasReset(credits.resetsAt, at: now) else { return nil }
        return credits.remaining
    }

    static func isFresh(_ credits: CodexCreditStatus, fetchState: CodexUsageFetchState?, now: Date) -> Bool {
        displayedRemaining(credits, now: now) != nil
            && fetchState?.isStale == false && fetchState?.errorMessage == nil
            && (-60..<300).contains(now.timeIntervalSince(credits.updatedAt))
    }

    static func usesCredits(quota: AgentQuotaStatus?, credits: CodexCreditStatus?,
                            fetchState: CodexUsageFetchState?, now: Date = Date()) -> Bool {
        guard let credits, credits.remaining > 0, isFresh(credits, fetchState: fetchState, now: now) else { return false }
        guard let quota else { return true }
        guard (-60..<300).contains(now.timeIntervalSince(quota.updatedAt)) else { return false }
        return [quota.primaryWindow, quota.secondaryWindow].compactMap { $0 }.contains {
            $0.remainingPercent <= 0 && ($0.resetsAt.map { $0 > now } ?? true)
        }
    }

    static func badgeText(_ remaining: Double) -> String {
        guard remaining.isFinite, remaining >= 0 else { return "—" }
        if remaining >= 1_000 {
            // Round tenths directly so an exact half (e.g. 1,150) stays a tie.
            let millions = remaining >= 999_950
            let tenths = (remaining / (millions ? 100_000 : 100)).rounded(.toNearestOrEven)
            return String(format: "%.1f", tenths / 10) + (millions ? "Mc" : "Kc")
        }
        if remaining > 0, remaining < 1 { return "<1c" }
        return "\(Int(remaining.rounded(.down)))c"
    }

    static func number(_ value: Double, locale: Locale) -> String {
        guard value.isFinite, value >= 0 else { return "—" }
        // Credits are quantities, not currency. Preserve fractional credits without exposing
        // subtraction noise from a monthly cap or showing a tiny positive balance as zero.
        let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...6)).locale(locale)
        if value > 0 && value < 0.000001 { return "<" + 0.000001.formatted(style) }
        let ordinary = value.formatted(style)
        let next = value.rounded(.up)
        // The badge floors partial credits. Never promise a whole credit the user lacks.
        guard next > value, next - value < 0.000001, ordinary == next.formatted(style) else { return ordinary }
        let precise = value.formatted(style.precision(.fractionLength(0...12)))
        return precise == ordinary ? "<" + ordinary : precise
    }
}

extension MenuBarStatusModel {
    func liveCodexBadgeWindow(_ quota: AgentQuotaStatus, now: Date = Date()) -> AgentQuotaWindowStatus? {
        guard !isMonitoringPaused, !isCodexAccountActionRunning, latestAgentQuota == quota,
              codexUsageFetchState?.isStale != true, codexUsageFetchState?.errorMessage == nil,
              (-60..<300).contains(now.timeIntervalSince(quota.updatedAt)),
              let window = selectedQuotaBadgeWindowStatus(for: quota),
              !QuotaWindowPresentation.hasReset(window.resetsAt, at: now) else { return nil }
        return window
    }

    var codexFloatingCredits: CodexCreditStatus? {
        codexFloatingCredits(at: Date())
    }

    func codexFloatingCredits(at now: Date) -> CodexCreditStatus? {
        guard !isCodexAccountActionRunning, let credits = latestCodexCredits,
              CodexCreditsDisplay.isFresh(credits, fetchState: codexUsageFetchState, now: now) else { return nil }
        if latestAgentQuota == nil { return credits }
        return CodexCreditsDisplay.usesCredits(quota: latestAgentQuota, credits: credits,
            fetchState: codexUsageFetchState, now: now) ? credits : nil
    }

    func showsCodexCreditsFallbackNotice(at now: Date) -> Bool {
        guard isFloatingSignalEnabled, case .codex = floatingQuotaContent else { return false }
        return codexFloatingCredits(at: now) != nil
    }

    func codexCreditNumber(_ value: Double) -> String {
        CodexCreditsDisplay.number(value, locale: Locale(identifier: appLanguage.localeIdentifier))
    }

    var codexCreditsTitle: String {
        latestCodexCredits?.limit == nil ? text("Credits 余额", "Credit balance") : text("月度 Credits 剩余", "Monthly credits remaining")
    }

    var codexCreditsAreStale: Bool {
        codexCreditsAreStale(at: Date())
    }

    func codexCreditsAreStale(at now: Date) -> Bool {
        latestCodexCredits.map { !CodexCreditsDisplay.isFresh($0, fetchState: codexUsageFetchState, now: now) } ?? false
    }

    var codexCreditsBadgeHelp: String {
        guard let credits = codexFloatingCredits else { return text("Credits 余额暂不可用", "Credit balance unavailable") }
        return "Codex · \(codexCreditsTitle) · \(codexCreditNumber(credits.remaining)) credits · "
            + text("c 表示 credits，点击查看余额与订阅额度。", "c means credits. Click for balance and plan limits.")
    }
}
