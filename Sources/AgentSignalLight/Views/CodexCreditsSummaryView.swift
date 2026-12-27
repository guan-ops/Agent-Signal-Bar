import SwiftUI

/// A translated expiry list can be wider than the menu. Keep the count and
/// the "+N" suffix readable without shrinking or changing the underlying data.
struct CodexResetCreditsLine: View {
    let credits: CodexResetCreditsPresentation
    var compact = false

    private var count: some View {
        Text(compact ? credits.title + " · " + credits.availableText : credits.availableText)
            .font(compact ? ASB.Typeface.caption : ASB.Typeface.captionStrong)
            .foregroundStyle(compact ? .secondary : .primary)
    }

    private var expiry: some View {
        Label(credits.expirySummaryText, systemImage: "clock")
            .font(ASB.Typeface.caption)
            .foregroundStyle(.secondary)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                count.fixedSize()
                Spacer(minLength: 4)
                expiry.fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                count
                expiry
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(credits.helpText)
    }
}

/// Shared by settings, both menu presentations and the floating quota panel.
struct CodexCreditsSummaryView: View {
    @ObservedObject var model: MenuBarStatusModel

    var body: some View {
        let credits = model.latestCodexCredits
        let quota = model.latestAgentQuota
        QuotaWindowTimeline(dates: [
            credits?.resetsAt, credits?.updatedAt.addingTimeInterval(300),
            quota?.primaryWindow?.resetsAt, quota?.secondaryWindow?.resetsAt,
            quota?.updatedAt.addingTimeInterval(300)
        ]) { now in
            summary(at: now)
        }
    }

    private func summary(at now: Date) -> some View {
        let remaining = model.latestCodexCredits.flatMap { CodexCreditsDisplay.displayedRemaining($0, now: now) }
        return UsageBalanceSection(title: model.codexCreditsTitle,
                            value: remaining.map { model.codexCreditNumber($0) + " credits" } ?? "—") {
            if let credits = model.latestCodexCredits {
                if remaining != nil, let used = credits.used, let limit = credits.limit {
                    Text(model.text("已用 ", "Used ") + model.codexCreditNumber(used) + " / " + model.codexCreditNumber(limit) + " credits")
                }
                if credits.limit != nil, let balance = credits.balance, balance.isFinite, balance >= 0 {
                    Text(model.text("另有余额 ", "Separate balance ") + model.codexCreditNumber(balance) + " credits")
                }
                if remaining != nil, let reset = credits.resetsAt {
                    Text(model.text("重置 ", "Resets ") + model.localizedDateTimeString(for: reset))
                }
                Text(model.text("更新 ", "Updated ") + model.localizedDateTimeString(for: credits.updatedAt))
                    .font(.caption2).foregroundStyle(.secondary)
                if remaining == nil {
                    Text(model.quotaAwaitingRefreshText).foregroundStyle(.secondary)
                } else if model.codexCreditsAreStale(at: now) {
                    Text(model.text("上次读取结果；刷新后才能自动切换角标。", "Previous balance; refresh before automatic badge switching."))
                        .foregroundStyle(.orange)
                } else if model.showsCodexCreditsFallbackNotice(at: now) {
                    Text(model.text("订阅额度已用完，角标显示 Credits 余额。", "Plan limit reached; the badge shows credits."))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(model.text("当前来源尚未提供余额。", "The current source has not provided a balance."))
                    .foregroundStyle(.secondary)
            }
        }.font(.caption).fixedSize(horizontal: false, vertical: true)
    }
}
