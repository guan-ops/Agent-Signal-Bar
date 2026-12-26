import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import AgentSignalLight
@testable import AgentSignalLightCore

@MainActor
final class QuotaSummaryPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_788_400_000)

    func testMountedQuotaRowExpiresWithoutAProviderRefresh() async throws {
        _ = NSApplication.shared
        guard NSScreen.main != nil else { throw XCTSkip("A WindowServer display is required") }
        final class Observation {
            var stages: [Bool] = []
            func record(_ expired: Bool) {
                if stages.last != expired { stages.append(expired) }
            }
        }
        let observation = Observation()
        let deadline = Date().addingTimeInterval(1.5)
        let content = QuotaWindowTimeline(dates: [nil, deadline, deadline]) { time in
            let expired = QuotaWindowPresentation.hasReset(deadline, at: time)
            let _ = observation.record(expired)
            Text(expired ? "—" : "17%")
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 80, height: 36),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.alphaValue = 0.01
        panel.contentView = NSHostingView(rootView: content)
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        for _ in 0..<160 where observation.stages.last != true {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(observation.stages, [false, true])
    }

    func testCodexWindowResetClearsOnlyItsOwnValueAndMeterUntilNewSnapshot() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        model.setAppLanguage(.english)
        let weekly = AgentQuotaWindowStatus(remainingPercent: 63, usedPercent: 37, windowMinutes: 10_080,
                                            resetsAt: now.addingTimeInterval(600))
        func snapshot(reset: Date, remaining: Double) -> AgentQuotaStatus {
            AgentQuotaStatus(remainingPercent: remaining, windowMinutes: 300, resetsAt: reset,
                             updatedAt: now.addingTimeInterval(-15),
                             primary: .init(remainingPercent: remaining, usedPercent: 100 - remaining,
                                            windowMinutes: 300, resetsAt: reset), secondary: weekly)
        }
        let quota = snapshot(reset: now, remaining: 17)
        let before = model.quotaWindowPresentation(for: .fiveHours, quota: quota, now: now.addingTimeInterval(-1))
        XCTAssertEqual(before.remainingPercent, 17)
        XCTAssertTrue(before.titleLine.contains("17%"))
        for instant in [now, now.addingTimeInterval(1)] {
            let expired = model.quotaWindowPresentation(for: .fiveHours, quota: quota, now: instant)
            XCTAssertNil(expired.remainingPercent)
            XCTAssertFalse(expired.titleLine.contains("%"))
            XCTAssertEqual(expired.detail, "Awaiting refresh")
            XCTAssertEqual(model.quotaWindowPresentation(for: .weekly, quota: quota, now: instant).remainingPercent, 63)
            let summary = model.quotaObservationSummary(quota, now: instant)
            XCTAssertFalse(summary.contains("17%"))
            XCTAssertTrue(summary.contains("63%"))
        }
        let refreshed = snapshot(reset: now.addingTimeInterval(300), remaining: 98)
        XCTAssertEqual(model.quotaWindowPresentation(for: .fiveHours, quota: refreshed, now: now).remainingPercent, 98)
    }

    func testClaudeWindowResetSuppressesCompactAndDetailedValuesButKeepsUnknownReset() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        model.setAppLanguage(.zhHans)
        let expiring = ClaudeQuotaWindow(id: "five_hour", title: "5 小时 / 5 hours", usedPercent: 83, resetsAt: now)
        let weekly = ClaudeQuotaWindow(id: "seven_day", title: "一周 / 1 week", usedPercent: 35, resetsAt: now.addingTimeInterval(100))
        let unknown = ClaudeQuotaWindow(id: "custom", title: "Model", usedPercent: 100, resetsAt: nil, resetDescription: "CLI")
        for detailed in [false, true] {
            let before = model.claudeQuotaPresentation(expiring, now: now.addingTimeInterval(-1), detailed: detailed)
            XCTAssertEqual(before.remainingPercent, 17)
            let expired = model.claudeQuotaPresentation(expiring, now: now, detailed: detailed)
            XCTAssertNil(expired.remainingPercent)
            XCTAssertFalse(expired.titleLine.contains("%"))
            XCTAssertEqual(expired.detail, "等待刷新")
            XCTAssertEqual(model.claudeQuotaPresentation(weekly, now: now, detailed: detailed).remainingPercent, 65)
            let zero = model.claudeQuotaPresentation(unknown, now: now, detailed: detailed)
            XCTAssertEqual(zero.remainingPercent, 0)
            XCTAssertEqual(zero.detail, "CLI")
        }
    }

    func testRemainingValuesUseTranslatedTemplatesAndRejectInvalidSnapshotPercentages() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let invalid = try JSONDecoder().decode(AgentQuotaWindowStatus.self, from:
            Data(#"{"remaining_percent":1e99,"used_percent":0}"#.utf8))
        XCTAssertEqual(model.quotaPercentText(for: invalid), "--")
        model.setAppLanguage(.zhHans)
        XCTAssertEqual(model.quotaRemainingText(0), "剩余 0%")
        XCTAssertEqual(model.quotaRemainingText(100), "剩余 100%")
        for value in [Double.nan, .infinity, -1, 101, invalid.remainingPercent] {
            XCTAssertEqual(model.quotaRemainingText(value), "剩余 --")
        }
        model.setAppLanguage(.english)
        XCTAssertEqual(model.quotaRemainingText(41.5), "42% left")
        XCTAssertEqual(model.quotaRemainingText(nil), "-- left")
        model.setAppLanguage(.japanese)
        XCTAssertEqual(model.quotaTitleLine(title: "Codex", percentText: "42%"), "Codex · 残り 42%")
        XCTAssertTrue(model.quotaResetText(resetsAt: now, showsDate: false).hasPrefix("リセット "))
        for language in AppLanguage.allCases where ![.system, .english, .zhHans].contains(language) {
            model.setAppLanguage(language)
            let value = model.quotaRemainingText(35)
            XCTAssertTrue(value.contains("35%"))
            XCTAssertFalse(value.contains("%1") || value.contains(" left"))
        }
    }

    func testUnnamedAccountQuotaDoesNotAddDuplicateNamedLocalObservation() throws {
        let authoritative = quota(remaining: 67, source: .oauth)
        let local = quota(remaining: 67, limitID: "codex", source: .desktopSession)
        let fixture = try makeFixture(authoritativeQuota: authoritative)
        defer { fixture.cleanUp() }
        observe(local, in: fixture.model)

        XCTAssertEqual(fixture.model.latestAgentQuota, authoritative)
        XCTAssertNil(fixture.model.recentLocalQuotaObservation(now: now))
        XCTAssertEqual(
            fixture.model.codexQuotaSummaryState(now: now),
            .authoritative(authoritative, localObservation: nil)
        )
        XCTAssertEqual(fixture.model.latestLocalAgentQuotaObservation, local)
    }

    func testDifferentLocalQuotaFieldsDoNotCreateAnAdditionalCard() throws {
        let authoritative = quota(remaining: 67, limitID: "codex", source: .oauth)
        let local = quota(
            remaining: 25, limitID: "different-local-pool", limitName: "Local model quota",
            source: .desktopSession, windowMinutes: 300, updatedAt: now.addingTimeInterval(1)
        )
        let fixture = try makeFixture(authoritativeQuota: authoritative)
        defer { fixture.cleanUp() }
        observe(local, in: fixture.model)

        XCTAssertNil(fixture.model.recentLocalQuotaObservation(now: now))
        let state = fixture.model.codexQuotaSummaryState(now: now)
        XCTAssertEqual(state, .authoritative(authoritative, localObservation: nil))
        XCTAssertEqual(state.displayedQuota, authoritative)
        XCTAssertEqual(fixture.model.latestLocalAgentQuotaObservation, local)
    }

    func testFreshLocalObservationRemainsAvailableWithoutAccountQuota() throws {
        let local = quota(remaining: 67, limitID: "codex", source: .desktopSession)
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        observe(local, in: fixture.model)

        XCTAssertNil(fixture.model.latestAgentQuota)
        XCTAssertEqual(fixture.model.recentLocalQuotaObservation(now: now), local)
        let state = fixture.model.codexQuotaSummaryState(now: now)
        XCTAssertEqual(state, .localObservation(local))
        XCTAssertEqual(state.displayedQuota, local)
        XCTAssertEqual(fixture.model.latestLocalAgentQuotaObservation, local)
    }

    func testExpiredLocalObservationIsUnavailableWithoutAccountQuota() throws {
        let local = quota(
            remaining: 67, limitID: "codex", source: .desktopSession,
            updatedAt: now.addingTimeInterval(-15 * 60 - 1)
        )
        let fixture = try makeFixture()
        defer { fixture.cleanUp() }
        observe(local, in: fixture.model)

        XCTAssertNil(fixture.model.latestAgentQuota)
        XCTAssertNil(fixture.model.recentLocalQuotaObservation(now: now))
        let state = fixture.model.codexQuotaSummaryState(now: now)
        XCTAssertEqual(state, .unavailable)
        XCTAssertNil(state.displayedQuota)
        XCTAssertEqual(fixture.model.latestLocalAgentQuotaObservation, local)
    }

    private func quota(
        remaining: Double,
        limitID: String? = nil,
        limitName: String? = nil,
        source: AgentQuotaSource,
        windowMinutes: Int = 7 * 24 * 60,
        updatedAt: Date? = nil
    ) -> AgentQuotaStatus {
        AgentQuotaStatus(
            remainingPercent: remaining, usedPercent: 100 - remaining,
            limitID: limitID, limitName: limitName, source: source,
            windowMinutes: windowMinutes, resetsAt: now.addingTimeInterval(4 * 24 * 60 * 60),
            updatedAt: updatedAt ?? now
        )
    }

    private func observe(_ quota: AgentQuotaStatus, in model: MenuBarStatusModel) {
        XCTAssertTrue(model.updateLatestLocalQuotaObservation(CodexDesktopQuotaUpdate(
            sessionID: "codex-desktop:quota-summary-fixture", agent: "codex-desktop", quota: quota
        )))
    }

    private func makeFixture(authoritativeQuota: AgentQuotaStatus? = nil) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-summary-presentation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "AgentSignalQuotaSummaryPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let account = CodexCurrentAccount(
            email: "quota-fixture@example.invalid", accountID: "quota-fixture-account",
            credentialKind: .oauth, planName: nil, authFingerprint: "quota-fixture-fingerprint",
            authFileURL: directory.appendingPathComponent("unused-auth.json")
        )
        let usageStore = CodexAccountUsageSnapshotStore(fileURL: directory.appendingPathComponent("usage.json"))
        if let authoritativeQuota {
            usageStore.store(
                account: account, quota: authoritativeQuota, credits: nil, tokenUsage: nil,
                tokenActivityCacheVersion: CodexTokenActivityScanner.currentCacheVersion,
                tokenActivityDays: [], updatedAt: now
            )
        }
        let fixedNow = now
        let model = MenuBarStatusModel(
            store: SignalStateStore(stateFileURL: directory.appendingPathComponent("state.json")),
            userDefaults: defaults, startsMonitoring: false,
            codexAccountManager: QuotaSummaryFixtureAccountManager(account: account),
            codexUsageSnapshotStore: usageStore,
            codexTokenActivityScanner: QuotaSummaryUnusedTokenScanner(),
            performsAccountSwitchBackgroundRefreshes: false, nowProvider: { fixedNow }
        )
        return Fixture(model: model, directory: directory, defaults: defaults, suiteName: suiteName)
    }

    private struct Fixture {
        let model: MenuBarStatusModel
        let directory: URL
        let defaults: UserDefaults
        let suiteName: String

        func cleanUp() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

private final class QuotaSummaryFixtureAccountManager: CodexAccountManaging, @unchecked Sendable {
    private let account: CodexCurrentAccount

    init(account: CodexCurrentAccount) { self.account = account }

    func loadState() throws -> CodexAccountState {
        CodexAccountState(currentAccount: account, savedAccounts: [], activeSavedAccountID: nil)
    }
    func loadMetadataState() throws -> CodexAccountState { try loadState() }
    func saveCurrentAccount(label: String?) throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func switchToAccount(id: UUID) throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func authenticateManagedAccount(timeout: TimeInterval) async throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func removeAccount(id: UUID) throws {}
    func refreshSavedCurrentAccountIfPossible() throws -> CodexAccountProfile? { nil }
}

private struct QuotaSummaryUnusedTokenScanner: CodexTokenActivityScanning {
    func cachedDailyActivity(now: Date, days: Int) -> [CodexTokenActivityDay]? { nil }
    func scanDailyActivity(
        now: Date, days: Int, progress: (([CodexTokenActivityDay]) -> Void)?
    ) -> [CodexTokenActivityDay] { [] }
}
