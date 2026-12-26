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

extension UsageIntegrityTests {
    func testRotationSurvivesExternalRewrite() async throws {
        let f = try Fixture()
        defer {
            f.clean()
            CodexRateLimitFetcherURLProtocol.handler = nil
        }
        try f.login("two")
        let b = try f.manager.saveCurrentAccount()
        let auth = f.auth
        let old = Data(#"{"tokens":{"account_id":"one","access_token":"before","refresh_token":"fixture"}}"#.utf8)
        try old.write(to: auth)
        let a = try f.manager.saveCurrentAccount()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CodexRateLimitFetcherURLProtocol.self]
        CodexRateLimitFetcherURLProtocol.handler = { request in
            guard request.url?.lastPathComponent == "token" else { throw URLError(.cancelled) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            try (old + Data("\n".utf8)).write(to: auth, options: .atomic)
            return (response, Data(#"{"access_token":"after","refresh_token":"rotated"}"#.utf8))
        }
        let fetch = CodexRateLimitFetcher(
            environment: ["CODEX_HOME": f.root.path], session: URLSession(configuration: config),
            credentialPersistence: f.manager)
        do {
            _ = try await fetch.fetchUsageStatus(route: .oauthAPI)
            XCTFail("Expected changed credentials")
        } catch CodexRateLimitFetchError.credentialsChanged {}
        let saved = try XCTUnwrap(f.manager.loadState().savedAccounts.first { $0.id == a.id })
        let beforeSwitch = try XCTUnwrap(f.secrets.data(for: try XCTUnwrap(saved.credentialReference)))
        XCTAssertTrue(String(decoding: beforeSwitch, as: UTF8.self).contains("rotated"))
        _ = try f.manager.switchToAccount(id: b.id)
        _ = try f.manager.switchToAccount(id: a.id)
        XCTAssertTrue(
            try String(contentsOf: auth, encoding: .utf8).contains("rotated"),
            "switch replaced refreshed credentials with the superseded login")
    }

    func testRepeatedRotationsRejectAnyPreviouslySupersededLogin() throws {
        let f = try Fixture()
        defer { f.clean() }
        try f.login("other")
        let other = try f.manager.saveCurrentAccount()
        func login(_ id: String) -> Data {
            Data(#"{"tokens":{"account_id":"one","access_token":"a-\#(id)","refresh_token":"r-\#(id)"}}"#.utf8)
        }
        try login("initial").write(to: f.auth)
        let first = try f.manager.saveCurrentAccount()
        for id in ["second", "third"] {
            let previous = try XCTUnwrap(f.manager.loadState().savedAccounts.first { $0.id == first.id })
            try f.manager.persistRefreshedAuthData(login(id), replacingAuthFingerprint: previous.authFingerprint)
        }
        for old in ["initial", "second"] {
            try (login(old) + Data("\n".utf8)).write(to: f.auth)
            _ = try f.manager.switchToAccount(id: other.id)
            _ = try f.manager.switchToAccount(id: first.id)
            XCTAssertTrue(try Data(contentsOf: f.auth) == login("third"))
        }
        try login("fresh").write(to: f.auth)
        _ = try f.manager.switchToAccount(id: other.id)
        _ = try f.manager.switchToAccount(id: first.id)
        XCTAssertTrue(try Data(contentsOf: f.auth) == login("fresh"))
    }

    func testSameWorkspaceWithDifferentOwnersKeepsSeparateCredentialsAndUsage() throws {
        let f = try Fixture()
        defer { f.clean() }
        func login(_ name: String) throws {
            let claim = Data("{\"email\":\"\(name)@example.invalid\"}".utf8).base64EncodedString()
            try JSONSerialization.data(withJSONObject: [
                "tokens": [
                    "account_id": "shared", "id_token": "header.\(claim).signature", "access_token": "fixture-\(name)",
                ]
            ]).write(to: f.auth)
        }
        try login("first")
        let a = try f.manager.saveCurrentAccount()
        let quota = AgentQuotaStatus(remainingPercent: 87, usedPercent: 13, windowMinutes: 300, updatedAt: Date())
        f.store.store(
            account: try f.manager.currentAccount(), quota: quota, credits: nil, tokenUsage: nil,
            tokenActivityCacheVersion: nil, tokenActivityDays: [])
        let file = f.root.appendingPathComponent("usage.json")
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var rows = try XCTUnwrap(document["snapshots"] as? [[String: Any]])
        for key in ["account:unrelated", "account:shared"] {
            rows[0]["accountKey"] = key
            document["snapshots"] = rows
            try JSONSerialization.data(withJSONObject: document).write(to: file)
            let restored = f.store.snapshot(for: try f.manager.currentAccount())
            XCTAssertEqual(restored?.quota?.remainingPercent, key == "account:shared" ? 87 : nil)
        }
        try login("second")
        let second = try f.manager.currentAccount()
        XCTAssertNotEqual(second.email, a.email)
        XCTAssertNil(
            f.store.snapshot(for: second)?.quota?.remainingPercent,
            "second person can see the first person's remaining quota")
        let b = try f.manager.saveCurrentAccount()
        XCTAssertNotEqual(a.id, b.id, "different owners merged")
        XCTAssertEqual(try f.manager.loadState().savedAccounts.count, 2)
        f.store.store(account: second, quota: AgentQuotaStatus(remainingPercent: 31, updatedAt: Date()),
                      credits: nil, tokenUsage: nil, tokenActivityCacheVersion: nil, tokenActivityDays: [])
        _ = try f.manager.switchToAccount(id: a.id)
        XCTAssertEqual(f.store.snapshot(for: try f.manager.currentAccount())?.quota?.remainingPercent, 87)
        try login("FIRST")
        XCTAssertEqual(f.store.snapshot(for: try f.manager.currentAccount())?.quota?.remainingPercent, 87)
        f.store.remove(for: a)
        XCTAssertNil(f.store.snapshot(for: try f.manager.currentAccount()))
        _ = try f.manager.switchToAccount(id: b.id)
        XCTAssertEqual(f.store.snapshot(for: try f.manager.currentAccount())?.quota?.remainingPercent, 31)
    }

    func testExternalLoginWhileCookieRequestIsInFlightNeverPublishesPreviousQuota() async throws {
        let f = try Fixture()
        defer {
            f.clean()
            CodexRateLimitFetcherURLProtocol.handler = nil
        }
        let auth = f.auth
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CodexRateLimitFetcherURLProtocol.self]
        CodexRateLimitFetcherURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.value(forHTTPHeaderField: "Cookie") == nil {
                let body =
                    request.url?.lastPathComponent == "usage"
                    ? #"{"rate_limit":{"primary_window":{"used_percent":70,"reset_at":2000000000,"limit_window_seconds":18000}}}"#
                    : #"{"available_count":2,"credits":[]}"#
                return (response, Data(body.utf8))
            }
            try Data(#"{"tokens":{"account_id":"b","access_token":"fixture-b"}}"#.utf8).write(to: auth)
            return (
                response,
                Data(
                    #"{"rate_limit":{"primary_window":{"used_percent":21,"reset_at":2000000000,"limit_window_seconds":18000}}}"#
                        .utf8)
            )
        }
        let fetch = CodexRateLimitFetcher(
            environment: ["CODEX_HOME": f.root.path], session: URLSession(configuration: config),
            credentialPersistence: f.manager)
        f.defaults.set("manual", forKey: "codexOpenAICookieMode")
        let model = f.model(fetcher: fetch)
        XCTAssertTrue(model.setCodexManualOpenAICookieHeader("session=fixture-first"))
        model.isCodexDesktopMonitoringEnabled = true
        var seen = [Double]()
        let subscription = model.$latestAgentQuota.sink { if let val = $0?.remainingPercent { seen.append(val) } }
        defer { subscription.cancel() }
        model.pollCodexRateLimitsIfNeeded(force: true)
        for _ in 0..<200 where model.isCodexRateLimitFetchInFlight { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try f.manager.currentAccount().accountID, "b")

        XCTAssertFalse(seen.contains(79), "old value published before validation")
        XCTAssertEqual(model.latestAgentQuota?.remainingPercent, 30)

    }

    func testOlderQuotaDoesNotReplaceFreshQuotaOrExtendCompletion() throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = SignalStateStore(
            stateFileURL: f.root.appendingPathComponent("state/status.json"), completedTTLSeconds: 30)
        let now = Date()
        let current = AgentQuotaStatus(remainingPercent: 60, windowMinutes: 300, updatedAt: now)
        let old = AgentQuotaStatus(remainingPercent: 80, windowMinutes: 300, updatedAt: now.addingTimeInterval(-10))
        _ = try store.applySessionQuota(current, sessionID: "task", agent: "codex-cli", updatedAt: now)
        _ = try store.applySessionQuota(old, sessionID: "task", agent: "codex-cli", updatedAt: old.updatedAt)
        XCTAssertEqual(store.readSnapshot().sessions.first?.quota?.remainingPercent, 60, "replay replaced newer quota")
        _ = try store.applySessionSignal(
            .done, sessionID: "finished", agent: "codex-cli", updatedAt: now.addingTimeInterval(-25))
        _ = try store.applySessionQuota(current, sessionID: "finished", agent: "codex-cli", updatedAt: now)
        let done = try XCTUnwrap(store.readSnapshot().sessions.first { $0.sessionID == "finished" })
        XCTAssertLessThan(done.updatedAt, now.addingTimeInterval(-20), "quota moved a completed signal forward")
    }

    func testQuotaOrderingPersistsAcrossSignalsAndSameSecondReplays() throws {
        let f = try Fixture()
        defer { f.clean() }
        let url = f.root.appendingPathComponent("state/status.json")
        let store = SignalStateStore(stateFileURL: url)
        let base = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 5)
        let new = AgentQuotaStatus(remainingPercent: 60, updatedAt: base.addingTimeInterval(0.9))
        let old = AgentQuotaStatus(remainingPercent: 80, updatedAt: base.addingTimeInterval(0.1))
        _ = try store.applySessionQuota(new, sessionID: "job", updatedAt: new.updatedAt)
        // A quota arriving first cannot suppress the first real signal.
        let waiting = try store.applySessionSignal(.permissionRequest, sessionID: "job",
                                                    updatedAt: base.addingTimeInterval(-2))
        XCTAssertEqual(waiting.aggregate, .permission)
        let reopened = SignalStateStore(stateFileURL: url)
        let replay = try reopened.applySessionQuota(old, sessionID: "job", updatedAt: Date())
        XCTAssertEqual(replay.sessions.first?.quota?.remainingPercent, 60)
        let active = try reopened.applySessionSignal(.working, sessionID: "job", updatedAt: Date(), quota: old)
        XCTAssertEqual(active.aggregate.displayState, .active)
        XCTAssertEqual(active.sessions.first?.quota?.remainingPercent, 60)
        _ = try reopened.clearSessionQuota(sessionID: "job")
        _ = try reopened.applySessionQuota(old, sessionID: "job", updatedAt: old.updatedAt)
        XCTAssertEqual(store.readSnapshot().sessions.first?.quota?.remainingPercent, 80)
    }

    func testSameAgentPrefixedInputIsAnIndependentSession() throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        _ = try store.applySessionSignal(.working, sessionID: "job:alpha", agent: "job", isolateSource: true)
        _ = try store.applySessionSignal(.done, sessionID: "alpha", agent: "job", isolateSource: true)
        XCTAssertEqual(store.readSnapshot().sessions.count, 2)
    }

    func testGeneratedSessionIDSurvivesLiteralCollisionAndOwnerExit() throws {
        let f = try Fixture()
        defer { f.clean() }
        let file = f.root.appendingPathComponent("state/status.json")
        let store = SignalStateStore(stateFileURL: file)
        _ = try store.applySessionSignal(.working, sessionID: "x", agent: "a", isolateSource: true)
        _ = try store.applySessionSignal(.working, sessionID: "x", agent: "b", isolateSource: true)
        _ = try store.applySessionSignal(.blocked, sessionID: "b:x", agent: "b", isolateSource: true)
        XCTAssertEqual(store.readSnapshot().sessions.count, 3)
        _ = try store.applySessionSignal(.sessionEnd, sessionID: "x", agent: "a", isolateSource: true)
        let reopened = SignalStateStore(stateFileURL: file)
        _ = try reopened.applySessionSignal(.done, sessionID: "x", agent: "b", isolateSource: true)
        let result = reopened.readSnapshot()
        XCTAssertEqual(result.sessions.count, 2)
        XCTAssertEqual(result.sessions.first { $0.sessionID == "b:x" }?.signal, .done)
        XCTAssertTrue(result.sessions.contains { $0.signal == .blocked })
    }

    func testQuotaDoesNotRestartPermissionHoldWindow() throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        let now = Date()
        _ = try store.applySessionSignal(.permissionRequest, sessionID: "x", updatedAt: now.addingTimeInterval(-40))
        let quota = AgentQuotaStatus(remainingPercent: 50, updatedAt: now.addingTimeInterval(-1))
        _ = try store.applySessionQuota(quota, sessionID: "x", updatedAt: quota.updatedAt)
        let result = try store.applySessionSignal(.working, sessionID: "x", updatedAt: now)
        XCTAssertEqual(result.aggregate.displayState, .active)
        XCTAssertEqual(result.sessions.first?.quota?.remainingPercent, 50)
    }

    func testHistoryBoundaryExcludesOnlyClosedSessionAndEarlierWrites() {
        let now = Date()
        func event(_ id: String, _ signal: AgentSignal) -> RecentSignalEvent {
            RecentSignalEvent(id: UUID().uuidString, sessionID: id, signal: signal, updatedAt: now,
                              agent: id == "manual" ? "manual" : "claude-code", event: nil)
        }
        let resumed = event("a", .working)
        let other = event("b", .permission)
        let events = [resumed, event("a", .sessionEnd), other, event("a", .permission),
                      event("manual", .idle), event("c", .blocked)]
        XCTAssertEqual(MenuBarStatusModel.liveHistory(events), [resumed, other])
        XCTAssertFalse(MenuBarStatusModel.shouldUseRecentEventAsFallbackSession(
            other, now: now.addingTimeInterval(20), sessionTTL: 10))
    }

    func testManualResetStopsDisplayHistoryReplay() throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        _ = try store.applySessionSignal(
            .blocked, sessionID: "demo", agent: "claude-code", lastEvent: "StopFailure",
            updatedAt: Date().addingTimeInterval(-20))
        let model = f.model()
        XCTAssertEqual(model.statusBarLightSnapshot.aggregate.displayState, .blocked)
        model.clearSessions()
        XCTAssertEqual(store.readSnapshot().aggregate, .idle)
        XCTAssertTrue(store.readSnapshot().sessions.isEmpty)
        XCTAssertEqual(model.statusBarLightSnapshot.aggregate.displayState, .ready)
        XCTAssertEqual(model.floatingSignalLightSnapshot.aggregate.displayState, .ready)
        let reopened = f.model()
        XCTAssertEqual(reopened.activitySnapshot.aggregate.displayState, .ready)
        XCTAssertEqual(reopened.statusBarLightSnapshot.aggregate.displayState, .ready)
    }

    func testSessionEndClearsPermissionFromUI() throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        _ = try store.applySessionSignal(
            .permissionRequest, sessionID: "demo", agent: "claude-code", lastEvent: "PermissionRequest",
            updatedAt: Date().addingTimeInterval(-20))
        _ = try store.applySessionSignal(.sessionEnd, sessionID: "demo", agent: "claude-code", lastEvent: "SessionEnd")
        XCTAssertTrue(store.readSnapshot().sessions.isEmpty)
        let model = f.model()
        XCTAssertEqual(model.statusBarLightSnapshot.aggregate.displayState, .ready)
        XCTAssertTrue(model.activitySnapshot.sessions.isEmpty)
    }

    func testExpiredPermissionIsNotReplayed() throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        _ = try store.applySessionSignal(
            .permissionRequest, sessionID: "job", agent: "claude-code", lastEvent: "PermissionRequest",
            updatedAt: Date().addingTimeInterval(-90_000))
        XCTAssertTrue(store.readSnapshot().sessions.isEmpty)
        let model = f.model()
        XCTAssertNotEqual(model.statusBarLightSnapshot.aggregate.displayState, .permission)
    }

    func testCorruptFileShouldRemainStaleOnBothLights() throws {
        let f = try Fixture()
        defer { f.clean() }
        let file = f.root.appendingPathComponent("state/status.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: file)
        let model = f.model()
        let store = SignalStateStore(stateFileURL: file)
        XCTAssertEqual(store.readSnapshot().aggregate, .stale)
        XCTAssertEqual(model.statusBarLightSnapshot.aggregate.displayState, .stale)
        XCTAssertEqual(model.floatingSignalLightSnapshot.aggregate.displayState, .stale)
        XCTAssertTrue(store.readSnapshot().stateReadFailed)
        _ = try store.clearSessions()
        XCTAssertFalse(store.readSnapshot().stateReadFailed)
        XCTAssertEqual(f.model().displaySnapshot.aggregate, .idle)
    }

    func testLateSubagentStopDoesNotReopenExpiredCompletion() throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = SignalStateStore(stateFileURL: f.root.appendingPathComponent("state/status.json"))
        let now = Date()
        _ = try store.applySessionSignal(
            .done, sessionID: "demo", agent: "claude-code", lastEvent: "Stop", updatedAt: now.addingTimeInterval(-35))
        _ = try store.applySessionSignal(
            .subagentStop, sessionID: "demo", agent: "claude-code", lastEvent: "SubagentStop", updatedAt: now)
        XCTAssertEqual(store.readSnapshot().aggregate.displayState, .ready)
        XCTAssertEqual(f.model().statusBarLightSnapshot.aggregate.displayState, .ready)
    }

    func testLateSubagentStopAfterPruningDoesNotHideNewWork() throws {
        let f = try Fixture()
        defer { f.clean() }
        let url = f.root.appendingPathComponent("state/status.json")
        let store = SignalStateStore(stateFileURL: url)
        _ = try store.applySessionSignal(.done, sessionID: "task", agent: "claude-code", lastEvent: "Stop",
                                         updatedAt: Date().addingTimeInterval(-35))
        XCTAssertTrue(store.readSnapshot().sessions.isEmpty)
        let reopened = SignalStateStore(stateFileURL: url)
        for _ in 0..<2 {
            let late = try reopened.applySessionSignal(.subagentStop, sessionID: "task",
                                                       agent: "claude-code", lastEvent: "SubagentStop")
            XCTAssertEqual(late.aggregate.displayState, .ready)
        }
        let nextTurn = try reopened.applySessionSignal(.working, sessionID: "task", agent: "claude-code",
                                                       lastEvent: "UserPromptSubmit")
        XCTAssertEqual(nextTurn.aggregate.displayState, .active)
    }

    func testRootAccountIDIsSentToBothQuotaEndpoints() async throws {
        let f = try Fixture()
        defer {
            f.clean()
            CodexRateLimitFetcherURLProtocol.handler = nil
        }
        try Data(#"{"account_id":"example","tokens":{"access_token":"fixture"}}"#.utf8).write(to: f.auth)
        XCTAssertEqual(try f.manager.currentAccount().accountID, "example")
        let recorder = URLRequestRecorder()
        let fetch = fetcher(f, recorder: recorder)
        _ = try await fetch.fetchUsageStatus(route: .oauthAPI)
        _ = try await fetch.fetchRateLimitResetCredits()
        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertTrue(recorder.requests.allSatisfy { $0.value(forHTTPHeaderField: "ChatGPT-Account-ID") == "example" })
    }

    func testMalformedNumericFieldsDoNotDiscardValidNeighbors() throws {
        for invalid in [#""NaN""#, #""Infinity""#, #""-Inf""#, "1e100", "-1", "1.5", "true"] {
            let line = #"{"timestamp":"2026-12-01T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"model_context_window":\#(invalid),"last_token_usage":{"input_tokens":\#(invalid),"output_tokens":7}}}}"#
            let usage = try XCTUnwrap(CodexDesktopSessionParser.tokenActivityRecord(from: line)?.lastUsage)
            XCTAssertNil(usage.inputTokens)
            XCTAssertNil(usage.contextWindowTokens)
            XCTAssertEqual(usage.effectiveTotalTokens, 7)
            let body = #"{"limit":100,"used":20,"resets_at":\#(invalid)}"#
            let credit = try JSONDecoder().decode(CodexUsageResponse.SpendControlLimitSnapshot.self,
                                                  from: Data(body.utf8)).creditStatus(updatedAt: Date())
            XCTAssertEqual(credit?.remaining, 80)
            XCTAssertNil(credit?.resetsAt)
        }
        XCTAssertNil(AgentTokenUsage(inputTokens: .max, outputTokens: 1).effectiveTotalTokens)
    }
}
