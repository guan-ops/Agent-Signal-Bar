import Foundation
import XCTest
@testable import AgentSignalLight

final class ClaudeParityTests: XCTestCase {
    func testClaudeProjectHeaderSkipsOtherSessionsAndInvalidPaths() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("claude-project-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let records = [
            "", "{truncated",
            #"{"sessionId":"other","cwd":"/another/project"}"#,
            #"{"sessionId":"target","cwd":"relative/path"}"#,
            #"{"sessionId":"target","cwd":"/bad\u0000path"}"#,
            #"{"session_id":"target","cwd":"/project/中文/../work folder"}"#,
            #"{"sessionId":"target","cwd":"/late"}"#
        ]
        try Data(records.joined(separator: "\r\n").utf8).write(to: file)
        XCTAssertEqual(ClaudeProjectHeader.read(file.path, "target"), "/project/work folder")
        XCTAssertEqual(ClaudeProjectHeader.read(file.path, nil), "/another/project")
        XCTAssertNil(ClaudeProjectHeader.read(file.path, "absent"))
    }

    func testClaudeHistorySnapshotGroupsNestedSessionProjectsOnColdAndWarmReads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-projects-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        // Lower-priority IDs deliberately refer to a later session in the same file.
        let cases: [(id: String, fields: [String: Any], tokens: Int)] = [
            ("top", ["sessionId": "top", "session_id": "snake", "metadata": ["sessionId": "meta"]], 10),
            ("snake", ["session_id": "snake", "metadata": ["sessionId": "meta"]], 20),
            ("meta", ["metadata": ["sessionId": "meta"]], 30),
            ("inner", [:], 40)
        ]
        var data = Data(" \r\n\r\n".utf8)
        for item in cases {
            var record = item.fields
            record["type"] = "assistant"
            record["timestamp"] = timestamp
            record["cwd"] = "/fixture/\(item.id)"
            record["requestId"] = item.id
            record["message"] = ["id": item.id, "model": "claude-sonnet-4-6",
                                 "metadata": ["sessionId": "inner"], "usage": ["input_tokens": item.tokens]] as [String: Any]
            data.append(try JSONSerialization.data(withJSONObject: record))
            data.append(contentsOf: [13, 10])
        }
        try data.write(to: projects.appendingPathComponent("mixed.jsonl"))
        for _ in 0..<2 {
            let snapshot = try ClaudeSupportModel.scanHistorySnapshot(roots: [projects], cacheRoot: cache, now: now)
            XCTAssertEqual(snapshot.report.summary?.totalTokens, 100)
            let details = try XCTUnwrap(snapshot.details)
            XCTAssertEqual(details.sessions.count, cases.count)
            XCTAssertEqual(details.projects.count, cases.count)
            for item in cases {
                let session = try XCTUnwrap(details.sessions.first { $0.id == item.id })
                XCTAssertEqual(session.projectPath, "/fixture/\(item.id)")
                XCTAssertEqual(session.totalTokens, item.tokens)
                XCTAssertEqual(details.projects.first { $0.path == session.projectPath }?.totalTokens, item.tokens)
            }
        }
    }

    func testClaudeAnonymousProjectIsolationAndBlankIDCacheRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-anonymous-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let file = projects.appendingPathComponent("mixed.jsonl")
        let now = Date()
        let stamp = ISO8601DateFormatter().string(from: now)
        let records = """
        {"type":"assistant","timestamp":"\(stamp)","sessionId":"one","cwd":"/fixture/A","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100}}}
        {"type":"assistant","timestamp":"\(stamp)","cwd":"/fixture/B","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":200}}}
        {"type":"assistant","timestamp":"\(stamp)","sessionId":"   ","metadata":{"sessionId":"two"},"cwd":"/fixture/D","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":300}}}
        """ + "\n"
        func verify(_ anonymous: String?) throws {
            let result = try ClaudeSupportModel.scanHistorySnapshot(roots: [projects], cacheRoot: cache, now: now)
            let sessions = try XCTUnwrap(result.details?.sessions)
            XCTAssertEqual(result.report.summary?.totalTokens, 600)
            XCTAssertEqual(sessions.count, 3)
            XCTAssertEqual(sessions.first { $0.id == "one" }?.projectPath, "/fixture/A")
            XCTAssertEqual(sessions.first { $0.id == "two" }?.projectPath, "/fixture/D")
            let row = try XCTUnwrap(sessions.first { $0.id.hasSuffix("/mixed.jsonl") })
            XCTAssertEqual(row.projectPath, anonymous)
            XCTAssertEqual(row.totalTokens, 200)
        }
        try Data(records.utf8).write(to: file)
        XCTAssertEqual(ClaudeProjectHeader.read(file.path, nil), "/fixture/A")
        try verify("/fixture/B")
        try verify("/fixture/B")

        // Recreate an older, metadata-matching disk cache with a blank ID.
        let url = CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: cache)
        let current = try String(contentsOf: url, encoding: .utf8)
        let legacy = current.replacingOccurrences(of: #""sessionId":"two""#, with: #""sessionId":"   ""#)
        XCTAssertNotEqual(legacy, current)
        var oldCache = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(legacy.utf8)) as? [String: Any])
        XCTAssertEqual(oldCache.removeValue(forKey: "claudeSessionIdentityVersion") as? Int, 1)
        try JSONSerialization.data(withJSONObject: oldCache).write(to: url)
        try verify("/fixture/B")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(#""sessionId":"two""#))

        try Data(records.replacingOccurrences(of: "/fixture/B", with: "/fixture/C").utf8).write(to: file)
        try verify("/fixture/C")
        try verify("/fixture/C")
        try Data(records.replacingOccurrences(of: "/fixture/B", with: "relative").utf8).write(to: file)
        try verify(nil)
        XCTAssertEqual(ClaudeProjectHeader.sessionID(in: ["sessionId": " keep ", "session_id": "x"]), " keep ")
        XCTAssertEqual(ClaudeProjectHeader.sessionID(in: ["sessionId": "", "session_id": " \t",
            "metadata": ["sessionId": "\n"], "message": ["metadata": ["sessionId": "nested"]]]), "nested")
    }

    func testClaudeProjectHeaderAcceptsUnterminatedLastRecordOnlyInsideReadLimit() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("claude-limit-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let tail = Data(#"{"sessionId":"target","cwd":"/project/end"}"#.utf8)
        let padding = Data(repeating: 32, count: 65_536 - tail.count - 1)
        try (padding + Data([10]) + tail).write(to: file)
        XCTAssertEqual(ClaudeProjectHeader.read(file.path, "target"), "/project/end")
        try (padding + Data([32, 10]) + tail).write(to: file)
        XCTAssertNil(ClaudeProjectHeader.read(file.path, "target"))
        try Data().write(to: file)
        XCTAssertNil(ClaudeProjectHeader.read(file.path, nil))
    }

    func testLocalizedUsageLabelsDoNotUseLayoutAsLanguageOrLightThemeAsEffect() {
        let names: [AppLanguage: String] = [
            .zhHans: "用量", .zhHant: "用量", .english: "Usage", .japanese: "使用量",
            .korean: "사용량", .spanish: "Uso", .french: "Consommation", .german: "Nutzung", .portuguese: "Uso"
        ]
        for (language, name) in names {
            XCTAssertEqual(language.localizedText("用量", "Usage"), name)
            XCTAssertNotEqual(language.localizedText("灯效", "Effects"), language.localizedText("浅色", "Light"))
            if language != .english {
                XCTAssertNotEqual(language.localizedText("今日 · 本机", "Today · This Mac"), "Today · This Mac")
                XCTAssertNotEqual(language.localizedText("近 30 天", "Last 30 days"), "Last 30 days")
            }
        }
        XCTAssertEqual(AppLanguage.korean.localizedText("今日 · 本机", "Today · This Mac"), "오늘 · 이 Mac")
    }

    func testHistoryRefreshSeesAppendRewriteAndRemovalWithinOneSecond() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("asb-claude-fresh-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let log = projects.appendingPathComponent("session.jsonl")
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        func row(_ id: Int, _ input: Int) -> Data {
            let text = """
            {"type": "assistant","timestamp":"\(timestamp)","sessionId":"fixture","requestId":"r\(id)","message":{"id":"m\(id)","model":"claude-sonnet-4-6","usage":{"input_tokens":\(input),"output_tokens":20}}}
            """
            return Data((text + "\n").utf8)
        }
        func tokens() throws -> Int {
            try ClaudeSupportModel.scanHistory(roots: [projects], cacheRoot: cache, now: now).summary?.totalTokens ?? 0
        }
        try row(1, 100).write(to: log)
        XCTAssertEqual(try tokens(), 120)
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: row(2, 200))
        try handle.close()
        XCTAssertEqual(try tokens(), 340)
        try row(1, 300).write(to: log, options: .atomic)
        XCTAssertEqual(try tokens(), 320)
        try FileManager.default.removeItem(at: log)
        XCTAssertEqual(try tokens(), 0)
    }

    func testHistoryAcceptsJSONWhitespaceAndRebuildsLegacyEmptyCache() throws {
        let root = URL(fileURLWithPath: "/private/tmp/claude-whitespace-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let cacheRoot = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: now)
        let rows = [":", ": ", " \t: \t"].enumerated().map { index, separator in
            """
            {"type"\(separator)"assistant","timestamp":"\(timestamp)","sessionId":"fixture","requestId":"r\(index)","message":{"id":"m\(index)","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":20}}}
            """
        }
        let nonAssistant = rows[0].replacingOccurrences(of: "\"type\":\"assistant\"", with: "\"type\":\"user\"")
        try (rows.joined(separator: "\n") + "\n" + nonAssistant + "\n").write(
            to: projects.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        let oldCache = cacheRoot.appendingPathComponent("cost-usage/claude-v4.json")
        try FileManager.default.createDirectory(at: oldCache.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacyData = try JSONEncoder().encode(CostUsageCache())
        try legacyData.write(to: oldCache)
        XCTAssertNotEqual(CostUsageCacheIO.cacheFileURL(provider: .claude, cacheRoot: cacheRoot), oldCache)
        for _ in 0..<2 {
            let report = try ClaudeSupportModel.scanHistory(roots: [projects], cacheRoot: cacheRoot, now: now)
            XCTAssertEqual(report.summary?.totalTokens, 360)
        }
        XCTAssertEqual(try Data(contentsOf: oldCache), legacyData)
    }

    func testInformationalRuntimeRecordsDoNotMakeAReadyHookLookBroken() throws {
        let summary = try XCTUnwrap(HookConnectionSummary.parse("""
        [dry-run] Claude Code: already configured
          file: /fixture/settings.json
        [info] Claude Code CLI: /fixture/.local/bin/claude
        [info] Claude Desktop: running
          note: presence alone is not a hook event
        """))
        XCTAssertTrue(summary.isReady)
        XCTAssertEqual(summary.items.count, 1)
        XCTAssertEqual(summary.items.first?.name, "Claude Code")
        XCTAssertTrue(summary.diagnostics.isEmpty)
    }

    private func entry(_ date: String, tokens: Int = 10, cost: Double? = 1,
                       breakdowns: [CostUsageDailyReport.ModelBreakdown]? = nil) -> CostUsageDailyReport.Entry {
        .init(date: date, inputTokens: tokens, outputTokens: 0, totalTokens: tokens,
              costUSD: cost, modelsUsed: nil, modelBreakdowns: breakdowns)
    }

    func testThirtyCalendarDaysAcrossDSTAndScopeBoundaries() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 12))!
        let summary = ClaudeHistorySummary(days: [entry("2026-09-01", tokens: 999), entry("2026-09-02"),
            entry("2026-10-01", tokens: 20), entry("2026-10-02", tokens: 888)], updatedAt: now, now: now, calendar: calendar)
        XCTAssertEqual(summary.chartDays.count, 30)
        XCTAssertEqual(summary.month.tokens, 30)
        XCTAssertEqual(summary.today.tokens, 20)
        XCTAssertEqual(summary.entries.map(\.date), ["2026-09-02", "2026-10-01"])
        XCTAssertEqual(summary.chartDays.reduce(0) { $0 + $1.totalTokens }, 30)
        XCTAssertEqual(summary.chartDays.first?.day, calendar.date(from: DateComponents(year: 2026, month: 9, day: 2)))
    }

    func testUnscannedUnknownPartialAndScannedEmptyAreDistinct() {
        let now = Date()
        let key = CostUsageLocalDay.key(from: now)
        let unscanned = ClaudeHistorySummary(days: [], updatedAt: nil, now: now)
        XCTAssertNil(unscanned.today.tokens)
        XCTAssertNil(unscanned.month.costUSD)
        let empty = ClaudeHistorySummary(days: [], updatedAt: now, now: now)
        XCTAssertEqual(empty.today.tokens, 0)
        XCTAssertEqual(empty.month.costUSD, 0)
        let partial = ClaudeHistorySummary(days: [entry(key, tokens: 30, cost: 2, breakdowns: [
            .init(modelName: "known", costUSD: 2, totalTokens: 10),
            .init(modelName: "unknown", costUSD: nil, totalTokens: 20)
        ])], updatedAt: now, now: now)
        XCTAssertEqual(partial.month.costUSD, 2)
        XCTAssertTrue(partial.month.hasUnpricedUsage)
        XCTAssertEqual(partial.chartDays.last?.modelTokenTotals, ["known": 10, "unknown": 20])
        let unknown = ClaudeHistorySummary(days: [entry(key, cost: nil)], updatedAt: now, now: now)
        XCTAssertNil(unknown.month.costUSD)
        XCTAssertTrue(unknown.today.hasUnpricedUsage)
    }

    func testRootDiscoveryFindsDesktopAndSwapAndKeepsCustomProfileLiteral() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("claude-roots-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions/org/session/.claude/projects")
        let swap = home.appendingPathComponent(".claude-swap-backup/sessions/1-fixture/projects")
        for url in [desktop, swap] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let roots = ClaudeHistoryRoots.projects(environment: [:], home: home)
        XCTAssertTrue(roots.contains { $0.path == desktop.path })
        XCTAssertTrue(roots.contains { $0.path == swap.path })
        let profile = home.appendingPathComponent("profile, with spaces")
        XCTAssertEqual(ClaudeHistoryRoots.projects(environment: ["CLAUDE_CONFIG_DIR": profile.path], home: home).map(\.path),
                       [profile.appendingPathComponent("projects").path])
        // A Desktop symlink must not escape into another directory tree.
        let outside = home.appendingPathComponent("outside/.claude/projects")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = home.appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions/linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home.appendingPathComponent("outside"))
        XCTAssertFalse(ClaudeHistoryRoots.projects(environment: [:], home: home).contains { $0.path.contains("linked") })
    }

    func testDetailsReconcileDuplicateRequestsAndSeparateCacheTokens() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-details-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let parent = projects.appendingPathComponent("fixture")
        let subagent = parent.appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: subagent, withIntermediateDirectories: true)
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        let record = "{\"type\":\"assistant\",\"timestamp\":\"\(timestamp)\",\"cwd\":\"/fixture/project\",\"sessionId\":\"fixture-session\",\"requestId\":\"r1\",\"message\":{\"id\":\"m1\",\"model\":\"claude-sonnet-4-5-20250929\",\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":200,\"cache_creation_input_tokens\":300,\"output_tokens\":50}}}\n"
        try record.write(to: parent.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        try record.write(to: subagent.appendingPathComponent("copy.jsonl"), atomically: true, encoding: .utf8)
        let cacheRoot = root.appendingPathComponent("cache")
        let report = try ClaudeSupportModel.scanHistory(roots: [projects], cacheRoot: cacheRoot, now: now)
        let cache = try CostUsageCacheIO.loadRequired(provider: .claude, cacheRoot: cacheRoot)
        let details = try CostUsageScanner.buildClaudeUsageDetails(cache: cache, now: now, modelsDevCacheRoot: cacheRoot)
        XCTAssertEqual(details.sessions.count, 1)
        let session = try XCTUnwrap(details.sessions.first)
        XCTAssertEqual(session.totalTokens, report.summary?.totalTokens)
        XCTAssertEqual(session.totalTokens, 650)
        XCTAssertEqual(session.inputTokens, 100)
        XCTAssertEqual(session.cachedTokens, 200)
        XCTAssertEqual(session.cacheCreationTokens, 300)
        XCTAssertEqual(session.outputTokens, 50)
        XCTAssertEqual(session.projectPath, "/fixture/project")
        XCTAssertEqual(session.costUSD, report.summary?.totalCostUSD)
        XCTAssertEqual(details.projects.first?.sessionCount, 1)
        XCTAssertThrowsError(try CostUsageScanner.buildClaudeUsageDetails(cache: cache, now: now,
            modelsDevCacheRoot: cacheRoot, checkCancellation: { throw CancellationError() })) {
                XCTAssertTrue($0 is CancellationError)
            }
    }

    @MainActor
    func testHistoryCompletesWhileNetworkQuotaIsStillWaiting() async throws {
        let suite = "claude-independent-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "claude.credentialConsent")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let networkStarted = expectation(description: "network started")
        let service = ClaudeUsageService { request in
            if request.url?.lastPathComponent == "usage" {
                networkStarted.fulfill()
                for await _ in gate.stream { break }
            }
            return (Data(#"{"five_hour":{"utilization":20}}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let model = ClaudeSupportModel(defaults: defaults, service: service,
            readCredentials: { _ in .init(accessToken: "fixture", expiresAt: nil, plan: "pro") },
            historyLoader: { _ in .init(data: [], summary: nil) })
        model.refresh(force: true)
        await fulfillment(of: [networkStarted], timeout: 2)
        for _ in 0..<100 where model.historyUpdatedAt == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.historyUpdatedAt)
        XCTAssertFalse(model.isHistoryScanning)
        XCTAssertTrue(model.isRefreshing)
        XCTAssertNil(model.snapshot)
        gate.continuation.finish()
        for _ in 0..<100 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.snapshot)
        XCTAssertFalse(model.isRefreshing)
    }
}
