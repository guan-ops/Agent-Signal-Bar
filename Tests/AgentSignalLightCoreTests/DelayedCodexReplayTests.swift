import Foundation
import XCTest
@testable import AgentSignalLight
@testable import AgentSignalLightCore

@MainActor
final class DelayedCodexReplayTests: XCTestCase {
    func testStateWritesUseOneNewestQuotaPerSessionAndPreserveTieOrder() {
        func update(_ session: String, _ second: Int, _ remaining: Int) -> CodexDesktopQuotaUpdate {
            .init(sessionID: session, agent: "codex-desktop", quota: .init(
                remainingPercent: Double(remaining), updatedAt: Date(timeIntervalSince1970: Double(second))))
        }
        let history = (0..<800).map { update("s\($0 % 8)", $0, $0 % 101) }
        XCTAssertEqual(MenuBarStatusModel.latestStateQuotaUpdates(history), Array(history.suffix(8)))
        let interleaved = [update("a", 4, 92), update("b", 4, 30), update("a", 3, 94),
                           update("c", 2, 95), update("a", 4, 91)]
        XCTAssertEqual(MenuBarStatusModel.latestStateQuotaUpdates(interleaved),
                       [interleaved[3], interleaved[1], interleaved[4]])
    }

    func testFirstPollAfterTruncationDoesNotAddHistoryToScannedTotal() async throws {
        try await checkFirstReplay(truncated: true)
    }

    func testFirstPollAfterAppendIncludesOnlyTheSuffix() async throws {
        try await checkFirstReplay(truncated: false)
    }

    private func checkFirstReplay(truncated: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("delayed-poll-\(UUID())")
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let domain = "delayed-poll-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: root) }
        defaults.set("off", forKey: "codexOpenAICookieMode")
        defaults.set("oauth-api", forKey: "codexUsageDataSource")
        defaults.set(true, forKey: "isCodexDesktopMonitoringEnabled")

        let id = "019e83ed-3f20-7000-9000-000000000019"
        let file = sessions.appendingPathComponent("rollout-2026-06-02T00-00-00-\(id).jsonl")
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-10))
        let meta = #"{"timestamp":"\#(stamp)","type":"session_meta","payload":{"id":"\#(id)","originator":"codex-tui","source":"cli"}}"#
        func event(_ total: Int, _ delta: Int) -> String {
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total),"output_tokens":0,"total_tokens":\#(total)},"last_token_usage":{"input_tokens":\#(delta),"output_tokens":0,"total_tokens":\#(delta)},"model_context_window":258400}}}"#
        }
        let prefix = [meta, event(60_000,60_000), event(113_772,53_772)].joined(separator:"\n") + "\n"
        let before = prefix + event(114_896,1_124) + "\n"
        try Data(before.utf8).write(to: file)
        func monitor() -> CodexDesktopActivityMonitor {
            CodexDesktopActivityMonitor(sessionsRootURL: sessions, environment: [:], homeDirectory: root,
                vsCodeLogRootURL: root.appendingPathComponent("absent"), replaysInitialHistory: true)
        }
        // An independent reader supplies exact old watermark bytes. The model's
        // monitor will not see this file until after its contents have changed.
        func watermark() throws -> CodexTokenActivityScanWatermark {
            let read = monitor().pollResult()
            XCTAssertTrue(read.rewrittenTokenSources.isEmpty)
            let item = try XCTUnwrap(read.quotaUpdates.last)
            let cursor = try XCTUnwrap(item.tokenObservationCursor)
            return .init(sessionID: id, sourceID: cursor.sourceID, sourceGeneration: cursor.sourceGeneration,
                endOffset: cursor.endOffset, lineFingerprint: cursor.lineFingerprint, eventTimestamp: item.quota.updatedAt,
                totalTokens: try XCTUnwrap(item.tokenActivityUsage?.effectiveTotalTokens),
                sourceStatFingerprint: cursor.sourceStatFingerprint, sourceChangeTimeNanoseconds: cursor.sourceChangeTimeNanoseconds)
        }
        let old = try watermark()
        XCTAssertEqual(old.totalTokens,114_896)
        let store = CodexAccountUsageSnapshotStore(fileURL: root.appendingPathComponent("usage.json"))
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: now))
        func days(_ today: Int) -> [CodexTokenActivityDay] {
            [.init(day: yesterday, totalTokens: 27_211_104), .init(day: now, totalTokens: today)]
        }
        store.storeDeviceTokenSnapshot(tokenUsage: nil, liveTokenCounters: [], liveTokenUsageScanCutoff: now,
            liveTokenScanWatermarks: [.init(sessionID: old.sessionID, sourceID: old.sourceID,
                sourceGeneration: old.sourceGeneration, sourceStatFingerprint: old.sourceStatFingerprint,
                sourceChangeTimeNanoseconds: old.sourceChangeTimeNanoseconds, endOffset: old.endOffset,
                lineFingerprint: old.lineFingerprint, eventTimestamp: old.eventTimestamp, totalTokens: old.totalTokens)],
            tokenActivityCacheVersion: CodexTokenActivityScanner.currentCacheVersion, tokenActivityDays: days(935_300))
        try await Task.sleep(for: .milliseconds(20))
        let handle = try FileHandle(forWritingTo: file)
        if truncated {
            try handle.truncate(atOffset: UInt64(prefix.utf8.count))
        } else {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((event(116_020,1_124) + "\n").utf8))
        }
        try handle.close()
        let latest = try watermark()
        XCTAssertEqual(latest.sourceGeneration, old.sourceGeneration)
        XCTAssertNotEqual(latest.sourceChangeTimeNanoseconds, old.sourceChangeTimeNanoseconds)
        XCTAssertEqual(latest.totalTokens, truncated ? 113_772 : 116_020)

        let scanner = DelayedReplayGate(result: .init(days: days(truncated ? 934_176 : 936_424), watermarks: [latest]))
        defer { scanner.release() }
        let model = MenuBarStatusModel(store: SignalStateStore(stateFileURL: root.appendingPathComponent("status.json")),
            userDefaults: defaults, startsMonitoring: false, codexDesktopActivityMonitor: monitor(),
            codexAccountManager: DelayedReplayEmptyAccounts(), codexUsageSnapshotStore: store,
            openAICookieStore: FileSecretStore(rootURL: root.appendingPathComponent("secrets")),
            codexTokenActivityScanner: scanner, performsAccountSwitchBackgroundRefreshes: false, nowProvider: { now })
        guard model.codexUsageRequiresLogin else { return XCTFail("Unexpected quota route") }
        XCTAssertEqual(model.tokenActivityDisplayTotal(for: .last30Days, now: now), 28_146_404)
        model.pollCodexDesktopActivity()
        for _ in 0..<300 where model.codexConnectionHealth == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.codexConnectionHealth?.recentFiles, 1)
        // The result cannot have been applied yet. An unfixed model adds the
        // entire replay to its old scan and briefly shows 28,260,176.
        XCTAssertEqual(model.tokenActivityDisplayTotal(for: .last30Days, now: now), truncated ? 28_146_404 : 28_147_528)
        XCTAssertEqual(model.tokenActivityDisplayTotal(for: .today, now: now), truncated ? 935_300 : 936_424)
        XCTAssertTrue(model.isTokenActivityLoading)
        scanner.release()
        for _ in 0..<300 where model.isTokenActivityLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isTokenActivityLoading)
        XCTAssertEqual(model.tokenActivityDisplayTotal(for: .last30Days, now: now), truncated ? 28_145_280 : 28_147_528)
        XCTAssertEqual(model.tokenActivityDisplayTotal(for: .today, now: now), truncated ? 934_176 : 936_424)
    }
}

@MainActor
final class CodexHistoryChangeTests: XCTestCase {
    @MainActor
    private final class Notifications {
        var count = 0
    }

    func testHistorySnapshotDoesNotTriggerAnotherScanButExternalAppendDoes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("history-watch-\(UUID())")
        let sessions = folder.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = sessions.appendingPathComponent("session.jsonl")
        try Data("{}\n".utf8).write(to: log)
        let notifications = Notifications()
        guard let watcher = SessionHistoryWatcher(roots: [sessions], changed: {
            Task { @MainActor in notifications.count += 1 }
        }) else { throw XCTSkip("The file event service is unavailable") }
        defer { withExtendedLifetime(watcher) {} }

        // Allow any initial directory notifications to settle. APFS reports
        // a clone against the source even though its contents are unchanged.
        try await Task.sleep(for: .milliseconds(800))
        let before = notifications.count
        let source = try FileHandle(forReadingFrom: log)
        defer { try? source.close() }
        let snapshot = folder.appendingPathComponent("snapshot.jsonl")
        guard fclonefileat(source.fileDescriptor, AT_FDCWD, snapshot.path, 0) == 0 else {
            throw XCTSkip("This volume does not support file cloning")
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(notifications.count, before, "Taking a private snapshot must not invalidate the log")

        // An external change can carry the same 'cloned' flag. It still
        // needs to invalidate history, even when it is the very next event.
        let writer = Process()
        let input = Pipe()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/tee")
        writer.arguments = ["-a", log.path]
        writer.standardInput = input
        writer.standardOutput = FileHandle.nullDevice
        let baseline = notifications.count
        try writer.run()
        try input.fileHandleForWriting.write(contentsOf: Data("{}\n".utf8))
        try input.fileHandleForWriting.close()
        writer.waitUntilExit()
        XCTAssertEqual(writer.terminationStatus, 0)
        for _ in 0..<200 where notifications.count == baseline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(notifications.count, baseline)
        XCTAssertEqual(try Data(contentsOf: log), Data("{}\n{}\n".utf8))
        XCTAssertEqual(try Data(contentsOf: snapshot), Data("{}\n".utf8))
    }

    func testWatchDirectoriesFollowTheScannerAndIncludeArchivedSessions() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-root-\(UUID())")
        let active = root.appendingPathComponent("sessions")
        let archive = root.appendingPathComponent("archived_sessions")
        let scanner = CodexTokenActivityScanner(selectedPath: root.path, environment: [:])
        let paths = scanner.historyWatchDirectories.map(\.path)
        XCTAssertTrue(paths.contains(active.path))
        XCTAssertTrue(paths.contains(archive.path))
        XCTAssertTrue(paths.contains(PiSessionCostScanner.defaultPiSessionsRoot().path))
        XCTAssertFalse(paths.contains(root.path))
        XCTAssertFalse(paths.contains(FileManager.default.homeDirectoryForCurrentUser.path))
        let explicit = CodexTokenActivityScanner(sessionRootURLs: [active], usesAgentSignalCostUsageScanner: false)
        XCTAssertEqual(explicit.historyWatchDirectories, [active])
        XCTAssertTrue(HistoryChangeScanner().historyWatchDirectories.isEmpty)
    }

    private func withModel(
        _ check: (MenuBarStatusModel, HistoryChangeScanner) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-change-\(UUID())")
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let domain = "codex-change-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let scanner = HistoryChangeScanner()
        defer {
            scanner.releaseFirst()
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(true, forKey: "isCodexDesktopMonitoringEnabled")
        defaults.set("off", forKey: "codexOpenAICookieMode")
        let model = MenuBarStatusModel(
            store: .init(stateFileURL: root.appendingPathComponent("status.json")),
            userDefaults: defaults,
            startsMonitoring: false,
            codexDesktopActivityMonitor: .init(sessionsRootURL: sessions, environment: [:], homeDirectory: root),
            codexAccountManager: DelayedReplayEmptyAccounts(),
            codexUsageSnapshotStore: .init(fileURL: root.appendingPathComponent("usage.json")),
            openAICookieStore: FileSecretStore(rootURL: root.appendingPathComponent("secrets")),
            codexTokenActivityScanner: scanner,
            performsAccountSwitchBackgroundRefreshes: false
        )
        try await check(model, scanner)
    }

    func testChangesDuringScanCoalesceAndAnEmptyScanClearsOldUsage() async throws {
        try await withModel { model, scanner in
            // The active scan has already read the file, but the file is
            // deleted before the first result is delivered to the main actor.
            model.refreshTokenActivityIfNeeded(force: true)
            for _ in 0..<400 where scanner.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(scanner.calls, 1)
            for _ in 0..<40 { model.codexHistoryFilesChanged() }
            scanner.releaseFirst()
            for _ in 0..<500 where scanner.calls < 2 || model.isTokenActivityLoading {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.tokenActivityDisplayTotal(for: .today), 0)
            XCTAssertEqual(model.tokenActivityDisplayTotal(for: .last30Days), 0)
            XCTAssertEqual(scanner.calls, 2)
            XCTAssertEqual(scanner.bootstraps, 1)
        }
    }

    func testBurstOfLocalChangesBypassesIdleCacheWithoutAnExtraTimerScan() async throws {
        try await withModel { model, scanner in
            scanner.releaseFirst()
            model.refreshTokenActivityIfNeeded(force: true)
            for _ in 0..<400 where model.isTokenActivityLoading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(model.tokenActivityDisplayTotal(for: .today), 123)
            model.refreshTokenActivityIfNeeded()
            XCTAssertFalse(model.isTokenActivityLoading)
            for _ in 0..<40 { model.codexHistoryFilesChanged() }
            for _ in 0..<400 where scanner.calls < 2 || model.isTokenActivityLoading {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(scanner.calls, 2)
            XCTAssertEqual(model.tokenActivityDisplayTotal(for: .today), 0)
            XCTAssertFalse(model.isCodexRateLimitFetchInFlight)
        }
    }

    func testPausingOrDisablingMonitoringCancelsQueuedFileChanges() async throws {
        for pause in [true, false] {
            try await withModel { model, scanner in
                scanner.releaseFirst()
                model.codexHistoryFilesChanged()
                if pause { model.setMonitoringPaused(true) }
                else { model.setCodexDesktopMonitoringEnabled(false) }
                model.codexHistoryFilesChanged()
                try await Task.sleep(for: .milliseconds(320))
                XCTAssertEqual(scanner.calls, 0)
                XCTAssertFalse(model.isTokenActivityLoading)
            }
        }
    }
}

private final class HistoryChangeScanner: CodexTokenActivityScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var cachedReads = 0
    private let gate = DispatchSemaphore(value: 0)
    var calls: Int { lock.withLock { reads } }
    var bootstraps: Int { lock.withLock { cachedReads } }
    func releaseFirst() { gate.signal() }
    func cachedDailyActivity(now: Date, days: Int) -> [CodexTokenActivityDay]? {
        lock.withLock { cachedReads += 1 }
        return nil
    }
    func scanDailyActivity(now: Date, days: Int, progress: (([CodexTokenActivityDay]) -> Void)?) -> [CodexTokenActivityDay] {
        let index = lock.withLock { reads += 1; return reads }
        guard index == 1 else { return [] }
        _ = gate.wait(timeout: .now() + 5)
        return [.init(day: now, totalTokens: 123)]
    }
}

private final class DelayedReplayGate: CodexTokenActivityScanning, @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    let result: CodexTokenActivityScanResult
    init(result: CodexTokenActivityScanResult) { self.result = result }
    func release() { gate.signal() }
    func cachedDailyActivity(now: Date, days: Int) -> [CodexTokenActivityDay]? { nil }
    func scanDailyActivity(now: Date, days: Int, progress: (([CodexTokenActivityDay]) -> Void)?) -> [CodexTokenActivityDay] { result.days }
    func scanDailyActivityResult(now: Date, days: Int, progress: (([CodexTokenActivityDay]) -> Void)?) -> CodexTokenActivityScanResult {
        _ = gate.wait(timeout: .now() + 5)
        return result
    }
}

private final class DelayedReplayEmptyAccounts: CodexAccountManaging, @unchecked Sendable {
    func loadState() throws -> CodexAccountState { .init(currentAccount: nil, savedAccounts: [], activeSavedAccountID: nil) }
    func loadMetadataState() throws -> CodexAccountState { try loadState() }
    func saveCurrentAccount(label: String?) throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func switchToAccount(id: UUID) throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func authenticateManagedAccount(timeout: TimeInterval) async throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func removeAccount(id: UUID) throws {}
    func refreshSavedCurrentAccountIfPossible() throws -> CodexAccountProfile? { nil }
}
