import Foundation
import XCTest
@testable import AgentSignalLight

final class ClaudeCurrentModelPricingTests: XCTestCase {
    private let empty = ModelsDevCatalog(providers: [:])

    // 100 uncached input, 5,000 reads, 800 short writes, 200 one-hour writes and 50 output.
    private func price(
        _ model: String,
        input: Int = 100,
        fast: Bool = false,
        date: Date? = nil,
        catalog: ModelsDevCatalog? = nil) -> Double?
    {
        CostUsagePricing.claudeCostUSD(
            model: model, inputTokens: input, cacheReadInputTokens: 5_000,
            cacheCreationInputTokens: 1_000, cacheCreationInputTokens1h: 200,
            outputTokens: 50, isFast: fast, pricingDate: date, modelsDevCatalog: catalog ?? empty)
    }

    func testStandardAndFastPricesWithMixedCacheDurations() throws {
        let cases: [(String, Double, Double?)] = [
            ("claude-fable-5-2", 0.015, 0.03), ("claude-mythos-5-2", 0.015, 0.03),
            ("claude-fable-5-1", 0.01875, nil), ("claude-mythos-5-1", 0.01875, nil),
            ("claude-fable-5", 0.0225, nil), ("claude-mythos-5", 0.0225, nil),
            ("claude-opus-5-6", 0.008, 0.016), ("claude-opus-5-5", 0.008, 0.016),
            ("claude-opus-5", 0.01125, 0.0225), ("claude-sonnet-5-6", 0.004, nil),
            ("claude-sonnet-5-5", 0.004, nil), ("claude-sonnet-5", 0.0045, nil),
            ("claude-haiku-5-5", 0.000225, nil),
        ]
        for (model, standard, fast) in cases {
            XCTAssertEqual(try XCTUnwrap(price(model)), standard, accuracy: 1e-10, model)
            if let fast {
                XCTAssertEqual(try XCTUnwrap(price(model, fast: true)), fast, accuracy: 1e-10, model)
            } else {
                XCTAssertNil(price(model, fast: true), model)
            }
        }
        XCTAssertNil(price("claude-opus-5-6-custom"))
        XCTAssertNil(price("claude-opus-99-9", fast: true))
    }

    func testHaikuPromptThresholdIncludesBothCachesAndExcludesOutput() throws {
        // 94,000 + 5,000 reads + 1,000 writes exactly equals the short-prompt limit.
        XCTAssertEqual(try XCTUnwrap(price("claude-haiku-5-5", input: 94_000)), 0.009615, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(price("claude-haiku-5-5", input: 94_001)), 0.0480755, accuracy: 1e-10)
        let clamped = CostUsagePricing.claudeCostUSD(
            model: "claude-haiku-5-5", inputTokens: 0, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 1_000, cacheCreationInputTokens1h: 2_000,
            outputTokens: 0, modelsDevCatalog: empty)
        XCTAssertEqual(try XCTUnwrap(clamped), 0.0002, accuracy: 1e-10)
    }

    func testAliasesAndStaleCatalogRespectPublishedRates() throws {
        let catalog = try JSONDecoder().decode(ModelsDevCatalog.self, from: Data("""
            {"anthropic":{"models":{"claude-opus-5-5":{"id":"claude-opus-5-5","cost":{"input":99,"output":999}}}}}
            """.utf8))
        for model in ["global.anthropic.claude-opus-5-5", "anthropic/claude-opus-5-5",
                      "claude-opus-5-5@default", "claude-opus-5-5@20261101", "claude-opus-5-5-20261101-v1:0"] {
            XCTAssertEqual(try XCTUnwrap(price(model, catalog: catalog)), 0.008, accuracy: 1e-10, model)
        }
        XCTAssertEqual(try XCTUnwrap(price("claude-opus-4-6-20260205@default")), 0.01125, accuracy: 1e-10)
    }

    func testSonnetReadDiscountAndRetiredFastRateUseRequestDate() throws {
        let discount = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-07T00:00:00Z"))
        let earlier = discount.addingTimeInterval(-1)
        XCTAssertEqual(try XCTUnwrap(price("claude-sonnet-5-5", date: earlier)), 0.0045, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(price("claude-sonnet-5-5", date: discount)), 0.004, accuracy: 1e-10)
        let retired = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T00:00:00Z"))
        let last = price("claude-opus-4-8", fast: true, date: retired.addingTimeInterval(-1))
        XCTAssertEqual(try XCTUnwrap(last), 0.0225, accuracy: 1e-10)
        XCTAssertNil(price("claude-opus-4-8", fast: true, date: retired))
        XCTAssertNil(price("claude-opus-4-8", fast: true))
    }
}
