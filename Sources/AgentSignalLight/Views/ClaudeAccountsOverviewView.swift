import SwiftUI

struct ClaudeAccountsOverviewView: View {
    @ObservedObject var model: MenuBarStatusModel
    @ObservedObject var support: ClaudeSupportModel
    @State private var showAll = false
    var body: some View {
        if support.swapEnabled && !support.accounts.isEmpty {
            let resets = support.accounts.flatMap { account in
                [account.fiveHour?.resetsAt, account.sevenDay?.resetsAt] + account.scoped.map(\.resetsAt)
            }
            QuotaWindowTimeline(dates: resets + [support.accountsUpdatedAt?.addingTimeInterval(300)]) { now in
                accountRows(at: now)
            }
        }
    }
    private func accountRows(at now: Date) -> some View {
        let ordered = ordered(at: now)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.text("账号额度对比", "Account quota comparison")).fontWeight(.semibold)
                Spacer()
                if support.accountsAreStale { Text(model.text("上次读取", "Previous capture")).foregroundStyle(.orange) }
            }
            ForEach(showAll ? ordered : Array(ordered.prefix(3)), id: \.number) { account in
                Button { support.inspectedAccountNumber = support.inspectedAccountNumber == account.number ? nil : account.number } label: {
                    HStack {
                        Text(support.accountLabel(account)).lineLimit(1).truncationMode(.middle)
                        if account.isActive { Image(systemName: "checkmark.circle.fill") }
                        if account.number == support.bestAvailableAccount { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                        Spacer(minLength: 4)
                        Text("5h \(percent(account.fiveHour, at: now)) · 7d \(percent(account.sevenDay, at: now))").monospacedDigit()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if support.inspectedAccountNumber == account.number {
                    VStack(alignment: .leading, spacing: 4) {
                        let state = ClaudeAccountPresentation.status(account)
                        Text(model.text(state.zh, state.en)).foregroundStyle(.secondary)
                        window(model.text("5 小时", "5 hours"), account.fiveHour, at: now)
                        window(model.text("7 天", "7 days"), account.sevenDay, at: now)
                        ForEach(account.scoped, id: \.name) { scoped in
                            window(scoped.name, .init(usedPercent: scoped.usedPercent, resetsAt: scoped.resetsAt), at: now)
                        }
                        if !account.isActive || account.usageStatus == .foreignCredential {
                            Button(model.text("切换到此账号", "Switch to this account")) { support.switchAccount(account.number) }
                                .disabled(!support.canSwitchAccount(account))
                        }
                    }.padding(.leading, 8)
                }
            }
            if ordered.count > 3 {
                Button(showAll ? model.text("收起", "Show less") : model.formattedText("查看全部 %1 个账号", "Show all %1 accounts", String(ordered.count))) { showAll.toggle() }
            }
        }.font(.caption).fixedSize(horizontal: false, vertical: true)
    }
    private func ordered(at now: Date) -> [ClaudeSwapAccountRow] {
        func mostUsed(_ account: ClaudeSwapAccountRow) -> Double {
            [account.fiveHour, account.sevenDay].compactMap { $0 }
                .filter { !QuotaWindowPresentation.hasReset($0.resetsAt, at: now) }
                .map(\.usedPercent).max() ?? -1
        }
        return support.accounts.sorted {
            if $0.isActive != $1.isActive { return $0.isActive }
            let a = mostUsed($0)
            let b = mostUsed($1)
            return a == b ? $0.number < $1.number : a > b
        }
    }
    private func percent(_ window: ClaudeSwapUsageWindow?, at now: Date) -> String {
        guard let window, !QuotaWindowPresentation.hasReset(window.resetsAt, at: now) else { return "—" }
        return model.safeQuotaPercentText(100 - window.usedPercent) ?? "—"
    }
    @ViewBuilder private func window(_ title: String, _ value: ClaudeSwapUsageWindow?, at now: Date) -> some View {
        if let value {
            HStack { Text(title); Spacer(); Text(percent(value, at: now)) }
            if QuotaWindowPresentation.hasReset(value.resetsAt, at: now) {
                Text(model.quotaAwaitingRefreshText).foregroundStyle(.secondary)
            } else if let reset = value.resetsAt {
                Text(model.text("重置 ", "Resets ") + model.localizedDateTimeString(for: reset)).foregroundStyle(.secondary)
            }
        }
    }
}
