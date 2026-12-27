import Foundation
import SQLite3
import XCTest
import AgentSignalLightCore
@testable import AgentSignalLight

final class UsageScanRegressionTests: XCTestCase {
    func testTimestampFastPathAndFallbackMatchOriginalFormatterExactly() {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let samples = (0..<1000).map { String(format: "2026-12-24T12:34:56.%03dZ", $0) } + [
            "1970-01-01T00:00:00Z", "1999-12-31T23:59:59.999Z", "2000-02-29T00:00:00.001Z",
            "2024-02-29T23:59:59Z", "2100-02-29T00:00:00Z", "2026-04-31T12:34:56Z",
            "2026-09-27T00:00:00.123+12:00", "2026-04-05T23:59:59-08:30",
            "2026-12-24T12:34:56.1Z", "2026-12-24T12:34:56.123456Z", "2026-12-24T12:34:56.12xZ",
            "2026-12-24T24:00:00Z", "2016-12-31T23:59:60Z", "2026-00-00T00:00:00Z",
            "2026-12-24T12:34:56Ztrailing", "", "malformed"
        ]
        for value in samples {
            let expected = fractional.date(from: value) ?? plain.date(from: value)
            XCTAssertEqual(CostUsageScanner.dateFromTimestamp(value), expected, value)
        }
    }

    func testCodexAndClaudeWithholdInterruptedRewritesUntilCompleted() throws {
        for provider in [UsageProvider.codex, .claude] {
            let fixture = try Fixture(provider)
            defer { fixture.remove() }
            try fixture.write(fixture.line(100))
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, 100)
            let committed = try Data(contentsOf: fixture.cacheFile)
            let broken = fixture.partial(250)
            for suffix in ["", "\n"] {
                try fixture.write(broken + suffix)
                for force in [false, true] {
                    XCTAssertThrowsError(try fixture.scan(force: force)) { error in
                        XCTAssertEqual((error as NSError).code, 3, "\(provider): \(error)")
                        if provider == .claude { XCTAssertTrue(CostUsageScanner.isClaudeSourceChanging(error)) }
                    }
                    XCTAssertEqual(try Data(contentsOf: fixture.cacheFile), committed)
                }
            }
            // A completed last record without a newline is valid.
            try fixture.write(fixture.line(250))
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, 250)
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, 250)
        }
    }

    func testInterruptedRewritesBeforeTypeAreKnownRetainBothConfirmedEvents() throws {
        for provider in [UsageProvider.codex, .claude] {
            let fixture = try Fixture(provider)
            defer { fixture.remove() }
            let codex = provider == .codex
            let first = fixture.line(100) + "\n"
            try fixture.write(first + fixture.line(250) + "\n")
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, codex ? 250 : 350)
            let original = try Data(contentsOf: fixture.cacheFile)
            let padding = String(repeating: "x", count: 1024)
            let tails = [
                #"{"timestamp":"2026-12-24T12:34"#,
                codex ? #"{"payload":{"info":{"total_token_usage":{"input_tokens":"#
                    : #"{"message":{"id":"m300","model":"claude-sonnet-4-6","#,
                codex ? #"{"type":"event_msg","payload":{"info":{"total_token_usage":"#
                    : #"{"type":"assistant","message":{"id":"m300","#,
                #"{"id":"\#(padding)","note":"a } inside a string", "timestamp":"2026-12"#
            ]
            for tail in tails {
                for suffix in ["", "\n", "\r\n"] {
                    try fixture.write(first + tail + suffix)
                    for force in [false, true] {
                        XCTAssertThrowsError(try fixture.scan(force: force)) {
                            XCTAssertEqual(($0 as NSError).code, 3)
                        }
                        XCTAssertEqual(try Data(contentsOf: fixture.cacheFile), original)
                    }
                }
            }
            try fixture.write(first + fixture.line(300))
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, codex ? 300 : 400)
        }
    }

    func testUnfinishedAppendBadInteriorAndNonBillingTailDoNotBlockUpdates() throws {
        for provider in [UsageProvider.codex, .claude] {
            let fixture = try Fixture(provider)
            defer { fixture.remove() }
            try fixture.write(fixture.line(100) + "\n")
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, 100)
            let next = fixture.line(250)
            let prefix = fixture.partial(250)
            try fixture.append(prefix)
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, 100)
            try fixture.append(String(next.dropFirst(prefix.count)) + "\n")
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, provider == .codex ? 250 : 350)
            try fixture.write(prefix + "\n" + fixture.line(80))
            XCTAssertEqual(try fixture.scan().summary?.totalTokens, 80)
            try fixture.write(provider == .codex
                ? #"{"type":"response_item","payload":{"#
                : #"{"type":"assistant","message":{"content":"text"#)
            XCTAssertNil(try fixture.scan().summary?.totalTokens)
            try fixture.write("")
            XCTAssertNil(try fixture.scan().summary?.totalTokens)
        }
    }

    func testCodexMillisecondCutoffDefersJustTheFutureRecord() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        try fixture.write(fixture.line(100) + "\n" + fixture.line(250)
            .replacingOccurrences(of: ".001Z", with: ".002Z"))
        let instant = try XCTUnwrap(CostUsageScanner.dateFromTimestamp(Fixture.timestamp))
        XCTAssertEqual(try fixture.scan(now: instant).summary?.totalTokens, 100)
        let cache = try CostUsageCacheIO.loadRequired(provider: .codex, cacheRoot: fixture.cache)
        XCTAssertEqual(cache.files.values.first?.lastTokenEventTimestamp, instant)
        XCTAssertEqual(try fixture.scan().summary?.totalTokens, 250)
    }

    func testClaudeUsageAfterALargeMessageSurvivesAnAppendAndForcedScan() throws {
        for bodyBytes in [600 * 1024, 2 * 1024 * 1024] {
            let f = try Fixture(.claude)
            defer { f.remove() }
            let first = f.line(100, id: "m", model: "claude-sonnet-4-6", extra: #""output_tokens":10"#)
            let text = String(repeating: "x", count: bodyBytes)
            let final = first.replacingOccurrences(of: #""output_tokens":10"#, with: #""output_tokens":50"#)
                .replacingOccurrences(of: #""usage":"#, with: #""content":[{"text":"\#(text)"}],"usage":"#)
            try f.write(first + "\n")
            XCTAssertEqual(try f.scan().summary?.totalTokens, 110)
            try f.append(final)
            for force in [false, false, true] {
                let report = try f.scan(force: force)
                XCTAssertEqual(report.summary?.totalTokens, 150)
                XCTAssertEqual(report.data.first?.requestCount, 1)
                XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 0.00105, accuracy: 1e-10)
            }
            try f.write(first + "\n" + final.dropLast(4))
            XCTAssertThrowsError(try f.scan()) {
                XCTAssertTrue(CostUsageScanner.isClaudeSourceChanging($0))
            }
            try f.write(final + "\n")
            XCTAssertEqual(try f.scan().summary?.totalTokens, 150)
        }
    }

    func testOversizedClaudeRecordsFlagOnlyUnconfirmedUsageAndKeepCountingCompleteRows() throws {
        let f = try Fixture(.claude)
        defer { f.remove() }
        let large = String(repeating: "x", count: CostUsageScanner.claudeMaxLineBytes + 21)
        let payload = #""message":{"content":[{"type":"tool_result","text":"\"type\":\"assistant\"}\#(large)"}],"usage":{"input_tokens":500}}"#
        let user = "{" + payload + #","type":"user"}"#
        let response = "{" + payload + #","type":"assistant"}"#
        func read(_ pending: Int, _ tokens: Int) throws {
            var count = -1
            let snapshot = try ClaudeSupportModel.scanHistorySnapshot(
                roots: [f.logs], cacheRoot: f.cache, now: f.now, acceptingDeferredFiles: { count = $0 })
            XCTAssertEqual(count, pending)
            XCTAssertEqual(snapshot.report.summary?.totalTokens ?? 0, tokens)
            XCTAssertEqual(snapshot.details?.sessions.first?.hasUnpricedUsage, pending > 0)
        }
        try f.write(response + "\n" + f.line(100) + "\n")
        try read(1, 100)
        try read(1, 100)
        try f.append(f.line(250) + "\n")
        try read(1, 350)
        XCTAssertThrowsError(try ClaudeSupportModel.scanHistory(roots: [f.logs], cacheRoot: f.cache, now: f.now))
        try f.write(user + "\n" + f.line(100) + "\n")
        try read(0, 100)
        try f.write(response)
        try read(1, 100)
        try f.write(f.line(500))
        try read(0, 500)
    }

    func testEscapedCodexEventAndCounterNamesRemainBillableAndRespectCutoff() throws {
        let f = try Fixture(.codex)
        defer { f.remove() }
        let event = f.line(110).replacingOccurrences(of: "token_count", with: #"token\u005fcount"#)
        XCTAssertEqual(CodexDesktopSessionParser.tokenActivityRecord(from: event)?.totalUsage?.inputTokens, 110)
        let later = f.line(150)
            .replacingOccurrences(of: "input_tokens", with: #"in\u0070ut_tokens"#)
            .replacingOccurrences(of: "timestamp", with: #"tim\u0065stamp"#)
            .replacingOccurrences(of: ".001Z", with: ".002Z")
        try f.write(event + "\n" + later + "\n")
        let instant = try XCTUnwrap(CostUsageScanner.dateFromTimestamp(Fixture.timestamp))
        XCTAssertEqual(try f.scan(now: instant).summary?.totalTokens, 110)
        XCTAssertEqual(try f.scan().summary?.totalTokens, 150)
        XCTAssertEqual(try f.scan(force: true).summary?.totalTokens, 150)
    }

    func testClaudeLineLimitCountsJSONBytesWithoutWindowsLineEndings() throws {
        let f = try Fixture(.claude)
        defer { f.remove() }
        let start = #"{"message":{"content":""#
        let end = #"" ,"model":"claude-sonnet-4-6","usage":{"input_tokens":110}},"timestamp":"\#(Fixture.timestamp)","type":"assistant"}"#
        let padding = CostUsageScanner.claudeMaxLineBytes - start.utf8.count - end.utf8.count
        let payload = start + String(repeating: "x", count: padding) + end
        XCTAssertEqual(payload.utf8.count, CostUsageScanner.claudeMaxLineBytes)
        for ending in ["\r\n", "\n", ""] {
            try f.write(payload + ending)
            XCTAssertEqual(try f.scan(force: true).summary?.totalTokens, 110)
        }
    }

    func testEscapedClaudeKeysAndRolesAreDecodedBeforeAttributingUsage() throws {
        let f = try Fixture(.claude)
        defer { f.remove() }
        let line = #"{"ty\u0070e":"assista\u006et","timestamp":"\#(Fixture.timestamp)","message":{"model":"claude-sonnet-4-6","us\u0061ge":{"input_tokens":110}}}"#
        try f.write(line)
        XCTAssertEqual(try f.scan().summary?.totalTokens, 110)
        let body = String(repeating: "x", count: CostUsageScanner.claudeMaxLineBytes)
        let tooLarge = line.replacingOccurrences(of: #""model":"#, with: #""content":"\#(body)","model":"#)
        var pending = -1
        try f.write(tooLarge)
        let kept = try ClaudeSupportModel.scanHistorySnapshot(roots: [f.logs], cacheRoot: f.cache, now: f.now,
                                                             acceptingDeferredFiles: { pending = $0 })
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(kept.report.summary?.totalTokens, 110)
        try f.write(tooLarge.replacingOccurrences(of: #"assista\u006et"#, with: #"us\u0065r"#))
        let cleared = try ClaudeSupportModel.scanHistorySnapshot(roots: [f.logs], cacheRoot: f.cache, now: f.now,
                                                                acceptingDeferredFiles: { pending = $0 })
        XCTAssertEqual(pending, 0)
        XCTAssertNil(cleared.report.summary?.totalTokens)
    }

    func testClaudeFastAndCacheDurationsSurviveReloadAndSessionDetails() throws {
        let fixture = try Fixture(.claude)
        defer { fixture.remove() }
        let legacy = fixture.cacheFile.deletingLastPathComponent().appendingPathComponent("claude-v6.json")
        XCTAssertNotEqual(fixture.cacheFile, legacy)
        XCTAssertNotEqual(fixture.cacheFile.lastPathComponent, "claude-v7.json")
        XCTAssertNotEqual(fixture.cacheFile.lastPathComponent, "claude-v8.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = try JSONEncoder().encode(CostUsageCache())
        try old.write(to: legacy)
        let split = #""cache_creation":{"ephemeral_1h_input_tokens":200,"ephemeral_5m_input_tokens":800},"cache_read_input_tokens":5000,"output_tokens":50"#
        try fixture.write(fixture.line(100, id: "a", extra: #""speed":"fast","# + split) + "\n"
            + fixture.line(100, id: "b", extra: #""speed":"standard","cache_creation_input_tokens":1000,"# + split))
        for _ in 0..<2 {
            let report = try fixture.scan()
            XCTAssertEqual(report.summary?.totalTokens, 12_300)
            XCTAssertEqual(report.summary?.cacheCreationTokens, 2_000)
            XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 0.024, accuracy: 1e-10)
        }
        let cache = try CostUsageCacheIO.loadRequired(provider: .claude, cacheRoot: fixture.cache)
        let rows = try XCTUnwrap(cache.files.values.first?.claudeRows)
        XCTAssertEqual(rows.filter { $0.isFast == true }.count, 1)
        let details = try CostUsageScanner.buildClaudeUsageDetails(
            cache: cache, now: fixture.now, modelsDevCacheRoot: fixture.cache, projectPath: { _, _ in nil })
        XCTAssertEqual(try XCTUnwrap(details.sessions.first?.costUSD), 0.024, accuracy: 1e-10)
        XCTAssertEqual(try Data(contentsOf: legacy), old)
    }

    func testUnsupportedClaudeFastRatePreservesKnownSubtotalAndUnpricedTokens() throws {
        let fixture = try Fixture(.claude)
        defer { fixture.remove() }
        let model = "claude-sonnet-4-6"
        try fixture.write(fixture.line(100, id: "fast", model: model, extra: #""speed":"fast""#))
        let unknown = try fixture.scan()
        XCTAssertNil(unknown.summary?.totalCostUSD)
        XCTAssertEqual(unknown.summary?.totalTokens, 100)
        try fixture.append("\n" + fixture.line(200, id: "standard", model: model))
        let report = try fixture.scan()
        XCTAssertEqual(report.summary?.totalTokens, 300)
        XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 0.0006, accuracy: 1e-10)
        XCTAssertEqual(report.data.first?.modelBreakdowns?.first?.unpricedTokens, 100)
        XCTAssertTrue(report.data.contains(where: ClaudeHistorySummary.hasUnpricedUsage))
    }

    func testClaudeReconciliationPreservesHistoricalRatesOrderAndCancellation() throws {
        let fixture = try Fixture(.claude)
        defer { fixture.remove() }
        let before = "2026-03-12T23:59:59.999Z"
        let after = "2026-03-13T00:00:00.000Z"
        let now = Date(timeIntervalSince1970: 1_773_360_010)
        let old = fixture.line(210_000, id: "old", model: "claude-sonnet-4-6")
            .replacingOccurrences(of: Fixture.timestamp, with: before)
        let current = fixture.line(210_000, id: "current", model: "claude-sonnet-4-6")
            .replacingOccurrences(of: Fixture.timestamp, with: after)
        let separate = fixture.line(100, id: "other")
            .replacingOccurrences(of: Fixture.timestamp, with: "2026-03-13T00:00:01.000Z")
            .replacingOccurrences(of: "fixture", with: "other")
        let unkeyed = #"{"type":"assistant","timestamp":"\#(after)","sessionId":"fixture","message":{"model":"claude-opus-5-5","usage":{"input_tokens":5}}}"#
        try fixture.write([old, current, separate, unkeyed, unkeyed].joined(separator: "\n"))
        let subagent = fixture.logs.appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: subagent, withIntermediateDirectories: true)
        try old.replacingOccurrences(of: "210000", with: "999999")
            .write(to: subagent.appendingPathComponent("duplicate.jsonl"), atomically: true, encoding: .utf8)

        for _ in 0..<2 {
            let report = try fixture.scan(now: now, since: now.addingTimeInterval(-86_400))
            XCTAssertEqual(report.summary?.totalTokens, 420_110)
            XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 1.89044, accuracy: 1e-10)
            let cache = try CostUsageCacheIO.loadRequired(provider: .claude, cacheRoot: fixture.cache)
            let details = try CostUsageScanner.buildClaudeUsageDetails(
                cache: cache, now: now, modelsDevCacheRoot: fixture.cache, projectPath: { _, _ in nil })
            XCTAssertEqual(details.sessions.map(\.id), ["other", "fixture"])
            XCTAssertEqual(details.sessions.map(\.totalTokens), [100, 420_010])
            XCTAssertEqual(try XCTUnwrap(details.sessions.last?.costUSD), 1.89004, accuracy: 1e-10)
            var checks = 0
            XCTAssertThrowsError(try CostUsageScanner.buildClaudeUsageDetails(
                cache: cache, now: now, modelsDevCacheRoot: fixture.cache, projectPath: { _, _ in nil },
                checkCancellation: { checks += 1; if checks == 3 { throw CancellationError() } }
            )) { XCTAssertTrue($0 is CancellationError) }
        }
    }

    func testClaudeCatalogCanRepriceAnInitiallyFreeCachedRequest() throws {
        let fixture = try Fixture(.claude)
        defer { fixture.remove() }
        try fixture.write(fixture.line(1_000_000, model: "fixture-only") + "\n")
        for rate in [0, 4, 2, 0] {
            let catalog = try JSONDecoder().decode(ModelsDevCatalog.self, from: Data("""
                {"anthropic":{"id":"anthropic","models":{"fixture-only":{"id":"fixture-only","cost":{"input":\(rate),"output":12}}}}}
                """.utf8))
            ModelsDevCache.save(catalog: catalog, fetchedAt: fixture.now, cacheRoot: fixture.cache)
            let report = try fixture.scan()
            XCTAssertEqual(report.summary?.totalTokens, 1_000_000)
            XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), Double(rate), accuracy: 1e-9)
            let cache = try CostUsageCacheIO.loadRequired(provider: .claude, cacheRoot: fixture.cache)
            let details = try CostUsageScanner.buildClaudeUsageDetails(
                cache: cache, now: fixture.now, modelsDevCacheRoot: fixture.cache
            )
            XCTAssertEqual(try XCTUnwrap(details.sessions.first?.costUSD), Double(rate), accuracy: 1e-9)
        }
    }

    func testCatalogAppearingMidScanTakesEffectOnlyOnNextScan() throws {
        let catalog = try JSONDecoder().decode(ModelsDevCatalog.self, from: Data("""
            {"openai":{"id":"openai","models":{"fixture-only":{"id":"fixture-only","cost":{"input":7,"output":12}}}},
             "anthropic":{"id":"anthropic","models":{"fixture-only":{"id":"fixture-only","cost":{"input":7,"output":12}}}}}
            """.utf8))
        for provider in [UsageProvider.codex, .claude] {
            let fixture = try Fixture(provider)
            defer { fixture.remove() }
            try fixture.write(fixture.line(100, model: "fixture-only"))
            if provider == .codex {
                try String(contentsOf: fixture.file, encoding: .utf8)
                    .replacingOccurrences(of: "gpt-5.5", with: "fixture-only")
                    .write(to: fixture.file, atomically: true, encoding: .utf8)
            }
            let first = try fixture.scan(beforeValidation: { _ in
                ModelsDevCache.save(catalog: catalog, fetchedAt: fixture.now, cacheRoot: fixture.cache)
            })
            XCTAssertNil(first.summary?.totalCostUSD)
            XCTAssertEqual(first.summary?.totalTokens, 100)
            let refreshed = try fixture.scan()
            XCTAssertEqual(try XCTUnwrap(refreshed.summary?.totalCostUSD), 0.0007, accuracy: 1e-10)
            XCTAssertEqual(refreshed.summary?.totalTokens, 100)
        }
    }

    func testCodexTierCheckpointsPreserveTurnScopeAndPerRequestOverrides() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        let raw = [
            fixture.start("a"), fixture.usage("a"),
            fixture.settings("priority"), fixture.usage("a"), // the next turn has not started
            fixture.start("b"), fixture.usage("b"), fixture.usage("a"),
            fixture.start("c"), fixture.usage("c"), // persistent thread setting
            fixture.settings("standard"), fixture.context("c"), fixture.usage("c"),
            fixture.usage("b"), // delayed request for an earlier accelerated turn
            fixture.settings("fast"), fixture.context("c"), fixture.usage("c"),
            fixture.usage("c", info: "standard", payload: "fast"), fixture.usage("c"),
            fixture.usage("c", info: "ultrafast", payload: "standard"),
            fixture.settings("unrecognized"), fixture.start("d"), fixture.usage("d"),
            fixture.usage("d", payload: "fast"), fixture.usage("d"),
            fixture.settings("ultrafast", owner: "parent"), fixture.start("e"), fixture.usage("e"),
        ]
        let expected: [CostUsageScanner.CodexServiceTier?] = [
            nil, nil, .priority, nil, .priority, .standard, .priority, .priority,
            .standard, .priority, .ultrafast, .standard, .priority, .standard, .standard
        ]
        let range = CostUsageScanner.CostUsageDayRange(since: fixture.now, until: fixture.now)
        for split in [2, 3, 5, 10, 11, 14, 20, 25] {
            try fixture.write(raw.prefix(split).joined(), model: "gpt-6-astra")
            let first = try CostUsageScanner.parseCodexFileCancellable(fileURL: fixture.file, range: range)
            let state = try JSONDecoder().decode(CostUsageScanner.CodexTierState?.self,
                from: JSONEncoder().encode(first.codexTierState))
            try fixture.append(raw.dropFirst(split).joined())
            let tail = try CostUsageScanner.parseCodexFileCancellable(fileURL: fixture.file, range: range,
                startOffset: first.parsedBytes, initialModel: first.lastModel, initialTotals: first.lastCountedTotals,
                initialRawTotalsBaseline: first.lastRawTotalsBaseline, initialCodexTurnID: first.lastCodexTurnID,
                initialTierState: state, initialSessionID: first.sessionId)
            XCTAssertEqual((first.rows + tail.rows).map(\.serviceTier), expected, "Split at \(split)")
        }

        try fixture.write(raw.prefix(3).joined(), model: "gpt-6-astra")
        XCTAssertEqual(try fixture.scan().summary?.totalTokens, 110_000)
        try fixture.append(raw.dropFirst(3).joined())
        let appended = try fixture.scan()
        XCTAssertEqual(appended.summary?.totalTokens, expected.count * 110_000)
        // Six Fast, one Ultrafast, eight Standard requests.
        XCTAssertEqual(try XCTUnwrap(appended.summary?.totalCostUSD), 34.32, accuracy: 1e-9)
        XCTAssertEqual(appended.data, try fixture.scan().data)
        XCTAssertEqual(appended.data, try fixture.scan(force: true).data)
        var old = try CostUsageCacheIO.loadRequired(provider: .codex, cacheRoot: fixture.cache)
        old.codexPricingKey = "prior-to-native-tiers"
        for path in Array(old.files.keys) {
            old.files[path]?.codexTierState = nil
            old.files[path]?.codexPriorityCostNanos = nil
        }
        try CostUsageCacheIO.save(provider: .codex, cache: old, cacheRoot: fixture.cache)
        XCTAssertEqual(appended.data, try fixture.scan().data)
    }

    func testCodexNativeUltrafastUsesExactUTCRequestTimeAndKeepsUnknownPriceMissing() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        let cutoff = try XCTUnwrap(CostUsageScanner.dateFromTimestamp("2027-03-01T08:00:00.000Z"))
        let records = fixture.start("p") + fixture.context("p", model: "gpt-6.2-astra", tier: "ultrafast")
            + fixture.usage("p", timestamp: "2027-03-01T07:59:59.999Z")
            + fixture.usage("p", timestamp: "2027-03-01T08:00:00.000Z")
        try fixture.write(records)
        let since = cutoff.addingTimeInterval(-60)
        let first = try fixture.scan(now: cutoff, since: since)
        XCTAssertEqual(first.summary?.totalTokens, 220_000)
        XCTAssertEqual(try XCTUnwrap(first.summary?.totalCostUSD), 3.144 + 6.288, accuracy: 1e-10)
        XCTAssertEqual(first.data, try fixture.scan(now: cutoff, since: since).data)

        try fixture.write(fixture.usage("p", info: "ultrafast"), model: "gpt-6.3-astra")
        let missing = try fixture.scan()
        XCTAssertEqual(missing.summary?.totalTokens, 110_000)
        XCTAssertNil(missing.summary?.totalCostUSD)
        XCTAssertEqual(missing.data.first?.modelBreakdowns?.first?.priorityUnpricedTokens, 110_000)
        try fixture.append(fixture.usage("p", info: "default"))
        let partial = try fixture.scan()
        XCTAssertEqual(try XCTUnwrap(partial.summary?.totalCostUSD), 1.048, accuracy: 1e-10)
        XCTAssertEqual(partial.data.first?.modelBreakdowns?.first?.unpricedTokens, 110_000)
        XCTAssertEqual(partial.data, try fixture.scan(force: true).data)
    }

    func testCodexNativeUltrafastOutranksTurnTraceAndNormalRequestUsesTrace() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        let implicit = fixture.usage("implicit").replacingOccurrences(of: #""turn_id":"implicit","#, with: "")
        try fixture.write(fixture.start("trace") + fixture.context("other") + implicit
            + fixture.usage("trace", info: "ultrafast") + fixture.usage("trace", info: "default"),
            model: "gpt-6-astra")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(fixture.trace.path, &db), SQLITE_OK)
        let database = try XCTUnwrap(db)
        defer { sqlite3_close(database) }
        let request = #"session_loop:turn{turn.id=trace model=gpt-6-astra}:run_sampling_request websocket request:{"type":"response.create","service_tier":"fast","model":"gpt-6-astra","turn_id":"trace"}"#
        let sql = "CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER DEFAULT 0, feedback_log_body TEXT); "
            + "INSERT INTO logs (ts, feedback_log_body) VALUES (\(Int(fixture.now.timeIntervalSince1970)), '\(request)')"
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
        for _ in 0..<2 {
            let report = try fixture.scan()
            XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 7.92 + 2 * 2.64, accuracy: 1e-9)
            XCTAssertEqual(report.data.first?.modelBreakdowns?.first?.priorityTokens, 330_000)
        }
    }

    func testDelayedCodexEventsUseTheirTurnModelAcrossAppendAndRebuild() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        let padding = String(repeating: "x", count: 340 * 1024)
        let context = #"{"payload":{"content":"\#(padding)","model_name":"gpt-6.2-sol","turn_id":"a","service_tier":"fast"},"type":"turn_context"}"#
        let first = fixture.start("a") + context + "\n" + fixture.usage("a")
            + fixture.start("b") + fixture.context("b", model: "gpt-6-astra", tier: "standard") + fixture.usage("b")
        try fixture.write(first)
        let initial = try fixture.scan()
        XCTAssertEqual(try XCTUnwrap(initial.summary?.totalCostUSD), 0.524 + 1.32, accuracy: 1e-9)
        let explicit = fixture.usage("b").replacingOccurrences(of: #""info":{"#, with: #""info":{"model":"gpt-6.2-sol","#)
        try fixture.append(fixture.usage("a") + explicit + fixture.usage("b"))
        for force in [false, false, true] {
            let result = try fixture.scan(force: force)
            XCTAssertEqual(result.summary?.totalTokens, 550_000)
            XCTAssertEqual(try XCTUnwrap(result.summary?.totalCostUSD), 3.95, accuracy: 1e-9)
            let models = try XCTUnwrap(result.data.first?.modelBreakdowns)
            XCTAssertEqual(models.first { $0.modelName == "gpt-6.2-sol" }?.totalTokens, 330_000)
            XCTAssertEqual(models.first { $0.modelName == "gpt-6.2-sol" }?.priorityTokens, 220_000)
            XCTAssertEqual(models.first { $0.modelName == "gpt-6-astra" }?.totalTokens, 220_000)
        }
    }

    func testCodexLongTurnContextKeepsExplicitTierWithoutReadingPromptFields() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        let padding = String(repeating: "x", count: 2 * 1024 * 1024 + 1)
        let context = #"{"type":"turn_context","payload":{"model":"gpt-6-astra","turn_id":"long","service_tier":"priority","content":"\#(padding)"}}"#
        let standard = #"{"type":"turn_context","payload":{"turn_id":"long","service_tier":"default","tool":{"service_tier":"ultrafast"}}}"#
        try fixture.write(context + "\n" + fixture.usage("long") + standard + "\n" + fixture.usage("long"))
        let report = try fixture.scan()
        XCTAssertEqual(report.summary?.totalTokens, 220_000)
        XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 2.64 + 1.32, accuracy: 1e-9)
    }

    func testCodexContextReadsNestedTierAndHonorsOuterResetWithoutUsingToolValues() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        let cases: [(String, CostUsageScanner.CodexServiceTier?)] = [
            (#"{"info":{"model_name":"gpt-6-astra","service_tier":"fast"}}"#, .priority),
            (#"{"model_name":"gpt-6-astra","service_tier":null,"info":{"service_tier":"fast"}}"#, .standard),
            (#"{"info":{"model":"gpt-6-astra"},"tool":{"service_tier":"ultrafast"}}"#, nil)
        ]
        for count in [0, 300_000] {
            var records = ""
            for (index, entry) in cases.enumerated() {
                let turn = "order-\(index)"
                let text = #"{"type":"turn_context","payload":\#(entry.0.dropLast()),"turn_id":"\#(turn)","content":"\#(String(repeating: "x", count: count))"}}"#
                let prefix = try XCTUnwrap(CostUsageScanner.extractCodexTurnContext(from: Data(text.utf8.prefix(2048))))
                XCTAssertEqual(prefix.model, "gpt-6-astra")
                XCTAssertEqual(prefix.tier, entry.1)
                let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(entry.0.utf8)) as? [String: Any])
                XCTAssertEqual(CostUsageScanner.CodexServiceTier.context(object).tier, entry.1)
                records += text + "\n" + fixture.usage(turn)
            }
            try fixture.write(records)
            let report = try fixture.scan(force: true)
            XCTAssertEqual(report.summary?.totalTokens, 330_000)
            XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 2.64 + 1.32 + 1.32, accuracy: 1e-9)
        }
    }

    func testPaginatedCodexRowsPreserveRequestTierThroughReconciliation() throws {
        let fixture = try Fixture(.codex)
        defer { fixture.remove() }
        func page(start: Int, boundary: Int?) throws -> Data {
            var metadata: [String: Any] = ["id": "paged", "session_id": "paged", "history_mode": "paginated"]
            if let boundary {
                metadata["history_base"] = ["thread_id": "paged", "end_byte_offset": boundary,
                                             "end_ordinal_exclusive": start] as [String: Any]
            }
            let usage = ["input_tokens": 100, "cached_input_tokens": 0, "output_tokens": 0]
            let total = ["input_tokens": start == 0 ? 100 : 200, "cached_input_tokens": 0, "output_tokens": 0]
            var info: [String: Any] = ["last_token_usage": usage, "total_token_usage": total]
            if start != 0 { info["service_tier"] = "ultrafast" }
            let events: [(String, [String: Any])] = [
                ("session_meta", metadata),
                ("turn_context", ["model": "gpt-6-astra", "turn_id": "p\(start)",
                                  "service_tier": start == 0 ? "fast" : "standard"]),
                ("token_usage_record", ["thread_id": "paged", "session_id": "paged", "response_id": "r\(start)",
                                        "turn_id": "p\(start)", "usage": usage, "thread_token_usage": total]),
                ("event_msg", ["type": "token_count", "info": info]),
            ]
            var data = Data()
            for (index, event) in events.enumerated() {
                data.append(try JSONSerialization.data(withJSONObject: [
                    "timestamp": Fixture.timestamp, "ordinal": start + index, "type": event.0, "payload": event.1
                ], options: [.sortedKeys]))
                data.append(10)
            }
            return data
        }
        let rootPage = try page(start: 0, boundary: nil)
        try rootPage.write(to: fixture.file)
        try page(start: 4, boundary: rootPage.count).write(to: fixture.logs.appendingPathComponent("next.jsonl"))
        for force in [false, false, true] {
            let report = try fixture.scan(force: force)
            XCTAssertTrue(report.warnings.isEmpty)
            XCTAssertEqual(report.summary?.totalTokens, 200)
            XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 0.008, accuracy: 1e-10)
            XCTAssertEqual(report.data.first?.modelBreakdowns?.first?.priorityTokens, 200)
        }
    }

    func testClaudeUnchangedZeroIntervalScanKeepsArtifactAndStillDetectsEdits() throws {
        let fixture = try Fixture(.claude)
        defer { fixture.remove() }
        try fixture.write(fixture.line(100))
        let first = try fixture.scan()
        let original = try Data(contentsOf: fixture.cacheFile)
        let snapshot = CostUsageScanner.codexFileMetadata(fileURL: fixture.cacheFile)
        let later = fixture.now.addingTimeInterval(10)
        XCTAssertEqual(try fixture.scan(now: later).data, first.data)
        XCTAssertEqual(try Data(contentsOf: fixture.cacheFile), original)
        XCTAssertTrue(CostUsageScanner.codexFileMetadataIsSameSnapshot(
            snapshot, CostUsageScanner.codexFileMetadata(fileURL: fixture.cacheFile)))

        let mtime = try XCTUnwrap(fixture.file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try fixture.write(fixture.line(700))
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: fixture.file.path)
        XCTAssertEqual(try fixture.scan(now: later).summary?.totalTokens, 700)
        let other = fixture.logs.appendingPathComponent("other.jsonl")
        try fixture.line(80).write(to: other, atomically: true, encoding: .utf8)
        XCTAssertEqual(try fixture.scan(now: later).summary?.totalTokens, 780)
        try FileManager.default.removeItem(at: fixture.file)
        XCTAssertEqual(try fixture.scan(now: later).summary?.totalTokens, 80)
        let forced = later.addingTimeInterval(1)
        XCTAssertEqual(try fixture.scan(force: true, now: forced).summary?.totalTokens, 80)
        let committed = try CostUsageCacheIO.loadRequired(provider: .claude, cacheRoot: fixture.cache)
        XCTAssertEqual(committed.lastScanUnixMs, Int64(forced.timeIntervalSince1970 * 1000))
        XCTAssertEqual(committed.files.count, 1)
    }

    func testClaudeRootAndProviderChangesBypassThrottleAndDateChangesRefreshTotals() throws {
        let fixture = try Fixture(.claude)
        defer { fixture.remove() }
        try fixture.write(fixture.line(100))
        let other = fixture.root.appendingPathComponent("second-profile")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let previous = fixture.line(300).replacingOccurrences(of: "2026-12-24", with: "2026-12-23")
        let records = [fixture.line(700), fixture.line(80, id: "_vrtx_paid"), previous]
        try records.joined(separator: "\n").write(to: other.appendingPathComponent("session.jsonl"),
                                                 atomically: true, encoding: .utf8)
        XCTAssertEqual(try fixture.scan().summary?.totalTokens, 100)
        XCTAssertEqual(try fixture.scan(roots: [other], interval: 3600).summary?.totalTokens, 780)
        XCTAssertEqual(try fixture.scan(roots: [other], interval: 3600, filter: .excludeVertexAI).summary?.totalTokens, 700)
        XCTAssertEqual(try fixture.scan(roots: [other], interval: 3600, filter: .vertexAIOnly).summary?.totalTokens, 80)
        let yesterday = fixture.now.addingTimeInterval(-86_400)
        XCTAssertEqual(try fixture.scan(since: yesterday, roots: [other]).summary?.totalTokens, 1_080)
        XCTAssertEqual(try fixture.scan(roots: [other]).summary?.totalTokens, 780)
        let cache = try CostUsageCacheIO.loadRequired(provider: .claude, cacheRoot: fixture.cache)
        XCTAssertEqual(cache.scanSinceKey,
            CostUsageScanner.CostUsageDayRange(since: fixture.now, until: fixture.now).scanSinceKey)
        XCTAssertEqual(try fixture.scan(interval: 3600).summary?.totalTokens, 100)
    }

    func testClaudeSaveFailureCancellationAndConcurrentCacheReplacementDoNotPublishStaleDetails() throws {
        let fixture = try Fixture(.claude)
        defer { fixture.remove() }
        try fixture.write(fixture.line(100))
        XCTAssertEqual(try fixture.scan().summary?.totalTokens, 100)
        let original = try Data(contentsOf: fixture.cacheFile)
        var checks = 0
        XCTAssertThrowsError(try fixture.scan(checkCancellation: {
            checks += 1
            if checks == 2 { try original.write(to: fixture.cacheFile, options: .atomic) }
        })) { XCTAssertTrue(CostUsageScanner.isClaudeSourceChanging($0)) }
        try fixture.write(fixture.line(250))
        var cancelling = false
        XCTAssertThrowsError(try fixture.scan(checkCancellation: {
            if cancelling { throw CancellationError() }
        }, beforeValidation: { _ in cancelling = true })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: fixture.cacheFile), original)
        let blocked = fixture.root.appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: blocked)
        let options = CostUsageScanner.Options(claudeProjectsRoots: [fixture.logs], cacheRoot: blocked)
        XCTAssertThrowsError(try CostUsageScanner.loadDailyReportCancellable(
            provider: .claude, since: fixture.now, until: fixture.now, now: fixture.now,
            options: options, checkCancellation: nil))
        // The app reads the summary and details from one in-memory scan. A
        // failed write must not erase valid usage or reopen an older snapshot.
        let fresh = try ClaudeSupportModel.scanHistorySnapshot(
            roots: [fixture.logs], cacheRoot: blocked, now: fixture.now)
        XCTAssertEqual(fresh.report.summary?.totalTokens, 250)
        let details = try XCTUnwrap(fresh.details)
        XCTAssertEqual(details.sessions.map(\.totalTokens), [250])
        XCTAssertEqual(details.projects.map(\.totalTokens), [250])
        XCTAssertEqual(details.sessions.first?.costUSD, fresh.report.summary?.totalCostUSD)
        XCTAssertEqual(try Data(contentsOf: blocked), Data("not a directory".utf8))
        XCTAssertEqual(try fixture.scan().summary?.totalTokens, 250)
    }

    private struct Fixture {
        static let timestamp = "2026-12-24T12:34:56.001Z"
        let provider: UsageProvider
        let root = URL(fileURLWithPath: "/private/tmp/asb-usage-regression-\(UUID().uuidString)")
        let now: Date
        var logs: URL { root.appendingPathComponent("logs") }
        var file: URL { logs.appendingPathComponent("session.jsonl") }
        var cache: URL { root.appendingPathComponent("cache") }
        var cacheFile: URL { CostUsageCacheIO.cacheFileURL(provider: provider, cacheRoot: cache) }

        init(_ provider: UsageProvider) throws {
            self.provider = provider
            now = try XCTUnwrap(CostUsageScanner.dateFromTimestamp(Self.timestamp)).addingTimeInterval(1)
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        var trace: URL { root.appendingPathComponent("trace.sqlite") }

        func settings(_ tier: String, owner: String = "fixture") -> String {
            #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"\#(owner)","thread_settings":{"service_tier":"\#(tier)"}}}"# + "\n"
        }

        func start(_ turn: String) -> String {
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"\#(turn)"}}"# + "\n"
        }

        func context(_ turn: String, model: String = "gpt-6-astra", tier: String? = nil) -> String {
            let field = tier.map { #", "service_tier" : "\#($0)""# } ?? ""
            return #"{"type":"turn_context","payload":{"model":"\#(model)","turn_id":"\#(turn)"\#(field)}}"# + "\n"
        }

        func usage(_ turn: String, info: String? = nil, payload: String? = nil, timestamp: String = Fixture.timestamp) -> String {
            let infoField = info.map { #", "service_tier" : "\#($0)""# } ?? ""
            let payloadField = payload.map { #", "service_tier" : "\#($0)""# } ?? ""
            return #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"token_count","turn_id":"\#(turn)","info":{"last_token_usage":{"input_tokens":100000,"cached_input_tokens":20000,"output_tokens":10000}\#(infoField)}\#(payloadField)}}"# + "\n"
        }

        func write(_ content: String, model: String = "gpt-5.5") throws {
            let header = provider == .codex
                ? #"{"timestamp":"\#(Self.timestamp)","type":"session_meta","payload":{"id":"fixture"}}"# + "\n"
                    + #"{"timestamp":"\#(Self.timestamp)","type":"turn_context","payload":{"model":"\#(model)"}}"# + "\n"
                : ""
            try (header + content).write(to: file, atomically: false, encoding: .utf8)
        }

        func append(_ content: String) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(content.utf8))
        }

        func line(_ tokens: Int, id: String? = nil, model: String = "claude-opus-5-5", extra: String = "") -> String {
            if provider == .codex {
                return #"{"timestamp":"\#(Self.timestamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(tokens),"cached_input_tokens":0,"output_tokens":0}}}}"#
            }
            let key = id ?? String(tokens)
            let fields = extra.isEmpty ? "" : "," + extra
            return #"{"type":"assistant","timestamp":"\#(Self.timestamp)","sessionId":"fixture","requestId":"r\#(key)","message":{"id":"m\#(key)","model":"\#(model)","usage":{"input_tokens":\#(tokens)\#(fields)}}}"#
        }

        func partial(_ tokens: Int) -> String {
            String(line(tokens).prefix(while: { $0 != "}" }).dropLast())
        }

        func scan(force: Bool = false, now: Date? = nil, since: Date? = nil,
                  roots: [URL]? = nil, interval: TimeInterval = 0,
                  filter: CostUsageScanner.ClaudeLogProviderFilter = .all,
                  checkCancellation: CostUsageScanner.CancellationCheck? = nil,
                  beforeValidation: ((URL) -> Void)? = nil) throws -> CostUsageDailyReport {
            let date = now ?? self.now
            var options = CostUsageScanner.Options(codexSessionsRoots: [logs], claudeProjectsRoots: roots ?? [logs],
                cacheRoot: cache, codexTraceDatabaseURL: trace, claudeLogProviderFilter: filter, forceRescan: force)
            options.refreshMinIntervalSeconds = interval
            options.codexFileBeforeSnapshotValidationHook = beforeValidation
            options.claudeFileBeforeSnapshotValidationHook = beforeValidation
            return try CostUsageScanner.loadDailyReportCancellable(
                provider: provider, since: since ?? date, until: date, now: date, options: options, checkCancellation: checkCancellation)
        }
    }
}
