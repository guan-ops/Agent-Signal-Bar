import Foundation
import SQLite3
import XCTest
@testable import AgentSignalLight

final class CodexCurrentModelPricingTests: XCTestCase {
    func testSolAndLunaStandardPricesIncludeCachedInputAndContextBoundary() throws {
        let catalog = ModelsDevCatalog(providers: [:])
        for (model, prices) in [
            ("gpt-6-sol", [0.264, 0.608, 1.166004]),
            ("gpt-6.1-sol", [0.262, 0.606, 1.162004]),
            ("gpt-6-luna", [0.0132, 0.0304, 0.0583002]),
        ] {
            for (input, expected) in zip([100_000, 272_000, 272_001], prices) {
                let cost = try XCTUnwrap(CostUsagePricing.codexCostUSD(
                    model: "openai/\(model)-2026-09-22", inputTokens: input,
                    cachedInputTokens: 20_000, outputTokens: 10_000, modelsDevCatalog: catalog))
                XCTAssertEqual(cost, expected, accuracy: 0.000_000_01, model)
            }
        }
    }

    func testSolAndLunaFastPricesIncludeLongContext() throws {
        for (model, prices) in [
            ("gpt-6-sol", [0.528, 1.216, 2.332008]),
            ("gpt-6.1-sol", [0.524, 1.212, 2.324008]),
            ("gpt-6-luna", [0.0264, 0.0608, 0.1166004]),
        ] {
            for (input, expected) in zip([100_000, 272_000, 272_001], prices) {
                let cost = try XCTUnwrap(CostUsagePricing.codexPriorityCostUSD(
                    model: model, inputTokens: input, cachedInputTokens: 20_000, outputTokens: 10_000))
                XCTAssertEqual(cost, expected, accuracy: 0.000_000_01, model)
            }
        }
    }

    func testVerifiedPricesOverrideStaleCatalogWithoutLosingLongContextRates() throws {
        for (model, expected) in [
            ("gpt-6.1-sol", 1.162004), ("gpt-6-astra", 5.83002), ("gpt-6-sol", 1.166004), ("gpt-6-luna", 0.0583002),
            ("gpt-6.3-astra", 4.648016), ("gpt-6.2-astra", 4.648016), ("gpt-6.2-sol", 1.162004),
            ("gpt-6.1-terra", 0.581002), ("gpt-5.6-sol", 2.99001), ("gpt-5.6-terra", 1.196004), ("gpt-5.6-luna", 0.1196004),
        ] {
            let catalog = try JSONDecoder().decode(ModelsDevCatalog.self, from: Data("""
                {"openai":{"id":"openai","models":{"\(model)":{
                  "id":"\(model)","cost":{"input":99,"cache_read":9,"output":999}
                }}}}
                """.utf8))
            let cost = try XCTUnwrap(CostUsagePricing.codexCostUSD(
                model: "openai/\(model)-2026-09-22", inputTokens: 272_001,
                cachedInputTokens: 20_000, outputTokens: 10_000, modelsDevCatalog: catalog))
            XCTAssertEqual(cost, expected, accuracy: 0.000_000_01, model)
        }
    }

    func testDecemberModelsStandardAndFastAtContextBoundary() throws {
        let catalog = ModelsDevCatalog(providers: [:])
        for (model, prices) in [
            ("gpt-6.3-astra", [1.048, 2.424, 4.648016]),
            ("gpt-6.2-astra", [1.048, 2.424, 4.648016]),
            ("gpt-6.2-sol", [0.262, 0.606, 1.162004]),
            ("gpt-6.1-terra", [0.131, 0.303, 0.581002]),
            ("gpt-5.6-sol", [0.71, 1.57, 2.99001]),
        ] {
            for (input, expected) in zip([100_000, 272_000, 272_001], prices) {
                let name = "openai/\(model)-2026-12-11"
                let standard = try XCTUnwrap(CostUsagePricing.codexCostUSD(
                    model: name, inputTokens: input, cachedInputTokens: 20_000, outputTokens: 10_000,
                    pricingDay: "2026-12-24", modelsDevCatalog: catalog))
                let fast = try XCTUnwrap(CostUsagePricing.codexPriorityCostUSD(
                    model: name, inputTokens: input, cachedInputTokens: 20_000, outputTokens: 10_000,
                    pricingDay: "2026-12-24"))
                XCTAssertEqual(standard, expected, accuracy: 1e-10, model)
                XCTAssertEqual(fast, 2 * expected, accuracy: 1e-10, model)
            }
        }
        for model in ["gpt-5.4-pro", "gpt-5.5-pro"] {
            for cached in [0, 100_000, 300_000] {
                let cost = try XCTUnwrap(CostUsagePricing.codexCostUSD(
                    model: model, inputTokens: 300_000, cachedInputTokens: cached,
                    outputTokens: 1_000, modelsDevCatalog: catalog))
                XCTAssertEqual(cost, 18.27, accuracy: 1e-10, model)
            }
            XCTAssertNil(CostUsagePricing.codexPriorityCostUSD(model: model, inputTokens: 100, outputTokens: 1))
        }
        for (model, price) in [("gpt-5.1", 0.405), ("gpt-5.2", 0.567)] {
            let fast = try XCTUnwrap(CostUsagePricing.codexPriorityCostUSD(
                model: model, inputTokens: 100_000, cachedInputTokens: 20_000, outputTokens: 10_000))
            XCTAssertEqual(fast, price, accuracy: 1e-10, model)
        }
    }

    func testPricingDaySelectsHistoricalRatesIndependentlyOfModelSnapshot() throws {
        let catalog = ModelsDevCatalog(providers: [:])
        let alias = "openai/gpt-5.6-2026-07-09"
        XCTAssertEqual(CostUsagePricing.normalizeCodexModel(alias), "gpt-5.6-sol")
        for (model, day, expected) in [
            (alias, "2026-08-20", 0.71), ("gpt-5.6", "2026-08-21", 0.528),
            (alias, "2026-11-29", 0.528), ("gpt-5.6-sol", "2026-11-30", 0.71),
            ("gpt-5.6-terra", "2026-07-29", 0.355), ("gpt-5.6-terra", "2026-07-30", 0.284),
            ("gpt-5.6-luna", "2026-07-29", 0.142), ("gpt-5.6-luna", "2026-07-30", 0.0284),
        ] {
            let standard = try XCTUnwrap(CostUsagePricing.codexCostUSD(
                model: model, inputTokens: 100_000, cachedInputTokens: 20_000,
                outputTokens: 10_000, pricingDay: day, modelsDevCatalog: catalog))
            let fast = CostUsagePricing.codexPriorityCostUSD(
                model: model, inputTokens: 100_000, cachedInputTokens: 20_000, outputTokens: 10_000, pricingDay: day)
            XCTAssertEqual(standard, expected, accuracy: 1e-10, "\(model) \(day)")
            if day < "2026-07-30" {
                XCTAssertNil(fast)
            } else {
                XCTAssertEqual(try XCTUnwrap(fast), 2 * expected, accuracy: 1e-10, "\(model) \(day)")
            }
        }
        XCTAssertNil(CostUsagePricing.codexPriorityCostUSD(
            model: alias, inputTokens: 272_001, outputTokens: 1, pricingDay: "2026-08-04"))
        let longFast = try XCTUnwrap(CostUsagePricing.codexPriorityCostUSD(
            model: alias, inputTokens: 272_001, cachedInputTokens: 20_000,
            outputTokens: 10_000, pricingDay: "2026-08-05"))
        XCTAssertEqual(longFast, 5.98002, accuracy: 1e-10)
    }

    func testFastPriceWinsOverStaleStandardCatalog() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-24T12:00:00Z"))
        let day = CostUsageScanner.CostUsageDayRange.dayKey(from: date)
        let range = CostUsageScanner.CostUsageDayRange(since: date, until: date)
        let catalog = try JSONDecoder().decode(ModelsDevCatalog.self, from: Data("""
            {"openai":{"models":{"gpt-5.5":{"id":"gpt-5.5","cost":{"input":50,"output":100}}}}}
            """.utf8))
        let rows: [CostUsageScanner.CodexUsageRow] = ["regular", "fast"].map {
            .init(day: day, model: "gpt-5.5", turnID: $0, input: 1_000, cached: 0, output: 1_000)
        }
        let turns: [String: CostUsageScanner.CodexPriorityTurnMetadata] = [
            "fast": .init(turnID: "fast", model: "gpt-5.5"),
        ]
        let summary = CostUsageScanner.codexRowCostBreakdown(
            rows: rows, priorityTurns: turns, modelsDevCatalog: catalog, modelsDevCacheRoot: nil)
        XCTAssertEqual(try XCTUnwrap(summary.optionalStandardCostUSD), 0.15, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(summary.optionalPriorityCostUSD), 0.0875, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(summary.totalCostUSD), 0.2375, accuracy: 1e-10)
        let maps = CostUsageScanner.codexModeSplitMaps(
            rows: rows, range: range, priorityTurns: turns, modelsDevCatalog: catalog, modelsDevCacheRoot: nil)
        XCTAssertEqual(maps.priorityCostNanos?[day]?["gpt-5.5"], 87_500_000)
        XCTAssertEqual(maps.standardCostNanos?[day]?["gpt-5.5"], 150_000_000)
        let standard = try XCTUnwrap(CostUsageScanner.codexRowsCostUSD(
            rows: rows, modelsDevCatalog: catalog, modelsDevCacheRoot: nil))
        let adjustment = try XCTUnwrap(CostUsageScanner.codexPrioritySurchargeUSD(
            rows: rows, priorityTurns: turns, modelsDevCatalog: catalog, modelsDevCacheRoot: nil))
        XCTAssertEqual(standard + adjustment, 0.2375, accuracy: 1e-10)

        let unsupported = CostUsageScanner.codexRowCostBreakdown(
            rows: rows, priorityTurns: ["fast": .init(turnID: "fast", model: "gpt-unknown")],
            modelsDevCatalog: catalog, modelsDevCacheRoot: nil)
        XCTAssertNil(unsupported.optionalPriorityCostUSD)
        XCTAssertEqual(unsupported.priorityUnpricedTokens, 2_000)
    }

    func testUltrafastPublishedRatesAndPacificCutoff() throws {
        let cutoff = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-01T08:00:00Z"))
        func ultra(_ model: String, _ input: Int, _ date: Date? = nil) -> Double? {
            CostUsagePricing.codexUltrafastCostUSD(
                model: model, inputTokens: input, cachedInputTokens: 20_000,
                outputTokens: 10_000, pricingDate: date)
        }
        for (model, short, long) in [
            ("openai/gpt-6.2-astra-2026-11-17", 7.272, 13.944048),
            ("gpt-6.2-sol", 1.818, 3.486012),
        ] {
            let last = cutoff.addingTimeInterval(-0.001)
            XCTAssertEqual(try XCTUnwrap(ultra(model, 272_000, last)), short, accuracy: 1e-10)
            XCTAssertEqual(try XCTUnwrap(ultra(model, 272_001, last)), long, accuracy: 1e-10)
            XCTAssertEqual(try XCTUnwrap(ultra(model, 272_000, cutoff)), short * 2, accuracy: 1e-10)
            XCTAssertEqual(try XCTUnwrap(ultra(model, 272_001, cutoff)), long * 2, accuracy: 1e-10)
            XCTAssertNil(ultra(model, 100_000))
        }
        XCTAssertEqual(try XCTUnwrap(ultra("gpt-6-astra", 100_000)), 7.92, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(ultra("gpt-6.1-sol", 272_001)), 6.972024, accuracy: 1e-10)
        for model in ["gpt-6.3-astra", "gpt-6.1-terra", "gpt-6.2-sol-custom", "gpt-5.6-sol"] {
            XCTAssertNil(ultra(model, 100_000, cutoff))
        }
    }

    func testNativeTiersSurviveCachingAndUltrafastOverridesFastTrace() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-24T12:00:00Z"))
        let day = CostUsageScanner.CostUsageDayRange.dayKey(from: date)
        let range = CostUsageScanner.CostUsageDayRange(since: date, until: date)
        let model = "gpt-6.2-sol"
        let catalog = ModelsDevCatalog(providers: [:])
        let tiers: [CostUsageScanner.CodexServiceTier] = [.standard, .priority, .ultrafast, .ultrafast]
        let rows: [CostUsageScanner.CodexUsageRow] = tiers.enumerated().map { index, tier in
            .init(day: day, model: model, turnID: String(index), input: 100_000,
                  cached: 20_000, output: 10_000, serviceTier: tier, requestTimestamp: index == 3 ? nil : date)
        }
        let traces: [String: CostUsageScanner.CodexPriorityTurnMetadata] = [
            "2": .init(turnID: "2", model: "gpt-6-astra"), "3": .init(turnID: "3", model: model),
        ]
        let split = CostUsageScanner.codexModeSplitMaps(
            rows: rows, range: range, priorityTurns: traces, modelsDevCatalog: catalog, modelsDevCacheRoot: nil)
        XCTAssertEqual(split.standardCostNanos?[day]?[model], 262_000_000)
        XCTAssertEqual(split.priorityCostNanos?[day]?[model], 1_310_000_000)
        XCTAssertEqual(split.priorityTokens?[day]?[model], 330_000)
        XCTAssertEqual(split.priorityUnpricedTokens?[day]?[model], 110_000)
        let days = [day: [model: [400_000, 80_000, 40_000]]]
        let base = CostUsageScanner.codexCostNanos(
            rows: rows, range: range, modelsDevCatalog: catalog, modelsDevCacheRoot: nil)
        XCTAssertEqual(base?[day]?[model], 1_572_000_000)
        XCTAssertNil(CostUsageScanner.codexPrioritySurchargeNanos(
            rows: rows, range: range, priorityTurns: traces, modelsDevCatalog: catalog, modelsDevCacheRoot: nil))
        let file = CostUsageFileUsage(
            mtimeUnixMs: 0, size: 0, days: days, codexCostNanos: base,
            codexStandardCostNanos: split.standardCostNanos, codexPriorityCostNanos: split.priorityCostNanos,
            codexStandardTokens: split.standardTokens, codexPriorityTokens: split.priorityTokens,
            codexUnpricedTokens: split.unpricedTokens, codexPriorityUnpricedTokens: split.priorityUnpricedTokens)
        var cache = CostUsageCache()
        cache.days = days
        cache.files = ["fixture": file]
        let report = CostUsageScanner.buildCodexReportFromCache(cache: cache, range: range, modelsDevCatalog: catalog)
        XCTAssertEqual(try XCTUnwrap(report.summary?.totalCostUSD), 1.572, accuracy: 1e-10)
        XCTAssertEqual(report.summary?.totalTokens, 440_000)
        let details = CodexUsageDetails.build(cache: cache, now: date, modelsDevCatalog: catalog) { _, _ in nil }
        let session = try XCTUnwrap(details.sessions.first)
        XCTAssertEqual(try XCTUnwrap(session.costUSD), 1.572, accuracy: 1e-10)
        XCTAssertTrue(session.hasUnpricedUsage)
    }

    func testNewModelsScanAndRepriceUnchangedHistoricalFilesPerRequest() throws {
        try checkHistoricalRepricing(previousPricingKey: "old-prices-without-gpt-6-sol-and-luna")
    }

    func testHistoricalCacheWithoutPricingKeyIsAlsoRepriced() throws {
        try checkHistoricalRepricing(previousPricingKey: nil)
    }

    func testProductionScanSeparatesStandardAndFastForBothNewModels() throws {
        try checkHistoricalRepricing(previousPricingKey: "old-prices", serviceTier: "fast")
    }

    func testProductionScanAcceptsPriorityAliasForFast() throws {
        try checkHistoricalRepricing(previousPricingKey: "old-prices", serviceTier: "priority")
    }

    private func checkHistoricalRepricing(previousPricingKey: String?, serviceTier: String? = nil) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("model-pricing-\(UUID())")
        let sessions = root.appendingPathComponent("sessions")
        let cacheRoot = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for model in ["gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol"] {
            var lines = [
                #"{"timestamp":"2026-09-22T10:00:00Z","type":"session_meta","payload":{"id":"fixture-\#(model)"}}"#,
            ]
            // Daily input exceeds 272K, but every request remains at the standard rate.
            for index in 1...3 {
                lines.append(#"{"timestamp":"2026-09-22T10:0\#(index):00Z","type":"event_msg","payload":{"type":"task_started","turn_id":"\#(model)-turn-\#(index)"}}"#)
                lines.append(#"{"timestamp":"2026-09-22T10:0\#(index):00Z","type":"turn_context","payload":{"model":"openai/\#(model)-2026-09-22","turn_id":"\#(model)-turn-\#(index)"}}"#)
                lines.append(#"{"timestamp":"2026-09-22T10:0\#(index):00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(100000 * index),"cached_input_tokens":\#(20000 * index),"output_tokens":\#(10000 * index),"total_tokens":\#(110000 * index)},"last_token_usage":{"input_tokens":100000,"cached_input_tokens":20000,"output_tokens":10000,"total_tokens":110000}}}}"#)
            }
            try (lines.joined(separator: "\n") + "\n").write(
                to: sessions.appendingPathComponent("\(model).jsonl"), atomically: true, encoding: .utf8)
        }
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-22T10:30:00Z"))
        let traceURL = root.appendingPathComponent("trace.sqlite")
        if let serviceTier { try createFastTrace(at: traceURL, date: date, serviceTier: serviceTier) }
        var options = CostUsageScanner.Options(
            codexSessionsRoot: sessions, cacheRoot: cacheRoot,
            codexTraceDatabaseURL: traceURL)
        options.refreshMinIntervalSeconds = 86_400
        let first = CostUsageScanner.loadDailyReport(
            provider: .codex, since: date, until: date, now: date, options: options)
        let requestRateCount = serviceTier == nil ? 3.0 : 4.0
        XCTAssertEqual(try XCTUnwrap(first.summary?.totalCostUSD), 0.5392 * requestRateCount, accuracy: 0.000_001)
        XCTAssertEqual(Set(first.data.flatMap { $0.modelBreakdowns ?? [] }.map(\.modelName)),
                       Set(["gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol"]))

        var cache = try CostUsageCacheIO.loadRequired(provider: .codex, cacheRoot: cacheRoot)
        cache.codexPricingKey = previousPricingKey
        for path in Array(cache.files.keys) {
            var usage = try XCTUnwrap(cache.files[path])
            usage.codexCostNanos = usage.codexCostNanos?.mapValues { $0.mapValues { _ in 1 } }
            usage.codexStandardCostNanos = usage.codexCostNanos
            cache.files[path] = usage
        }
        try CostUsageCacheIO.save(provider: .codex, cache: cache, cacheRoot: cacheRoot)
        let refreshed = CostUsageScanner.loadDailyReport(
            provider: .codex, since: date, until: date, now: date.addingTimeInterval(1), options: options)
        XCTAssertEqual(try XCTUnwrap(refreshed.summary?.totalCostUSD), 0.5392 * requestRateCount, accuracy: 0.000_001)
        let breakdowns = refreshed.data.flatMap { $0.modelBreakdowns ?? [] }
        XCTAssertEqual(try XCTUnwrap(breakdowns.first { $0.modelName == "gpt-6-sol" }?.costUSD),
                       0.264 * requestRateCount, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(breakdowns.first { $0.modelName == "gpt-6-luna" }?.costUSD),
                       0.0132 * requestRateCount, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(breakdowns.first { $0.modelName == "gpt-6.1-sol" }?.costUSD),
                       0.262 * requestRateCount, accuracy: 0.000_001)
        if serviceTier != nil {
            for breakdown in breakdowns {
                XCTAssertEqual(breakdown.standardTokens, 220_000)
                XCTAssertEqual(breakdown.priorityTokens, 110_000)
            }
        }
    }

    private func createFastTrace(at url: URL, date: Date, serviceTier: String) throws {
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        let database = try XCTUnwrap(connection)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database,
            "CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER DEFAULT 0, feedback_log_body TEXT)",
            nil, nil, nil), SQLITE_OK)
        for model in ["gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol"] {
            let body = #"session_loop:turn{turn.id=\#(model)-turn-2 model=\#(model)}:run_sampling_request websocket request:{"type":"response.create","service_tier":"\#(serviceTier)","model":"\#(model)","turn_id":"\#(model)-turn-2"}"#
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(database,
                "INSERT INTO logs (ts, feedback_log_body) VALUES (?, ?)", -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(date.addingTimeInterval(-1800).timeIntervalSince1970))
            sqlite3_bind_text(statement, 2, body, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        }
    }
}
