import Foundation
import XCTest
@testable import AgentSignalLight

@MainActor
final class ClaudeHistoryCancellationTests: XCTestCase {
    private struct DeferredLogFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-deferred-\(UUID())")
        let now = Date()
        var projects: URL { root.appendingPathComponent("projects") }
        var cache: URL { root.appendingPathComponent("cache") }
        var cacheFile: URL { CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: cache) }
        var blocked: URL { projects.appendingPathComponent("blocked.jsonl") }
        var active: URL { projects.appendingPathComponent("active.jsonl") }

        init() throws { try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true) }
        func remove() { try? FileManager.default.removeItem(at: root) }

        func row(_ session: String, _ input: Int?, newline: Bool = false) -> Data {
            let timestamp = ISO8601DateFormatter().string(from: now)
            let prefix = """
            {"type":"assistant","timestamp":"\(timestamp)","sessionId":"\(session)","requestId":"r-\(session)","message":{"id":"m-\(session)","model":"claude-sonnet-4-6","usage":{"input_tokens":
            """
            let tail = input.map { "\($0),\"output_tokens\":0}}}" } ?? ""
            return Data((prefix + tail + (newline ? "\n" : "")).utf8)
        }

        func scan() throws -> (report: CostUsageDailyReport, details: CodexUsageDetails?, deferred: Int) {
            var deferred = -1
            let snapshot = try ClaudeSupportModel.scanHistorySnapshot(
                roots: [projects], cacheRoot: cache, now: now, acceptingDeferredFiles: { deferred = $0 })
            return (snapshot.report, snapshot.details, deferred)
        }
    }

    func testStreamedClaudeResponseMovesToItsFinalLocalDayEvenWithAnUnfinishedNextRecord() throws {
        let f = try DeferredLogFixture()
        defer { f.remove() }
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: f.now)
        let before = midnight.addingTimeInterval(-30)
        let after = midnight.addingTimeInterval(30)
        func chunk(_ instant: Date, _ output: Int) -> String {
            let time = ISO8601DateFormatter().string(from: instant)
            return """
            {"type":"assistant","timestamp":"\(time)","sessionId":"s","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":\(output)}}}
            """ + "\n"
        }
        let early = chunk(before, 10)
        let final = early + chunk(after, 50)
        func read(_ clock: Date, pending: Int) throws -> CostUsageDailyReport {
            var count = -1
            let snapshot = try ClaudeSupportModel.scanHistorySnapshot(roots: [f.projects], cacheRoot: f.cache,
                now: clock, acceptingDeferredFiles: { count = $0 })
            XCTAssertEqual(count, pending)
            XCTAssertEqual(snapshot.details?.sessions.count, 1)
            return snapshot.report
        }
        try Data(early.utf8).write(to: f.active)
        XCTAssertEqual(try read(before, pending: 0).summary?.totalTokens, 110)
        for pending in [1, 1, 0] {
            let tail = pending == 1 ? #"{"message":{"usage":{"input_tokens":"# : ""
            try Data((final + tail).utf8).write(to: f.active)
            let report = try read(after, pending: pending)
            XCTAssertEqual(report.data.map(\.date), [CostUsageLocalDay.key(from: after, calendar: calendar)])
            XCTAssertEqual(report.data.first?.requestCount, 1)
            XCTAssertEqual(report.data.first?.modelBreakdowns?.first?.requestCount, 1)
            XCTAssertEqual(report.summary?.totalTokens, 150)
            XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 0.00105, accuracy: 1e-10)
        }
    }

    func testUnfinishedRewriteCannotRollBackAConfirmedClaudeResponse() throws {
        for crossesMidnight in [false, true] {
            let f = try DeferredLogFixture()
            defer { f.remove() }
            let midnight = Calendar.current.startOfDay(for: f.now)
            let first = midnight.addingTimeInterval(-60)
            let final = midnight.addingTimeInterval(crossesMidnight ? 30 : -30)
            func chunk(_ date: Date, _ output: Int) -> String {
                let time = ISO8601DateFormatter().string(from: date)
                return """
                {"type":"assistant","timestamp":"\(time)","sessionId":"s","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":\(output)}}}
                """ + "\n"
            }
            let early = chunk(first, 5)
            let confirmed = early + chunk(final, 10)
            let tail = #"{"message":{"usage":{"input_tokens":"#
            try Data(confirmed.utf8).write(to: f.active)
            XCTAssertEqual(try f.scan().report.summary?.totalTokens, 110)
            let cache = try Data(contentsOf: f.cacheFile)
            // The count of deduplicated rows remains one, but the last
            // confirmed cumulative chunk disappeared during a rewrite.
            try Data((early + tail).utf8).write(to: f.active)
            XCTAssertThrowsError(try ClaudeSupportModel.scanHistory(roots: [f.projects], cacheRoot: f.cache, now: f.now)) {
                XCTAssertTrue(CostUsageScanner.isClaudeSourceChanging($0))
            }
            XCTAssertEqual(try Data(contentsOf: f.cacheFile), cache)
            let held = try f.scan()
            XCTAssertEqual(held.deferred, 1)
            XCTAssertEqual(held.report.data.map(\.date), [CostUsageLocalDay.key(from: final)])
            XCTAssertEqual(held.report.data.first?.requestCount, 1)
            XCTAssertEqual(held.report.data.first?.modelBreakdowns?.first?.requestCount, 1)
            XCTAssertEqual(held.report.summary?.totalTokens, 110)
            XCTAssertEqual(held.details?.sessions.map(\.totalTokens), [110])
            XCTAssertEqual(try XCTUnwrap(held.report.summary?.totalCostUSD), 0.00045, accuracy: 1e-10)
            XCTAssertEqual(try Data(contentsOf: f.cacheFile), cache)
            // A finished correction is authoritative, even when smaller.
            try Data(early.utf8).write(to: f.active)
            let complete = try f.scan()
            XCTAssertEqual(complete.deferred, 0)
            XCTAssertEqual(complete.report.summary?.totalTokens, 105)
        }
    }

    func testUnkeyedClaudeRowsCannotBeReplacedByAnEqualCountDuringAnInterruptedRewrite() throws {
        let f = try DeferredLogFixture()
        defer { f.remove() }
        let stamp = ISO8601DateFormatter().string(from: f.now)
        func record(_ output: Int) -> String {
            """
            {"type":"assistant","timestamp":"\(stamp)","sessionId":"anon","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":\(output)}}}
            """ + "\n"
        }
        let fragment = #"{"type":"assistant","message":{"usage":{"input_tokens":"#
        try Data(record(10).utf8).write(to: f.active)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 110)
        try Data((record(5) + fragment).utf8).write(to: f.active)
        let held = try f.scan()
        XCTAssertEqual(held.deferred, 1)
        XCTAssertEqual(held.report.summary?.totalTokens, 110)
        try Data((record(10) + record(5) + fragment).utf8).write(to: f.active)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 215)
        try Data(record(5).utf8).write(to: f.active)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 105)
    }

    func testClaudeCopiesUseLaterCumulativeOutputOnlyForMatchingPeers() throws {
        let f = try DeferredLogFixture()
        defer { f.remove() }
        let midnight = Calendar.current.startOfDay(for: f.now)
        let before = midnight.addingTimeInterval(-30)
        let after = midnight.addingTimeInterval(30)
        func chunk(_ date: Date, _ output: Int) -> String {
            let time = ISO8601DateFormatter().string(from: date)
            return """
            {"type":"assistant","timestamp":"\(time)","sessionId":"s","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":\(output)}}}
            """ + "\n"
        }
        let older = chunk(before, 5)
        let newer = chunk(after, 10)
        try Data(older.utf8).write(to: f.active)
        let first = try f.scan()
        XCTAssertEqual(first.report.summary?.totalTokens, 105)
        try Data(newer.utf8).write(to: f.blocked)
        for _ in 0..<2 {
            let result = try f.scan()
            XCTAssertEqual(result.report.data.map(\.date), [CostUsageLocalDay.key(from: after)])
            XCTAssertEqual(result.report.data.first?.requestCount, 1)
            XCTAssertEqual(result.report.data.first?.modelBreakdowns?.first?.requestCount, 1)
            XCTAssertEqual(result.report.summary?.totalTokens, 110)
            XCTAssertEqual(result.details?.sessions.map(\.totalTokens), [110])
            XCTAssertEqual(try XCTUnwrap(result.report.summary?.totalCostUSD), 0.00045, accuracy: 1e-10)
        }
        try Data(chunk(before, 20).utf8).write(to: f.blocked)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 120, "Equal timestamps permit cumulative growth")
        for copy in [
            chunk(before.addingTimeInterval(-1), 20), chunk(after, 4),
            newer.replacingOccurrences(of: #""sessionId":"s""#, with: #""sessionId":"other""#),
            newer.replacingOccurrences(of: "claude-sonnet-4-6", with: "claude-opus-4-6"),
            newer.replacingOccurrences(of: #""input_tokens":100"#, with: #""input_tokens":101"#),
            newer.replacingOccurrences(of: #""input_tokens":"#, with: #""speed":"fast","input_tokens":"#),
            newer.replacingOccurrences(of: #""input_tokens":"#, with: #""cache_read_input_tokens":7,"input_tokens":"#),
            newer.replacingOccurrences(of: #""input_tokens":"#, with: #""cache_creation_input_tokens":7,"input_tokens":"#),
            newer.replacingOccurrences(of: #""type":"assistant""#, with: #""type":"assistant","isSidechain":true"#)
        ] {
            try Data(copy.utf8).write(to: f.blocked)
            XCTAssertEqual(try f.scan().report.summary?.totalTokens, 105)
        }
        try FileManager.default.removeItem(at: f.blocked)
        let child = f.projects.appendingPathComponent("subagents/copy.jsonl")
        try FileManager.default.createDirectory(at: child.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(newer.utf8).write(to: child)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 105, "Parent keeps ownership")
    }

    func testUnfinishedClaudeRewriteRetainsOnlyThatFileWhileOtherSessionsAdvance() throws {
        let f = try DeferredLogFixture()
        defer { f.remove() }
        try f.row("active", 110).write(to: f.active)
        try f.row("blocked", 55).write(to: f.blocked)
        let first = try f.scan()
        XCTAssertEqual(first.deferred, 0)
        XCTAssertEqual(first.report.summary?.totalTokens, 165)
        let original = try Data(contentsOf: f.cacheFile)
        try f.row("blocked", nil).write(to: f.blocked)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 165)
        XCTAssertEqual(try Data(contentsOf: f.cacheFile), original, "An isolated unfinished rewrite keeps its old frontier")

        for active in [330, 770] {
            try f.row("active", active).write(to: f.active)
            let result = try f.scan()
            XCTAssertEqual(result.deferred, 1)
            XCTAssertEqual(result.report.summary?.totalTokens, active + 55)
            XCTAssertEqual(try XCTUnwrap(result.report.summary?.totalCostUSD), Double(active + 55) * 0.000003, accuracy: 1e-10)
            let sessions = try XCTUnwrap(result.details?.sessions)
            XCTAssertEqual(sessions.map(\.totalTokens).sorted(), [55, active])
            XCTAssertEqual(sessions.filter(\.hasUnpricedUsage).map(\.id), ["blocked"])
            XCTAssertEqual(try f.scan().deferred, 1)
            let committed = try Data(contentsOf: f.cacheFile)
            XCTAssertThrowsError(try ClaudeSupportModel.scanHistory(roots: [f.projects], cacheRoot: f.cache, now: f.now)) {
                XCTAssertTrue(CostUsageScanner.isClaudeSourceChanging($0))
            }
            XCTAssertEqual(try Data(contentsOf: f.cacheFile), committed)
        }
        try f.row("blocked", 55).write(to: f.blocked)
        let restored = try f.scan()
        XCTAssertEqual(restored.report.summary?.totalTokens, 825)
        XCTAssertEqual(restored.deferred, 0)
        XCTAssertEqual(restored.details?.sessions.filter(\.hasUnpricedUsage).count, 0)
    }

    func testClaudeColdStartDefersHalfLineWithoutInventingADayOrRequest() throws {
        let f = try DeferredLogFixture()
        defer { f.remove() }
        try f.row("blocked", nil, newline: true).write(to: f.blocked)
        let pending = try f.scan()
        XCTAssertEqual(pending.deferred, 1)
        let unavailable = ClaudeHistorySummary(days: pending.report.data, updatedAt: f.now, now: f.now, hasDeferredFiles: true)
        XCTAssertNil(unavailable.today.tokens)
        XCTAssertNil(unavailable.month.costUSD)
        XCTAssertTrue(unavailable.entries.isEmpty)
        XCTAssertEqual(unavailable.month.incompleteRequests, 0)

        try f.row("active", 990).write(to: f.active)
        for _ in 0..<2 {
            let result = try f.scan()
            XCTAssertEqual(result.deferred, 1)
            XCTAssertEqual(result.details?.sessions.map(\.id), ["active"])
            let summary = ClaudeHistorySummary(days: result.report.data, updatedAt: f.now, now: f.now, hasDeferredFiles: result.deferred > 0)
            XCTAssertEqual(summary.today.tokens, 990)
            XCTAssertEqual(summary.month.tokens, 990)
            XCTAssertTrue(summary.today.hasUnpricedUsage)
            XCTAssertTrue(summary.month.hasUnpricedUsage)
            XCTAssertEqual(summary.month.incompleteRequests, 0)
            XCTAssertEqual(try XCTUnwrap(summary.month.costUSD), 0.00297, accuracy: 1e-10)
        }
        try f.row("blocked", 55).write(to: f.blocked)
        let complete = try f.scan()
        XCTAssertEqual(complete.deferred, 0)
        XCTAssertEqual(complete.report.summary?.totalTokens, 1045)
        let summary = ClaudeHistorySummary(days: complete.report.data, updatedAt: f.now, now: f.now, hasDeferredFiles: complete.deferred > 0)
        XCTAssertFalse(summary.month.hasUnpricedUsage)
    }

    func testClaudeValidPrefixAndUnfinishedAppendRecoverWithoutDoubleCounting() throws {
        let f = try DeferredLogFixture()
        defer { f.remove() }
        let first = f.row("first", 90, newline: true)
        try (first + f.row("second", nil)).write(to: f.active)
        for _ in 0..<2 {
            let pending = try f.scan()
            XCTAssertEqual(pending.deferred, 1)
            XCTAssertEqual(pending.report.summary?.totalTokens, 90)
        }
        let final = first + f.row("second", 70)
        try final.write(to: f.active)
        for _ in 0..<2 {
            let complete = try f.scan()
            XCTAssertEqual(complete.deferred, 0)
            XCTAssertEqual(complete.report.summary?.totalTokens, 160)
            XCTAssertEqual(complete.details?.sessions.count, 2)
        }
    }

    func testClaudeDeferredFilesNeverMaskConcurrentRewritesCancellationOrIOErrors() throws {
        let f = try DeferredLogFixture()
        defer { f.remove() }
        try f.row("active", 110).write(to: f.active)
        try f.row("blocked", 55).write(to: f.blocked)
        _ = try f.scan()
        let original = try Data(contentsOf: f.cacheFile)
        try f.row("active", 330).write(to: f.active)
        try f.row("blocked", nil).write(to: f.blocked)
        var options = CostUsageScanner.Options(claudeProjectsRoots: [f.projects], cacheRoot: f.cache)
        options.refreshMinIntervalSeconds = 0
        var cancelled = false
        func attempt() throws {
            _ = try CostUsageScanner.loadClaudeDaily(provider: .claude, range: .init(since: f.now, until: f.now),
                now: f.now, options: options, output: .reportAndDetails,
                acceptingDeferredFiles: { _ in XCTFail("No partial result is safe") }, checkCancellation: {
                    if cancelled { throw CancellationError() }
                })
        }
        options.claudeFileBeforeSnapshotValidationHook = { url in
            if url.lastPathComponent == "blocked.jsonl" { cancelled = true }
        }
        XCTAssertThrowsError(try attempt()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: f.cacheFile), original)
        cancelled = false
        options.claudeFileBeforeSnapshotValidationHook = { url in
            if url.lastPathComponent == "blocked.jsonl" {
                do { try original.write(to: f.cacheFile, options: .atomic) }
                catch { XCTFail("Cache mutation failed: \(error)") }
            }
        }
        XCTAssertThrowsError(try attempt()) { XCTAssertTrue(CostUsageScanner.isClaudeSourceChanging($0)) }
        XCTAssertEqual(try Data(contentsOf: f.cacheFile), original)
        options.claudeFileBeforeSnapshotValidationHook = { url in
            if url.lastPathComponent == "blocked.jsonl" {
                do { try f.row("blocked", 60).write(to: f.blocked, options: .atomic) }
                catch { XCTFail("Fixture mutation failed: \(error)") }
            }
        }
        XCTAssertThrowsError(try attempt()) { XCTAssertTrue(CostUsageScanner.isClaudeSourceChanging($0)) }
        XCTAssertEqual(try Data(contentsOf: f.cacheFile), original)
        options.claudeFileBeforeSnapshotValidationHook = nil
        options.claudeProjectsRoots = [f.active]
        XCTAssertThrowsError(try attempt()) { XCTAssertFalse(CostUsageScanner.isClaudeSourceChanging($0)) }
        XCTAssertEqual(try Data(contentsOf: f.cacheFile), original)
    }

    func testSlowScanDoesNotDelayTheNextIsolatedWriteButRetainsBackoffForBursts() {
        func delay(_ proposal: Duration, saver: Bool = false, pending: Bool = false, failed: Bool = false) -> Duration {
            SessionHistoryWatcher.refreshDelay(proposed: proposal, lowPower: saver,
                                                changesDuringScan: pending, readFailed: failed)
        }
        for factor in [2, 3] {
            let slow = Duration.milliseconds(9037) * factor
            XCTAssertEqual(delay(slow), .seconds(1))
            XCTAssertEqual(delay(slow, pending: true), .seconds(15))
            XCTAssertEqual(delay(slow, saver: true), .seconds(15))
            XCTAssertEqual(delay(slow, failed: true), .seconds(15))
        }
        XCTAssertEqual(delay(.milliseconds(50)), .seconds(1))
        XCTAssertEqual(delay(.milliseconds(50), saver: true), .seconds(5))
        XCTAssertEqual(delay(.seconds(4), pending: true), .seconds(4))
        XCTAssertEqual(delay(.seconds(7), failed: true), .seconds(7))
    }

    func testLocalHistoryCanAdvanceWhileAnAccountRequestIsWaiting() async throws {
        let suite = "claude-slow-quota-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "claude.credentialConsent")
        let request = expectation(description: "isolated quota request started")
        let scans = HistoryLoadTracker()
        let model = ClaudeSupportModel(defaults: defaults, service: .init { _ in
            request.fulfill()
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        }, readCredentials: { _ in .init(accessToken: "fixture", expiresAt: nil, plan: nil) },
        historyLoader: { _ in
            _ = scans.begin()
            defer { scans.end() }
            return .init(data: [], summary: nil)
        })
        defer { model.isMonitoringPaused = true }
        model.refresh(force: true)
        await fulfillment(of: [request], timeout: 3)
        for _ in 0..<300 where model.historyUpdatedAt == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.historyUpdatedAt)
        XCTAssertTrue(model.isRefreshing)
        for _ in 0..<20 { model.historyFilesChanged() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(ProcessInfo.processInfo.isLowPowerModeEnabled ? 8 : 3))
        while scans.callCount < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(model.isRefreshing, "Local changes should not start or cancel any account request")
        XCTAssertEqual(scans.callCount, 2)
        XCTAssertEqual(scans.maximumActive, 1)
    }

    func testAppLowPowerSettingDefersLocalWritesButStillDeliversTheLastChange() async throws {
        let suite = "claude-low-power-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let scans = HistoryLoadTracker()
        let model = ClaudeSupportModel(defaults: defaults, historyLoader: { _ in
            _ = scans.begin(); defer { scans.end() }
            return .init(data: [], summary: nil)
        })
        // The switch can change after the support model has been created.
        defaults.set(true, forKey: "isLowPowerModeEnabled")
        model.refresh(force: true)
        for _ in 0..<500 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(scans.callCount, 1)
        for _ in 0..<20 { model.historyFilesChanged() }
        try await Task.sleep(for: .milliseconds(1800))
        XCTAssertEqual(scans.callCount, 1, "App power saving must also throttle Claude history")
        for _ in 0..<600 where scans.callCount < 2 || model.isHistoryScanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scans.callCount, 2)
        XCTAssertFalse(model.isHistoryScanning)
    }

    func testLocalWritesCoalesceWithoutRefreshingCredentialsAndPauseCancelsDelayedScan() async throws {
        let suite = "claude-local-change-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "claude.credentialConsent")
        let scans = HistoryLoadTracker()
        let reads = HistoryLoadTracker()
        let model = ClaudeSupportModel(defaults: defaults, readCredentials: { _ in
            _ = reads.begin(); defer { reads.end() }
            throw ClaudeSupportError.commandFailed
        }, historyLoader: { _ in
            _ = scans.begin(); defer { scans.end() }
            return .init(data: [], summary: nil)
        })
        model.refresh(force: true)
        for _ in 0..<500 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(scans.callCount, 1)
        let original = reads.callCount
        XCTAssertGreaterThan(original, 0)
        for _ in 0..<20 { model.historyFilesChanged() }
        for _ in 0..<800 where scans.callCount < 2 || model.isHistoryScanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scans.callCount, 2)
        XCTAssertEqual(reads.callCount, original)
        XCTAssertEqual(scans.maximumActive, 1)
        model.historyFilesChanged()
        model.isMonitoringPaused = true
        model.historyFilesChanged()
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(scans.callCount, 2)
        XCTAssertFalse(model.isHistoryScanning)
        model.isMonitoringPaused = false
        model.refresh()
        for _ in 0..<500 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(scans.callCount, 3)
    }

    func testWatchOnlyTheConfiguredClaudeProfile() {
        let home = URL(fileURLWithPath: "/tmp/fixture-home")
        let override = ["CLAUDE_CONFIG_DIR": "/tmp/Claude Test,Local"]
        let roots = ClaudeHistoryRoots.watchDirectories(environment: override, home: home)
        XCTAssertEqual(roots, ClaudeHistoryRoots.projects(environment: override, home: home))
        XCTAssertEqual(roots.map(\.path), ["/tmp/Claude Test,Local/projects"])
        let standard = ClaudeHistoryRoots.watchDirectories(environment: [:], home: home)
        XCTAssertEqual(standard.count, 5)
        XCTAssertTrue(standard.allSatisfy { $0.path.hasPrefix(home.path + "/") })
    }

    func testChangingSessionIsRetriedAndThenReportedAsSyncingNotUnreadable() async throws {
        let changing = NSError(domain: CostUsageScanner.claudeConsistencyErrorDomain, code: 3)
        let day = CostUsageDailyReport(data: [.init(date: "2026-11-16", inputTokens: 1, outputTokens: 1,
            totalTokens: 2, costUSD: nil, modelsUsed: [], modelBreakdowns: nil)], summary: nil)
        for (failures, expectedCalls) in [(1, 2), (Int.max, ClaudeSupportModel.historyChangeAttempts)] {
            let suite = "claude-history-change-\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let tracker = HistoryLoadTracker()
            let model = ClaudeSupportModel(defaults: defaults, historyLoader: { _ in
                let (call, _) = tracker.begin(); defer { tracker.end() }
                if call <= failures { throw changing }
                return day
            })
            model.refresh(force: true)
            for _ in 0..<300 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.isRefreshing)
            XCTAssertEqual(tracker.callCount, expectedCalls)
            if failures == 1 {
                XCTAssertNil(model.historyIssue)
                XCTAssertEqual(model.days.count, 1)
            } else {
                XCTAssertTrue(model.historyIssue?.contains("Syncing") == true, model.historyIssue ?? "nil")
                XCTAssertFalse(model.historyIssue?.contains("unavailable") == true)
            }
        }
    }

    func testOtherHistoryErrorsAreNotRetried() async throws {
        let suite = "claude-history-error-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracker = HistoryLoadTracker()
        let model = ClaudeSupportModel(defaults: defaults, historyLoader: { _ in
            _ = tracker.begin(); defer { tracker.end() }
            throw CocoaError(.fileReadNoPermission)
        })
        model.refresh(force: true)
        for _ in 0..<300 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(tracker.callCount, 1)
        XCTAssertTrue(model.historyIssue?.contains("unavailable") == true, model.historyIssue ?? "nil")
    }

    func testResetCancelsTheRunningHistoryLoader() async throws {
        let suite = "claude-history-cancellation-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = expectation(description: "scan started")
        let cancelled = expectation(description: "loader received cancellation")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let model = ClaudeSupportModel(defaults: defaults, historyLoader: { checkCancellation in
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else {
                throw ClaudeSupportError.timedOut
            }
            do {
                try checkCancellation()
            } catch is CancellationError {
                cancelled.fulfill()
                throw CancellationError()
            }
            return .init(data: [], summary: nil)
        })
        model.refresh(force: true)
        await fulfillment(of: [started], timeout: 2)
        model.resetIdentity()
        release.signal()
        await fulfillment(of: [cancelled], timeout: 1)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertFalse(model.isHistoryScanning)
        XCTAssertNil(model.historyUpdatedAt)
        XCTAssertNil(model.historyIssue)
    }

    func testResetBeforeRefreshStartsDoesNotRestartHistoryProgress() async throws {
        let suite = "claude-history-pre-cancelled-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let unexpectedScan = expectation(description: "cancelled refresh must not scan")
        unexpectedScan.isInverted = true
        let model = ClaudeSupportModel(defaults: defaults, historyLoader: { _ in
            unexpectedScan.fulfill()
            return .init(data: [], summary: nil)
        })
        model.refresh(force: true)
        model.resetIdentity()
        await fulfillment(of: [unexpectedScan], timeout: 0.15)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertFalse(model.isHistoryScanning)
        XCTAssertNil(model.historyUpdatedAt)
    }

    func testResetAndRefreshNeverOverlapHistoryLoaders() async throws {
        let suite = "claude-history-serialization-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstStarted = expectation(description: "first scan started")
        let overlap = expectation(description: "new scan must wait for old scan")
        overlap.isInverted = true
        let finished = expectation(description: "both scans finished")
        finished.expectedFulfillmentCount = 2
        let releaseFirst = DispatchSemaphore(value: 0)
        defer { releaseFirst.signal() }
        let tracker = HistoryLoadTracker()
        let model = ClaudeSupportModel(defaults: defaults, historyLoader: { _ in
            let (index, active) = tracker.begin()
            defer { tracker.end(); finished.fulfill() }
            if active > 1 { overlap.fulfill() }
            if index == 1 {
                firstStarted.fulfill()
                guard releaseFirst.wait(timeout: .now() + 5) == .success else {
                    throw ClaudeSupportError.timedOut
                }
            }
            return .init(data: [], summary: nil)
        })

        model.refresh(force: true)
        await fulfillment(of: [firstStarted], timeout: 2)
        model.resetIdentity()
        model.refresh(force: true)
        await fulfillment(of: [overlap], timeout: 0.15)
        releaseFirst.signal()
        await fulfillment(of: [finished], timeout: 2)
        for _ in 0..<100 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(tracker.maximumActive, 1)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertNotNil(model.historyUpdatedAt)
        XCTAssertNil(model.historyIssue)
    }
}

private final class HistoryLoadTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var active = 0
    private var peak = 0

    func begin() -> (Int, Int) {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        active += 1
        peak = max(peak, active)
        return (calls, active)
    }

    func end() {
        lock.lock(); defer { lock.unlock() }
        active -= 1
    }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    var maximumActive: Int {
        lock.lock(); defer { lock.unlock() }
        return peak
    }
}
