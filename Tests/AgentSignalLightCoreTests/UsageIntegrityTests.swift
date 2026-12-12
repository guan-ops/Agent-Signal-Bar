import Foundation
import XCTest
@testable import AgentSignalLight
import AgentSignalLightCore

// Nothing in these tests uses the production Keychain, log directories or transport.
@MainActor
final class UsageIntegrityTests: XCTestCase {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-integrity-\(UUID())")
        let suite = "usage-integrity-\(UUID())"
        let defaults: UserDefaults
        let manager: CodexAccountManager
        let store: CodexAccountUsageSnapshotStore
        let secrets: FileSecretStore
        var auth: URL { root.appendingPathComponent("auth.json") }

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defaults = UserDefaults(suiteName: suite)!
            defaults.set(false, forKey: "isCodexDesktopMonitoringEnabled")
            defaults.set(false, forKey: "isClaudeDesktopMonitoringEnabled")
            secrets = FileSecretStore(rootURL: root.appendingPathComponent("secrets"))
            manager = CodexAccountManager(environment: ["CODEX_HOME": root.path],
                storeURL: root.appendingPathComponent("accounts.json"), credentialStore: secrets)
            store = CodexAccountUsageSnapshotStore(fileURL: root.appendingPathComponent("usage.json"))
        }

        func login(_ id: String) throws {
            try Data(#"{"tokens":{"account_id":"\#(id)","access_token":"fixture-\#(id)"}}"#.utf8).write(to: auth)
        }

        @MainActor func model(fetcher: CodexRateLimitFetcher? = nil) -> MenuBarStatusModel {
            MenuBarStatusModel(store: SignalStateStore(stateFileURL: root.appendingPathComponent("state/status.json")),
                userDefaults: defaults, startsMonitoring: false,
                codexDesktopActivityMonitor: CodexDesktopActivityMonitor(homeDirectory: root, sessionRootURLs: []),
                codexAccountManager: manager, codexUsageSnapshotStore: store,
                codexRateLimitFetcher: fetcher ?? CodexRateLimitFetcher(environment: ["CODEX_HOME": root.path]),
                openAICookieStore: secrets,
                codexTokenActivityScanner: CodexTokenActivityScanner(sessionRootURLs: [],
                    cacheURL: root.appendingPathComponent("tokens.json"), costUsageCacheRootURL: root.appendingPathComponent("cost")),
                performsAccountSwitchBackgroundRefreshes: false,
                claudeSupport: ClaudeSupportModel(defaults: defaults, historyLoader: { _ in throw CancellationError() }))
        }

        func clean() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func fetcher(_ f: Fixture, recorder: URLRequestRecorder,
                         refresh: Data = Data(#"{"access_token":""}"#.utf8)) -> CodexRateLimitFetcher {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CodexRateLimitFetcherURLProtocol.self]
        CodexRateLimitFetcherURLProtocol.handler = { request in
            recorder.append(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            switch request.url?.lastPathComponent {
            case "token": return (response, refresh)
            case "usage": return (response, Data(#"{"rate_limit":{"primary_window":{"used_percent":21,"reset_at":2000000000,"limit_window_seconds":18000}}}"#.utf8))
            default: return (response, Data(#"{"credits":[],"available_count":0}"#.utf8))
            }
        }
        return CodexRateLimitFetcher(environment: ["CODEX_HOME": f.root.path], session: URLSession(configuration: config))
    }

    func testCredentialEndpointsIgnoreProfilesAndRejectBlankRefresh() async throws {
        let f = try Fixture(); defer { f.clean(); CodexRateLimitFetcherURLProtocol.handler = nil }
        try f.login("fixture")
        let recorder = URLRequestRecorder()
        let fetcher = fetcher(f, recorder: recorder)
        for prefix in ["# ", "[profiles.other]\n", ""] {
            let config = prefix + "chatgpt_base_url = \"https://unused.example.invalid\"\n"
            try Data(config.utf8).write(to: f.root.appendingPathComponent("config.toml"))
            _ = try await fetcher.fetchUsageStatus(route: .oauthAPI)
            _ = try await fetcher.fetchRateLimitResetCredits()
        }
        XCTAssertEqual(recorder.requests.count, 6)
        XCTAssertTrue(recorder.requests.allSatisfy { $0.url?.scheme == "https" && $0.url?.host == "chatgpt.com" })
        let original = Data(#"{"tokens":{"access_token":"fixture","refresh_token":"placeholder"}}"#.utf8)
        try original.write(to: f.auth)
        do {
            _ = try await fetcher.fetchUsageStatus(route: .oauthAPI)
            XCTFail("An empty token must not replace a login")
        } catch CodexRateLimitFetchError.refreshFailed {}
        XCTAssertEqual(recorder.requests.count, 7)
        XCTAssertTrue(try Data(contentsOf: f.auth) == original)
    }

    func testRotationsRejectAnExplicitlyEmptyFieldOrConflictingIdentity() async throws {
        let f = try Fixture(); defer { f.clean(); CodexRateLimitFetcherURLProtocol.handler = nil }
        func token(_ owner: String) -> String {
            let claim = Data(#"{"email":"\#(owner)@example.invalid"}"#.utf8).base64EncodedString()
            return "header." + claim + ".signature"
        }
        let original = Data(#"{"tokens":{"account_id":"one","access_token":"old","refresh_token":"fixture","id_token":"\#(token("one"))"}}"#.utf8)
        try original.write(to: f.auth)
        let recorder = URLRequestRecorder()
        for fields in [["refresh_token": " "], ["account_id": "two"], ["id_token": token("two")]] {
            var response = fields
            response["access_token"] = "rotated"
            let fetcher = fetcher(f, recorder: recorder, refresh: try JSONSerialization.data(withJSONObject: response))
            do {
                _ = try await fetcher.fetchUsageStatus(route: .oauthAPI)
                XCTFail("Conflicting refresh must not be saved")
            } catch CodexRateLimitFetchError.refreshFailed {}
            XCTAssertTrue(try Data(contentsOf: f.auth) == original)
        }
        XCTAssertEqual(recorder.requests.count, 3)
    }

    func testCookieRevocationAndExternalLoginAreReflectedWithoutReopeningSettings() async throws {
        let f = try Fixture(); defer { f.clean(); CodexRateLimitFetcherURLProtocol.handler = nil }
        f.defaults.set("manual", forKey: "codexOpenAICookieMode")
        let recorder = URLRequestRecorder()
        let model = f.model(fetcher: fetcher(f, recorder: recorder))
        XCTAssertTrue(model.setCodexManualOpenAICookieHeader("test=fixture"))
        model.isCodexDesktopMonitoringEnabled = true
        model.pollCodexRateLimitsIfNeeded(force: true)
        for _ in 0..<100 where model.isCodexRateLimitFetchInFlight { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.latestAgentQuota?.remainingPercent, 79)
        model.clearDebugCookieCache()
        model.setCodexOpenAICookieMode(.off)
        XCTAssertTrue(model.codexUsageRequiresLogin)
        XCTAssertNil(model.latestAgentQuota)
        XCTAssertNil(model.codexUsageFetchState)
        try f.login("external")
        model.pollCodexRateLimitsIfNeeded(force: true)
        for _ in 0..<100 where model.isCodexRateLimitFetchInFlight { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.codexCurrentAccount?.accountID, "external")
        XCTAssertEqual(model.codexUsageFetchState?.source, .oauth)
        XCTAssertNil(recorder.requests.last?.value(forHTTPHeaderField: "Cookie"))
    }

    func testBadgeHidesExpiredOrUnverifiedQuotaWithoutLosingDetails() throws {
        let f = try Fixture(); defer { f.clean() }
        try f.login("A")
        let now = Date()
        let quota = AgentQuotaStatus(remainingPercent: 23, windowMinutes: 300,
                                     resetsAt: now.addingTimeInterval(45), updatedAt: now)
        for stale in [false, true] {
            let state = CodexUsageFetchState(source: .oauth, lastSuccessfulAt: now, lastAttemptedAt: now,
                                             errorMessage: stale ? "offline" : nil, isStale: stale)
            f.store.store(account: try f.manager.currentAccount(), quota: quota, credits: nil, usageFetchState: state,
                          tokenUsage: nil, tokenActivityCacheVersion: nil, tokenActivityDays: [])
            let model = f.model()
            model.setFloatingSignalQuotaBadgeWindow(.fiveHours)
            let restored = try XCTUnwrap(model.latestAgentQuota)
            XCTAssertEqual(model.liveCodexBadgeWindow(restored, now: now)?.remainingPercent, stale ? nil : 23)
            XCTAssertNil(model.liveCodexBadgeWindow(restored, now: now.addingTimeInterval(46)))
        }
    }

    func testIncompleteCurrentFileCannotOverwriteAValidLogin() throws {
        let f = try Fixture(); defer { f.clean() }
        try f.login("B")
        let b = try f.manager.saveCurrentAccount()
        try f.login("A")
        let original = try Data(contentsOf: f.auth)
        let a = try f.manager.saveCurrentAccount()
        for broken in ["{}", #"{"tokens":{"account_id":"A"}}"#, #"{"tokens":{"access_token":"  ","account_id":"A"}}"#] {
            try Data(broken.utf8).write(to: f.auth)
            XCTAssertThrowsError(try f.manager.saveCurrentAccount())
            _ = try f.manager.switchToAccount(id: b.id)
            _ = try f.manager.switchToAccount(id: a.id)
            XCTAssertTrue(try Data(contentsOf: f.auth) == original)
        }
    }

    func testMismatchedRefreshCannotOverwriteSavedLoginOrCreatePendingCopy() throws {
        let f = try Fixture(); defer { f.clean() }
        try f.login("first")
        let profile = try f.manager.saveCurrentAccount()
        let expected = try Data(contentsOf: f.auth)
        try f.login("other")
        let wrong = try Data(contentsOf: f.auth)
        XCTAssertThrowsError(try f.manager.persistRefreshedAuthData(wrong,
            replacingAuthFingerprint: profile.authFingerprint))
        XCTAssertNil(CodexActiveAuthFileCoordinator.refreshedAuthData(replacingAuthFingerprint: profile.authFingerprint))
        _ = try f.manager.switchToAccount(id: profile.id)
        XCTAssertTrue(try Data(contentsOf: f.auth) == expected)
    }

    func testUnrecognizedOrDuplicateIndexIsNeverOverwritten() throws {
        let f = try Fixture(); defer { f.clean() }
        try f.login("A")
        _ = try f.manager.saveCurrentAccount()
        let file = f.root.appendingPathComponent("accounts.json")
        let index = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let rows = try XCTUnwrap(index["accounts"] as? [[String: Any]])
        try f.login("B")
        for fields: [String: Any] in [["version": 999, "accounts": rows], ["version": 1, "accounts": rows + rows]] {
            let original = try JSONSerialization.data(withJSONObject: fields)
            try original.write(to: file)
            XCTAssertThrowsError(try f.manager.saveCurrentAccount())
            XCTAssertTrue(try Data(contentsOf: file) == original)
        }
    }

    func testExternalSwitchAndUnrelatedRemovalDoNotRelabelQuota() throws {
        let f = try Fixture(); defer { f.clean() }
        var profiles: [CodexAccountProfile] = []
        for (name, percent) in [("A", 91.0), ("B", 35.0), ("C", 8.0)] {
            try f.login(name)
            profiles.append(try f.manager.saveCurrentAccount())
            let quota = AgentQuotaStatus(remainingPercent: percent, usedPercent: 100 - percent,
                                         windowMinutes: 300, updatedAt: Date())
            f.store.store(account: try f.manager.currentAccount(), quota: quota, credits: nil,
                          tokenUsage: nil, tokenActivityCacheVersion: nil, tokenActivityDays: [])
        }
        try f.login("A")
        let model = f.model()
        XCTAssertEqual(model.latestAgentQuota?.remainingPercent, 91)
        try f.login("B")
        model.removeCodexAccount(profiles[2])
        XCTAssertEqual(model.codexActiveSavedAccountID, profiles[1].id)
        XCTAssertEqual(model.latestAgentQuota?.remainingPercent, 35)
        model.updateLatestAgentTokenUsage(AgentTokenUsage(totalTokens: 1), sessionID: "job", updatedAt: Date())
        XCTAssertEqual(f.store.snapshot(for: try f.manager.currentAccount())?.quota?.remainingPercent, 35)
    }

    func testDirectoryChangeWhilePausedNeverRehydratesAnotherLedger() throws {
        let f = try Fixture(); defer { f.clean() }
        f.defaults.set(f.root.path, forKey: CodexDataPaths.preferenceKey)
        let other = f.root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        f.store.storeDeviceTokenSnapshot(tokenUsage: nil, tokenActivityCacheVersion: CodexTokenActivityScanner.currentCacheVersion,
            tokenActivityDays: [.init(day: Date(), totalTokens: 12345)], sourceDirectory: f.root.resolvingSymlinksInPath().path)
        let model = f.model()
        XCTAssertEqual(model.tokenActivityTotal(for: .today), 12345)
        f.defaults.set(other.path, forKey: CodexDataPaths.preferenceKey)
        XCTAssertNil(f.model().tokenActivityDisplayTotal(for: .today))
        model.setCodexDataDirectory(other.path)
        XCTAssertNil(f.model().tokenActivityDisplayTotal(for: .today))
    }

    func testIDEAliasesAndExactTailLineBoundary() throws {
        let f = try Fixture(); defer { f.clean() }
        let products = f.root.appendingPathComponent("Library/Caches/JetBrains")
        let sessions = products.appendingPathComponent("IdeaA/aia/codex/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: products.appendingPathComponent("IdeaB"),
                                                   withDestinationURL: products.appendingPathComponent("IdeaA"))
        let now = Date()
        let row = #"{"timestamp":"\#(now.ISO8601Format())","type":"event_msg","payload":{"type":"task_started"}}"# + "\n"
        try Data(("{}\n" + row).utf8).write(to: sessions.appendingPathComponent("rollout-test.jsonl"))
        let monitor = CodexDesktopActivityMonitor(environment: [:], homeDirectory: f.root,
            maxInitialTailBytes: UInt64(row.utf8.count), replaysInitialHistory: true)
        XCTAssertEqual(monitor.poll(now: now).map(\.signal), [.thinking])
    }

    func testSameSecondReplayAndClockSkewCannotReviveCompletedWork() throws {
        let f = try Fixture(); defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        let base = floor(Date().timeIntervalSince1970) - 3
        _ = try store.applySessionSignal(.done, sessionID: "job", updatedAt: Date(timeIntervalSince1970: base + 0.9))
        for delta in [0.1, 3600] {
            _ = try store.applySessionSignal(.working, sessionID: "job", updatedAt: Date(timeIntervalSince1970: base + delta))
            XCTAssertEqual(store.readSnapshot().aggregate, .done)
        }
        _ = try store.applySessionSignal(.working, sessionID: "job", updatedAt: Date())
        XCTAssertEqual(store.readSnapshot().aggregate, .working)
    }

    func testHookSessionCollisionPreservesIndependentSources() throws {
        let f = try Fixture(); defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        for agent in ["claude-code", "claude-vscode", "local-script"] {
            _ = try store.applySessionSignal(.working, sessionID: "same", agent: agent, isolateSource: true)
        }
        _ = try store.applySessionSignal(.sessionEnd, sessionID: "same", agent: "claude-vscode", isolateSource: true)
        XCTAssertEqual(Set(store.readSnapshot().sessions.compactMap(\.agent)), ["claude-code", "local-script"])
    }
}
