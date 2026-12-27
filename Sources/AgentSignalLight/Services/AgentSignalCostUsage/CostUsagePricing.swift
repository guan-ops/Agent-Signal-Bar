import Foundation

enum CostUsagePricing {
    private static let codexPriorityInputTokenLimit = 272_000

    struct CodexPricing {
        let inputCostPerToken: Double
        let outputCostPerToken: Double
        let cacheReadInputCostPerToken: Double?
        let displayLabel: String?

        let thresholdTokens: Int?
        let inputCostPerTokenAboveThreshold: Double?
        let outputCostPerTokenAboveThreshold: Double?
        let cacheReadInputCostPerTokenAboveThreshold: Double?
        let priorityInputCostPerToken: Double?
        let priorityOutputCostPerToken: Double?
        let priorityCacheReadInputCostPerToken: Double?
        let priorityLongContextRateMultiplier: Double?

        init(
            inputCostPerToken: Double,
            outputCostPerToken: Double,
            cacheReadInputCostPerToken: Double?,
            displayLabel: String?,
            thresholdTokens: Int? = nil,
            inputCostPerTokenAboveThreshold: Double? = nil,
            outputCostPerTokenAboveThreshold: Double? = nil,
            cacheReadInputCostPerTokenAboveThreshold: Double? = nil,
            priorityInputCostPerToken: Double? = nil,
            priorityOutputCostPerToken: Double? = nil,
            priorityCacheReadInputCostPerToken: Double? = nil,
            priorityLongContextRateMultiplier: Double? = nil)
        {
            self.inputCostPerToken = inputCostPerToken
            self.outputCostPerToken = outputCostPerToken
            self.cacheReadInputCostPerToken = cacheReadInputCostPerToken
            self.displayLabel = displayLabel
            self.thresholdTokens = thresholdTokens
            self.inputCostPerTokenAboveThreshold = inputCostPerTokenAboveThreshold
            self.outputCostPerTokenAboveThreshold = outputCostPerTokenAboveThreshold
            self.cacheReadInputCostPerTokenAboveThreshold = cacheReadInputCostPerTokenAboveThreshold
            self.priorityInputCostPerToken = priorityInputCostPerToken
            self.priorityOutputCostPerToken = priorityOutputCostPerToken
            self.priorityCacheReadInputCostPerToken = priorityCacheReadInputCostPerToken
            self.priorityLongContextRateMultiplier = priorityLongContextRateMultiplier
        }
    }

    struct ClaudePricing {
        let inputCostPerToken: Double
        let outputCostPerToken: Double
        let cacheCreationInputCostPerToken: Double
        let cacheReadInputCostPerToken: Double

        let thresholdTokens: Int?
        let inputCostPerTokenAboveThreshold: Double?
        let outputCostPerTokenAboveThreshold: Double?
        let cacheCreationInputCostPerTokenAboveThreshold: Double?
        let cacheReadInputCostPerTokenAboveThreshold: Double?
    }

    private struct ClaudeCostTokens {
        let input: Int
        let cacheRead: Int
        let cacheCreation: Int
        let cacheCreation1h: Int
        let output: Int
    }

    // Official USD per million tokens. Fast costs twice Standard at the same context length.
    // https://developers.openai.com/api/docs/pricing.md (2026-12-24)
    private static func standardAndFast(input: Double, cached: Double, output: Double) -> CodexPricing {
        CodexPricing(
            inputCostPerToken: input / 1e6,
            outputCostPerToken: output / 1e6,
            cacheReadInputCostPerToken: cached / 1e6,
            displayLabel: nil,
            thresholdTokens: self.codexPriorityInputTokenLimit,
            inputCostPerTokenAboveThreshold: input * 2 / 1e6,
            outputCostPerTokenAboveThreshold: output * 1.5 / 1e6,
            cacheReadInputCostPerTokenAboveThreshold: cached * 2 / 1e6,
            priorityInputCostPerToken: input * 2 / 1e6,
            priorityOutputCostPerToken: output * 2 / 1e6,
            priorityCacheReadInputCostPerToken: cached * 2 / 1e6,
            priorityLongContextRateMultiplier: 2)
    }

    private static let codexOfficial: [String: CodexPricing] = [
        "gpt-6.3-astra": standardAndFast(input: 8, cached: 0.4, output: 40),
        "gpt-6.2-astra": standardAndFast(input: 8, cached: 0.4, output: 40),
        "gpt-6.2-sol": standardAndFast(input: 2, cached: 0.1, output: 10),
        "gpt-6.1-terra": standardAndFast(input: 1, cached: 0.05, output: 5),
        "gpt-6.1-sol": standardAndFast(input: 2, cached: 0.1, output: 10),
        "gpt-6-astra": standardAndFast(input: 10, cached: 1, output: 50),
        "gpt-6-sol": standardAndFast(input: 2, cached: 0.2, output: 10),
        "gpt-6-luna": standardAndFast(input: 0.1, cached: 0.01, output: 0.5),
        "gpt-5.6-sol": standardAndFast(input: 5, cached: 0.5, output: 30),
        "gpt-5.6-terra": standardAndFast(input: 2, cached: 0.2, output: 12),
        "gpt-5.6-luna": standardAndFast(input: 0.2, cached: 0.02, output: 1.2),
    ]

    // Use the local report day, never a snapshot suffix, to select historical request rates.
    // Boundaries and sources: docs/CODEX_MODEL_PRICING.md.
    private static let codexHistorical: [String: CodexPricing] = [
        "gpt-5.6-sol": standardAndFast(input: 4, cached: 0.4, output: 20),
        "gpt-5.6-terra": standardAndFast(input: 2.5, cached: 0.25, output: 15),
        "gpt-5.6-luna": standardAndFast(input: 1, cached: 0.1, output: 6),
    ]

    private static func officialCodexPricing(_ key: String, day: String?) -> CodexPricing? {
        if let day, key.hasPrefix("gpt-5.6-") {
            if key == "gpt-5.6-sol" {
                if day >= "2026-08-21" && day < "2026-11-30" { return self.codexHistorical[key] }
            } else if day < "2026-07-30" {
                return self.codexHistorical[key]
            }
        }
        return self.codexOfficial[key]
    }

    private static let codex: [String: CodexPricing] = codexOfficial.merging([
        "gpt-5": CodexPricing(
            inputCostPerToken: 1.25e-6,
            outputCostPerToken: 1e-5,
            cacheReadInputCostPerToken: 1.25e-7,
            displayLabel: nil),
        "gpt-5-codex": CodexPricing(
            inputCostPerToken: 1.25e-6,
            outputCostPerToken: 1e-5,
            cacheReadInputCostPerToken: 1.25e-7,
            displayLabel: nil),
        "gpt-5-mini": CodexPricing(
            inputCostPerToken: 2.5e-7,
            outputCostPerToken: 2e-6,
            cacheReadInputCostPerToken: 2.5e-8,
            displayLabel: nil),
        "gpt-5-nano": CodexPricing(
            inputCostPerToken: 5e-8,
            outputCostPerToken: 4e-7,
            cacheReadInputCostPerToken: 5e-9,
            displayLabel: nil),
        "gpt-5-pro": CodexPricing(
            inputCostPerToken: 1.5e-5,
            outputCostPerToken: 1.2e-4,
            cacheReadInputCostPerToken: nil,
            displayLabel: nil),
        "gpt-5.1": CodexPricing(
            inputCostPerToken: 1.25e-6,
            outputCostPerToken: 1e-5,
            cacheReadInputCostPerToken: 1.25e-7,
            displayLabel: nil,
            priorityInputCostPerToken: 2.5e-6,
            priorityOutputCostPerToken: 2e-5,
            priorityCacheReadInputCostPerToken: 2.5e-7),
        "gpt-5.1-codex": CodexPricing(
            inputCostPerToken: 1.25e-6,
            outputCostPerToken: 1e-5,
            cacheReadInputCostPerToken: 1.25e-7,
            displayLabel: nil),
        "gpt-5.1-codex-max": CodexPricing(
            inputCostPerToken: 1.25e-6,
            outputCostPerToken: 1e-5,
            cacheReadInputCostPerToken: 1.25e-7,
            displayLabel: nil),
        "gpt-5.1-codex-mini": CodexPricing(
            inputCostPerToken: 2.5e-7,
            outputCostPerToken: 2e-6,
            cacheReadInputCostPerToken: 2.5e-8,
            displayLabel: nil),
        "gpt-5.2": CodexPricing(
            inputCostPerToken: 1.75e-6,
            outputCostPerToken: 1.4e-5,
            cacheReadInputCostPerToken: 1.75e-7,
            displayLabel: nil,
            priorityInputCostPerToken: 3.5e-6,
            priorityOutputCostPerToken: 2.8e-5,
            priorityCacheReadInputCostPerToken: 3.5e-7),
        "gpt-5.2-codex": CodexPricing(
            inputCostPerToken: 1.75e-6,
            outputCostPerToken: 1.4e-5,
            cacheReadInputCostPerToken: 1.75e-7,
            displayLabel: nil),
        "gpt-5.2-pro": CodexPricing(
            inputCostPerToken: 2.1e-5,
            outputCostPerToken: 1.68e-4,
            cacheReadInputCostPerToken: nil,
            displayLabel: nil),
        "gpt-5.3-codex": CodexPricing(
            inputCostPerToken: 1.75e-6,
            outputCostPerToken: 1.4e-5,
            cacheReadInputCostPerToken: 1.75e-7,
            displayLabel: nil),
        "gpt-5.4": CodexPricing(
            inputCostPerToken: 2.5e-6,
            outputCostPerToken: 1.5e-5,
            cacheReadInputCostPerToken: 2.5e-7,
            displayLabel: nil,
            thresholdTokens: 272_000,
            inputCostPerTokenAboveThreshold: 5e-6,
            outputCostPerTokenAboveThreshold: 2.25e-5,
            cacheReadInputCostPerTokenAboveThreshold: 5e-7,
            priorityInputCostPerToken: 5e-6,
            priorityOutputCostPerToken: 3e-5,
            priorityCacheReadInputCostPerToken: 5e-7),
        "gpt-5.4-mini": CodexPricing(
            inputCostPerToken: 7.5e-7,
            outputCostPerToken: 4.5e-6,
            cacheReadInputCostPerToken: 7.5e-8,
            displayLabel: nil,
            priorityInputCostPerToken: 1.5e-6,
            priorityOutputCostPerToken: 9e-6,
            priorityCacheReadInputCostPerToken: 1.5e-7),
        "gpt-5.4-nano": CodexPricing(
            inputCostPerToken: 2e-7,
            outputCostPerToken: 1.25e-6,
            cacheReadInputCostPerToken: 2e-8,
            displayLabel: nil),
        "gpt-5.4-pro": CodexPricing(
            inputCostPerToken: 3e-5,
            outputCostPerToken: 1.8e-4,
            cacheReadInputCostPerToken: nil,
            displayLabel: nil,
            thresholdTokens: 272_000,
            inputCostPerTokenAboveThreshold: 6e-5,
            outputCostPerTokenAboveThreshold: 2.7e-4,
            cacheReadInputCostPerTokenAboveThreshold: 6e-5),
        "gpt-5.5": CodexPricing(
            inputCostPerToken: 5e-6,
            outputCostPerToken: 3e-5,
            cacheReadInputCostPerToken: 5e-7,
            displayLabel: nil,
            thresholdTokens: 272_000,
            inputCostPerTokenAboveThreshold: 1e-5,
            outputCostPerTokenAboveThreshold: 4.5e-5,
            cacheReadInputCostPerTokenAboveThreshold: 1e-6,
            priorityInputCostPerToken: 1.25e-5,
            priorityOutputCostPerToken: 7.5e-5,
            priorityCacheReadInputCostPerToken: 1.25e-6),
        "gpt-5.5-pro": CodexPricing(
            inputCostPerToken: 3e-5,
            outputCostPerToken: 1.8e-4,
            cacheReadInputCostPerToken: nil,
            displayLabel: nil,
            thresholdTokens: 272_000,
            inputCostPerTokenAboveThreshold: 6e-5,
            outputCostPerTokenAboveThreshold: 2.7e-4,
            cacheReadInputCostPerTokenAboveThreshold: 6e-5),
    ], uniquingKeysWith: { official, _ in official })

    static func codexBuiltInPricingFingerprint() -> String {
        var parts = [
            "costPolicyVersion=10", // Reparse native and nested service tiers, then reprice dated requests.
            "priorityInputTokenLimit=\(self.codexPriorityInputTokenLimit)",
            "officialPricingModels=\(self.codexOfficial.keys.sorted().joined(separator: ","))",
        ]
        let allRates = self.codex.merging(
            Dictionary(uniqueKeysWithValues: self.codexHistorical.map { ("historical-" + $0.key, $0.value) }),
            uniquingKeysWith: { current, _ in current })
        for model in allRates.keys.sorted() {
            guard let pricing = allRates[model] else { continue }
            parts.append([
                "model=\(model)",
                self.optionalPricingFingerprint(pricing.inputCostPerToken),
                self.optionalPricingFingerprint(pricing.outputCostPerToken),
                self.optionalPricingFingerprint(pricing.cacheReadInputCostPerToken),
                pricing.displayLabel ?? "nil",
                pricing.thresholdTokens.map(String.init) ?? "nil",
                self.optionalPricingFingerprint(pricing.inputCostPerTokenAboveThreshold),
                self.optionalPricingFingerprint(pricing.outputCostPerTokenAboveThreshold),
                self.optionalPricingFingerprint(pricing.cacheReadInputCostPerTokenAboveThreshold),
                self.optionalPricingFingerprint(pricing.priorityInputCostPerToken),
                self.optionalPricingFingerprint(pricing.priorityOutputCostPerToken),
                self.optionalPricingFingerprint(pricing.priorityCacheReadInputCostPerToken),
                self.optionalPricingFingerprint(pricing.priorityLongContextRateMultiplier),
            ].joined(separator: "|"))
        }
        return parts.joined(separator: "\n")
    }

    private static func optionalPricingFingerprint(_ value: Double?) -> String {
        guard let value else { return "nil" }
        return String(format: "%.17g", value)
    }

    // https://platform.claude.com/docs/en/about-claude/pricing (2026-12-24), USD per million.
    // Read discounts differ by model. A five-minute write costs 1.25 times input.
    private static func claudeFlat(input: Double, read: Double, output: Double) -> ClaudePricing {
        ClaudePricing(
            inputCostPerToken: input / 1e6,
            outputCostPerToken: output / 1e6,
            cacheCreationInputCostPerToken: input * 1.25 / 1e6,
            cacheReadInputCostPerToken: read / 1e6,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil)
    }

    private static let claudeOfficial: [String: ClaudePricing] = [
        "claude-fable-5-2": claudeFlat(input: 8, read: 0.2, output: 40),
        "claude-mythos-5-2": claudeFlat(input: 8, read: 0.2, output: 40),
        "claude-fable-5-1": claudeFlat(input: 10, read: 0.25, output: 50),
        "claude-mythos-5-1": claudeFlat(input: 10, read: 0.25, output: 50),
        "claude-fable-5": claudeFlat(input: 10, read: 1, output: 50),
        "claude-mythos-5": claudeFlat(input: 10, read: 1, output: 50),
        "claude-opus-5-6": claudeFlat(input: 4, read: 0.2, output: 20),
        "claude-opus-5-5": claudeFlat(input: 4, read: 0.2, output: 20),
        "claude-opus-5": claudeFlat(input: 5, read: 0.5, output: 25),
        "claude-sonnet-5-6": claudeFlat(input: 2, read: 0.1, output: 10),
        "claude-sonnet-5-5": claudeFlat(input: 2, read: 0.1, output: 10),
        "claude-sonnet-5": claudeFlat(input: 2, read: 0.2, output: 10),
        "claude-haiku-5-5": ClaudePricing(
            inputCostPerToken: 1e-7,
            outputCostPerToken: 5e-7,
            cacheCreationInputCostPerToken: 1.25e-7,
            cacheReadInputCostPerToken: 1e-8,
            thresholdTokens: 100_000,
            inputCostPerTokenAboveThreshold: 5e-7,
            outputCostPerTokenAboveThreshold: 2.5e-6,
            cacheCreationInputCostPerTokenAboveThreshold: 6.25e-7,
            cacheReadInputCostPerTokenAboveThreshold: 5e-8),
    ]

    private static let claudeFastModels: Set<String> = [
        "claude-fable-5-2", "claude-mythos-5-2", "claude-opus-5-6", "claude-opus-5-5", "claude-opus-5",
    ]

    // Known legacy snapshots can also appear with a provider suffix such as @default.
    private static let claudeSnapshots: [String: String] = [
        "claude-haiku-4-5-20251001": "claude-haiku-4-5",
        "claude-opus-4-5-20251101": "claude-opus-4-5",
        "claude-opus-4-6-20260205": "claude-opus-4-6",
        "claude-sonnet-4-5-20250929": "claude-sonnet-4-5",
    ]

    private static let claude: [String: ClaudePricing] = [
        "claude-haiku-4-5": ClaudePricing(
            inputCostPerToken: 1e-6,
            outputCostPerToken: 5e-6,
            cacheCreationInputCostPerToken: 1.25e-6,
            cacheReadInputCostPerToken: 1e-7,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-opus-4-5": ClaudePricing(
            inputCostPerToken: 5e-6,
            outputCostPerToken: 2.5e-5,
            cacheCreationInputCostPerToken: 6.25e-6,
            cacheReadInputCostPerToken: 5e-7,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-opus-4-6": ClaudePricing(
            inputCostPerToken: 5e-6,
            outputCostPerToken: 2.5e-5,
            cacheCreationInputCostPerToken: 6.25e-6,
            cacheReadInputCostPerToken: 5e-7,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-opus-4-7": ClaudePricing(
            inputCostPerToken: 5e-6,
            outputCostPerToken: 2.5e-5,
            cacheCreationInputCostPerToken: 6.25e-6,
            cacheReadInputCostPerToken: 5e-7,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-opus-4-8": ClaudePricing(
            inputCostPerToken: 5e-6,
            outputCostPerToken: 2.5e-5,
            cacheCreationInputCostPerToken: 6.25e-6,
            cacheReadInputCostPerToken: 5e-7,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-sonnet-4-5": ClaudePricing(
            inputCostPerToken: 3e-6,
            outputCostPerToken: 1.5e-5,
            cacheCreationInputCostPerToken: 3.75e-6,
            cacheReadInputCostPerToken: 3e-7,
            thresholdTokens: 200_000,
            inputCostPerTokenAboveThreshold: 6e-6,
            outputCostPerTokenAboveThreshold: 2.25e-5,
            cacheCreationInputCostPerTokenAboveThreshold: 7.5e-6,
            cacheReadInputCostPerTokenAboveThreshold: 6e-7),
        "claude-sonnet-4-6": ClaudePricing(
            inputCostPerToken: 3e-6,
            outputCostPerToken: 1.5e-5,
            cacheCreationInputCostPerToken: 3.75e-6,
            cacheReadInputCostPerToken: 3e-7,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-opus-4-20250514": ClaudePricing(
            inputCostPerToken: 1.5e-5,
            outputCostPerToken: 7.5e-5,
            cacheCreationInputCostPerToken: 1.875e-5,
            cacheReadInputCostPerToken: 1.5e-6,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-opus-4-1": ClaudePricing(
            inputCostPerToken: 1.5e-5,
            outputCostPerToken: 7.5e-5,
            cacheCreationInputCostPerToken: 1.875e-5,
            cacheReadInputCostPerToken: 1.5e-6,
            thresholdTokens: nil,
            inputCostPerTokenAboveThreshold: nil,
            outputCostPerTokenAboveThreshold: nil,
            cacheCreationInputCostPerTokenAboveThreshold: nil,
            cacheReadInputCostPerTokenAboveThreshold: nil),
        "claude-sonnet-4-20250514": ClaudePricing(
            inputCostPerToken: 3e-6,
            outputCostPerToken: 1.5e-5,
            cacheCreationInputCostPerToken: 3.75e-6,
            cacheReadInputCostPerToken: 3e-7,
            thresholdTokens: 200_000,
            inputCostPerTokenAboveThreshold: 6e-6,
            outputCostPerTokenAboveThreshold: 2.25e-5,
            cacheCreationInputCostPerTokenAboveThreshold: 7.5e-6,
            cacheReadInputCostPerTokenAboveThreshold: 6e-7),
    ]

    private static let codexDisplayLabels: [String: String] = [
        "gpt-5.3-codex-spark": "Research Preview"
    ]

    private static let claudeFullContextStandardPricingCutoff = Date(timeIntervalSince1970: 1_773_360_000)
    private static let claudeHistoricalLongContext: [String: ClaudePricing] = [
        "claude-opus-4-6": ClaudePricing(
            inputCostPerToken: 5e-6,
            outputCostPerToken: 2.5e-5,
            cacheCreationInputCostPerToken: 6.25e-6,
            cacheReadInputCostPerToken: 5e-7,
            thresholdTokens: 200_000,
            inputCostPerTokenAboveThreshold: 1e-5,
            outputCostPerTokenAboveThreshold: 3.75e-5,
            cacheCreationInputCostPerTokenAboveThreshold: 1.25e-5,
            cacheReadInputCostPerTokenAboveThreshold: 1e-6),
        "claude-sonnet-4-6": ClaudePricing(
            inputCostPerToken: 3e-6,
            outputCostPerToken: 1.5e-5,
            cacheCreationInputCostPerToken: 3.75e-6,
            cacheReadInputCostPerToken: 3e-7,
            thresholdTokens: 200_000,
            inputCostPerTokenAboveThreshold: 6e-6,
            outputCostPerTokenAboveThreshold: 2.25e-5,
            cacheCreationInputCostPerTokenAboveThreshold: 7.5e-6,
            cacheReadInputCostPerTokenAboveThreshold: 6e-7),
    ]

    private static let codexModelsDevProviderID = "openai"
    private static let claudeModelsDevProviderID = "anthropic"

    static func normalizeCodexModel(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("openai/") {
            trimmed = String(trimmed.dropFirst("openai/".count))
        }

        if trimmed == "gpt-5.6" { return "gpt-5.6-sol" }
        if self.codex[trimmed] != nil {
            return trimmed
        }

        if let datedSuffix = trimmed.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) {
            let base = String(trimmed[..<datedSuffix.lowerBound])
            if base == "gpt-5.6" { return "gpt-5.6-sol" }
            if self.codex[base] != nil {
                return base
            }
        }
        return trimmed
    }

    static func codexDisplayLabel(model: String) -> String? {
        let key = self.normalizeCodexModel(model)
        return self.codex[key]?.displayLabel ?? self.codexDisplayLabels[key]
    }

    static func normalizeClaudeModel(_ raw: String) -> String {
        // Most cached rows already carry a canonical ID or a known snapshot.
        if self.claudeOfficial[raw] != nil || self.claude[raw] != nil { return raw }
        if let canonical = self.claudeSnapshots[raw] { return canonical }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("anthropic.") || trimmed.hasPrefix("anthropic/") {
            trimmed = String(trimmed.dropFirst("anthropic.".count))
        }

        if let lastDot = trimmed.lastIndex(of: "."),
           trimmed.contains("claude-")
        {
            let tail = String(trimmed[trimmed.index(after: lastDot)...])
            if tail.hasPrefix("claude-") {
                trimmed = tail
            }
        }

        if trimmed.utf8.contains(UInt8(ascii: ":")),
           let vRange = trimmed.range(of: #"-v\d+:\d+$"#, options: .regularExpression)
        {
            trimmed.removeSubrange(vRange)
        }
        if let separator = trimmed.lastIndex(where: { $0 == "-" || $0 == "@" }) {
            let suffix = trimmed[trimmed.index(after: separator)...]
            let isDefault = trimmed[separator] == "@" && suffix == "default"
            let isDate = suffix.unicodeScalars.count == 8
                && suffix.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains)
            if isDefault || isDate {
                let base = String(trimmed[..<separator])
                if self.claudeOfficial[base] != nil || self.claude[base] != nil || self.claudeSnapshots[base] != nil {
                    return base
                }
            }
        }

        return trimmed
    }

    static func codexCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        pricingDay: String? = nil,
        modelsDevCatalog: ModelsDevCatalog? = nil,
        modelsDevCacheRoot: URL? = nil) -> Double?
    {
        let key = self.normalizeCodexModel(model)
        if let pricing = self.officialCodexPricing(key, day: pricingDay) {
            return self.codexCostUSD(
                pricing: pricing, inputTokens: inputTokens,
                cachedInputTokens: cachedInputTokens, outputTokens: outputTokens)
        }
        if let lookup = self.modelsDevLookup(
            providerID: self.codexModelsDevProviderID,
            model: model,
            catalog: modelsDevCatalog,
            cacheRoot: modelsDevCacheRoot)
        {
            return self.codexCostUSD(
                pricing: lookup.pricing,
                bundledPricing: self.codex[key],
                inputTokens: inputTokens,
                cachedInputTokens: cachedInputTokens,
                outputTokens: outputTokens)
        }

        guard let pricing = self.codex[key] else { return nil }
        return self.codexCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens)
    }

    static func codexPriorityCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int = 0,
        outputTokens: Int,
        pricingDay: String? = nil) -> Double?
    {
        let key = self.normalizeCodexModel(model)
        if let pricingDay, key.hasPrefix("gpt-5.6-"),
           pricingDay < "2026-07-30" || (inputTokens > self.codexPriorityInputTokenLimit && pricingDay < "2026-08-05")
        {
            return nil
        }
        guard let pricing = self.officialCodexPricing(key, day: pricingDay) ?? self.codex[key],
              let priorityInputCostPerToken = pricing.priorityInputCostPerToken,
              let priorityOutputCostPerToken = pricing.priorityOutputCostPerToken
        else { return nil }
        if max(0, inputTokens) > self.codexPriorityInputTokenLimit {
            guard let multiplier = pricing.priorityLongContextRateMultiplier else { return nil }
            return self.codexCostUSD(
                pricing: pricing,
                inputTokens: inputTokens,
                cachedInputTokens: cachedInputTokens,
                outputTokens: outputTokens) * multiplier
        }

        let priorityPricing = CodexPricing(
            inputCostPerToken: priorityInputCostPerToken,
            outputCostPerToken: priorityOutputCostPerToken,
            cacheReadInputCostPerToken: pricing.priorityCacheReadInputCostPerToken,
            displayLabel: nil)
        return self.codexCostUSD(
            pricing: priorityPricing,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens)
    }

    static func codexUltrafastCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int = 0,
        outputTokens: Int,
        pricingDate: Date? = nil) -> Double?
    {
        let key = self.normalizeCodexModel(model)
        let multiplier: Double
        switch key {
        case "gpt-6-astra", "gpt-6.1-sol":
            multiplier = 6
        case "gpt-6.2-astra", "gpt-6.2-sol":
            // The introductory rate ends on 2027-03-01 at 00:00 Pacific (08:00 UTC).
            guard let pricingDate else { return nil }
            multiplier = pricingDate.timeIntervalSince1970 < 1_803_888_000 ? 3 : 6
        default:
            return nil
        }
        guard let pricing = self.codexOfficial[key] else { return nil }
        return self.codexCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens) * multiplier
    }

    private static func codexCostUSD(
        pricing: CodexPricing,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int) -> Double
    {
        let cached = min(max(0, cachedInputTokens), max(0, inputTokens))
        let nonCached = max(0, inputTokens - cached)
        let cachedRate = pricing.cacheReadInputCostPerToken ?? pricing.inputCostPerToken

        let usesLongContextRates = pricing.thresholdTokens.map { max(0, inputTokens) > $0 } ?? false
        let inputRate = usesLongContextRates
            ? pricing.inputCostPerTokenAboveThreshold ?? pricing.inputCostPerToken
            : pricing.inputCostPerToken
        let cachedInputRate = usesLongContextRates
            ? pricing.cacheReadInputCostPerTokenAboveThreshold ?? cachedRate
            : cachedRate
        let outputRate = usesLongContextRates
            ? pricing.outputCostPerTokenAboveThreshold ?? pricing.outputCostPerToken
            : pricing.outputCostPerToken

        return (Double(nonCached) * inputRate)
            + (Double(cached) * cachedInputRate)
            + (Double(max(0, outputTokens)) * outputRate)
    }

    private static func codexCostUSD(
        pricing: ModelsDevPricingInfo,
        bundledPricing: CodexPricing? = nil,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int) -> Double
    {
        // Fill the bundled context tier only when the catalog omits the whole block.
        // An explicit partial block keeps the catalog's own base-rate fallback semantics.
        let contextFallback = pricing.thresholdTokens == nil ? bundledPricing : nil
        return self.codexCostUSD(
            pricing: CodexPricing(
                inputCostPerToken: pricing.inputCostPerToken,
                outputCostPerToken: pricing.outputCostPerToken,
                cacheReadInputCostPerToken: pricing.cacheReadInputCostPerToken,
                displayLabel: nil,
                thresholdTokens: bundledPricing?.thresholdTokens ?? pricing.thresholdTokens,
                inputCostPerTokenAboveThreshold: pricing.inputCostPerTokenAboveThreshold
                    ?? contextFallback?.inputCostPerTokenAboveThreshold,
                outputCostPerTokenAboveThreshold: pricing.outputCostPerTokenAboveThreshold
                    ?? contextFallback?.outputCostPerTokenAboveThreshold,
                cacheReadInputCostPerTokenAboveThreshold: pricing.cacheReadInputCostPerTokenAboveThreshold
                    ?? contextFallback?.cacheReadInputCostPerTokenAboveThreshold),
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens)
    }

    static func claudeCostUSD(
        model: String,
        inputTokens: Int,
        cacheReadInputTokens: Int,
        cacheCreationInputTokens: Int,
        cacheCreationInputTokens1h: Int = 0,
        outputTokens: Int,
        isFast: Bool = false,
        pricingDate: Date? = nil,
        modelsDevCatalog: ModelsDevCatalog? = nil,
        modelsDevCacheRoot: URL? = nil) -> Double?
    {
        let tokens = ClaudeCostTokens(
            input: inputTokens,
            cacheRead: cacheReadInputTokens,
            cacheCreation: cacheCreationInputTokens,
            cacheCreation1h: cacheCreationInputTokens1h,
            output: outputTokens)
        let key = self.normalizeClaudeModel(model)
        // Only response usage.speed identifies Fast billing. A catalog Standard price is not a fallback.
        if isFast {
            if key == "claude-opus-4-8", let pricingDate,
               (1_779_926_400..<1_795_996_800).contains(pricingDate.timeIntervalSince1970),
               let pricing = self.claude[key]
            {
                // Available 2026-05-28 until removal on 2026-11-30.
                return self.claudeCostUSD(pricing: pricing, tokens: tokens) * 2
            }
            guard self.claudeFastModels.contains(key), let pricing = self.claudeOfficial[key] else { return nil }
            return self.claudeCostUSD(pricing: pricing, tokens: tokens) * 2
        }
        if let pricing = self.claudeOfficial[key] {
            // Sonnet 5.5 cache reads fell from $0.20 to $0.10 per million on 2026-10-07 UTC.
            if key == "claude-sonnet-5-5", let pricingDate, pricingDate.timeIntervalSince1970 < 1_791_331_200 {
                return self.claudeCostUSD(pricing: self.claudeFlat(input: 2, read: 0.2, output: 10), tokens: tokens)
            }
            return self.claudeCostUSD(pricing: pricing, tokens: tokens)
        }
        if let pricingDate,
           let historicalPricing = self.claudeHistoricalLongContext[key],
           let currentPricing = self.claude[key]
        {
            return self.claudeCostUSD(
                pricing: pricingDate < self.claudeFullContextStandardPricingCutoff
                    ? historicalPricing
                    : currentPricing,
                tokens: tokens)
        }
        if let lookup = self.modelsDevLookup(
            providerID: self.claudeModelsDevProviderID,
            model: model,
            catalog: modelsDevCatalog,
            cacheRoot: modelsDevCacheRoot)
        {
            return self.claudeCostUSD(
                pricing: lookup.pricing,
                tokens: tokens)
        }

        guard let pricing = self.claude[self.claudeSnapshots[key] ?? key] else { return nil }
        return self.claudeCostUSD(
            pricing: pricing,
            tokens: tokens)
    }

    private static func claudeCostUSD(
        pricing: ClaudePricing,
        tokens: ClaudeCostTokens) -> Double
    {
        let input = max(0, tokens.input)
        let cacheRead = max(0, tokens.cacheRead)
        let cacheCreationTotal = max(0, tokens.cacheCreation)
        let cacheCreation1h = min(max(0, tokens.cacheCreation1h), cacheCreationTotal)
        let cacheCreation5m = cacheCreationTotal - cacheCreation1h
        let usesLongContextRates = pricing.thresholdTokens.map {
            input > $0 || cacheRead > $0 - input || cacheCreationTotal > $0 - input - cacheRead
        } ?? false
        let inputRate = usesLongContextRates
            ? pricing.inputCostPerTokenAboveThreshold ?? pricing.inputCostPerToken
            : pricing.inputCostPerToken
        let cacheReadRate = usesLongContextRates
            ? pricing.cacheReadInputCostPerTokenAboveThreshold ?? pricing.cacheReadInputCostPerToken
            : pricing.cacheReadInputCostPerToken
        let cacheCreation5mRate = usesLongContextRates
            ? pricing.cacheCreationInputCostPerTokenAboveThreshold ?? pricing.cacheCreationInputCostPerToken
            : pricing.cacheCreationInputCostPerToken
        let outputRate = usesLongContextRates
            ? pricing.outputCostPerTokenAboveThreshold ?? pricing.outputCostPerToken
            : pricing.outputCostPerToken

        return Double(input) * inputRate
            + Double(cacheRead) * cacheReadRate
            + Double(cacheCreation5m) * cacheCreation5mRate
            + Double(cacheCreation1h) * inputRate * 2
            + Double(max(0, tokens.output)) * outputRate
    }

    private static func claudeCostUSD(
        pricing: ModelsDevPricingInfo,
        tokens: ClaudeCostTokens) -> Double
    {
        self.claudeCostUSD(
            pricing: ClaudePricing(
                inputCostPerToken: pricing.inputCostPerToken,
                outputCostPerToken: pricing.outputCostPerToken,
                cacheCreationInputCostPerToken: pricing.cacheCreationInputCostPerToken ?? pricing.inputCostPerToken,
                cacheReadInputCostPerToken: pricing.cacheReadInputCostPerToken ?? pricing.inputCostPerToken,
                thresholdTokens: pricing.thresholdTokens,
                inputCostPerTokenAboveThreshold: pricing.inputCostPerTokenAboveThreshold,
                outputCostPerTokenAboveThreshold: pricing.outputCostPerTokenAboveThreshold,
                cacheCreationInputCostPerTokenAboveThreshold: pricing.cacheCreationInputCostPerTokenAboveThreshold,
                cacheReadInputCostPerTokenAboveThreshold: pricing.cacheReadInputCostPerTokenAboveThreshold),
            tokens: tokens)
    }

    static func modelsDevCatalog(now: Date = Date(), cacheRoot: URL? = nil) -> ModelsDevCatalog? {
        ModelsDevCache.load(now: now, cacheRoot: cacheRoot).artifact?.catalog
    }

    private static func modelsDevLookup(
        providerID: String,
        model: String,
        catalog: ModelsDevCatalog?,
        cacheRoot: URL?) -> ModelsDevPricingLookup?
    {
        if let catalog {
            return catalog.pricing(providerID: providerID, modelID: model)
        }

        return ModelsDevPricingPipeline.lookup(
            providerID: providerID,
            modelID: model,
            cacheRoot: cacheRoot)
    }
}
