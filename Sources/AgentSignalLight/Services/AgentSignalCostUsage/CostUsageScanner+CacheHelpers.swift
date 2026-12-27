#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension CostUsageScanner {
    static func codexRowsByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange) -> [String: [String: [CodexUsageRow]]]
    {
        var rowsByDayModel: [String: [String: [CodexUsageRow]]] = [:]
        for usage in cache.files.values {
            for row in usage.codexRows ?? [] {
                guard CostUsageDayRange.isInRange(dayKey: row.day, since: range.sinceKey, until: range.untilKey)
                else { continue }
                rowsByDayModel[row.day, default: [:]][row.model, default: []].append(row)
            }
        }
        return rowsByDayModel
    }

    static func codexRowsByDayModel(
        rows: [CodexUsageRow],
        range: CostUsageDayRange) -> [String: [String: [CodexUsageRow]]]
    {
        var rowsByDayModel: [String: [String: [CodexUsageRow]]] = [:]
        for row in rows {
            guard CostUsageDayRange.isInRange(dayKey: row.day, since: range.sinceKey, until: range.untilKey)
            else { continue }
            rowsByDayModel[row.day, default: [:]][row.model, default: []].append(row)
        }
        return rowsByDayModel
    }

    static func codexCostNanosByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange) -> [String: [String: Int64]]
    {
        self.codexNanosByDayModel(cache: cache, range: range) { $0.codexCostNanos }
    }

    static func codexPrioritySurchargeNanosByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange) -> [String: [String: Int64]]
    {
        self.codexNanosByDayModel(cache: cache, range: range) { $0.codexPrioritySurchargeNanos }
    }

    static func codexStandardCostNanosByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange) -> [String: [String: Int64]]
    {
        self.codexNanosByDayModel(cache: cache, range: range) { $0.codexStandardCostNanos }
    }

    static func codexPriorityCostNanosByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange) -> [String: [String: Int64]]
    {
        self.codexNanosByDayModel(cache: cache, range: range) { $0.codexPriorityCostNanos }
    }

    static func codexStandardTokensByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange) -> [String: [String: Int]]
    {
        self.codexIntByDayModel(cache: cache, range: range) { $0.codexStandardTokens }
    }

    static func codexPriorityTokensByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange) -> [String: [String: Int]]
    {
        self.codexIntByDayModel(cache: cache, range: range) { $0.codexPriorityTokens }
    }

    static func codexNanosByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        keyPath: (CostUsageFileUsage) -> [String: [String: Int64]]?) -> [String: [String: Int64]]
    {
        var out: [String: [String: Int64]] = [:]
        for usage in cache.files.values {
            for (day, models) in keyPath(usage) ?? [:] {
                guard CostUsageDayRange.isInRange(dayKey: day, since: range.sinceKey, until: range.untilKey)
                else { continue }
                for (model, value) in models {
                    let (sum, overflow) = (out[day]?[model] ?? 0).addingReportingOverflow(value)
                    out[day, default: [:]][model] = overflow ? nil : sum
                }
            }
        }
        return out
    }

    static func codexIntByDayModel(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        keyPath: (CostUsageFileUsage) -> [String: [String: Int]]?) -> [String: [String: Int]]
    {
        var out: [String: [String: Int]] = [:]
        for usage in cache.files.values {
            for (day, models) in keyPath(usage) ?? [:] {
                guard CostUsageDayRange.isInRange(dayKey: day, since: range.sinceKey, until: range.untilKey)
                else { continue }
                for (model, value) in models {
                    out[day, default: [:]][model, default: 0] += value
                }
            }
        }
        return out
    }

    static func codexRowsCostUSD(
        rows: [CodexUsageRow],
        modelsDevCatalog: ModelsDevCatalog?,
        modelsDevCacheRoot: URL?) -> Double?
    {
        var total: Double = 0
        var seen = false
        for row in rows {
            guard let cost = self.codexRequestCostUSD(
                row, priorityMetadata: nil, modelsDevCatalog: modelsDevCatalog,
                modelsDevCacheRoot: modelsDevCacheRoot)
            else { continue }
            total += cost
            seen = true
        }
        return seen ? total : nil
    }

    static func codexPrioritySurchargeUSD(
        rows: [CodexUsageRow],
        priorityTurns: [String: CodexPriorityTurnMetadata],
        modelsDevCatalog: ModelsDevCatalog?,
        modelsDevCacheRoot: URL?) -> Double?
    {
        var total: Double = 0
        var seen = false
        for row in rows {
            guard row.canPrice, row.serviceTier != .ultrafast,
                  let turnID = row.turnID, let priorityMetadata = priorityTurns[turnID]
            else { continue }
            guard let priorityCost = self.codexRequestCostUSD(
                row, priorityMetadata: priorityMetadata, modelsDevCatalog: modelsDevCatalog,
                modelsDevCacheRoot: modelsDevCacheRoot)
            else { continue }
            // The legacy cache already includes native tiers. Only adjust for trace evidence,
            // including a cheaper model or a stale Standard catalog price.
            let baseCost = self.codexRequestCostUSD(
                row, priorityMetadata: nil, modelsDevCatalog: modelsDevCatalog,
                modelsDevCacheRoot: modelsDevCacheRoot)
            total += priorityCost - (baseCost ?? 0)
            seen = true
        }
        return seen ? total : nil
    }

    private static func isAccelerated(_ row: CodexUsageRow, _ metadata: CodexPriorityTurnMetadata?) -> Bool {
        metadata != nil || row.serviceTier == .priority || row.serviceTier == .ultrafast
    }

    private static func codexRequestCostUSD(
        _ row: CodexUsageRow,
        priorityMetadata: CodexPriorityTurnMetadata?,
        modelsDevCatalog: ModelsDevCatalog?,
        modelsDevCacheRoot: URL?) -> Double?
    {
        guard row.canPrice else { return nil }
        // A native Ultrafast request takes precedence over a turn-level Fast trace.
        if row.serviceTier == .ultrafast {
            return CostUsagePricing.codexUltrafastCostUSD(
                model: row.model, inputTokens: row.input, cachedInputTokens: row.cached,
                outputTokens: row.output, pricingDate: row.requestTimestamp)
        }
        if self.isAccelerated(row, priorityMetadata) {
            let traced = priorityMetadata?.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return CostUsagePricing.codexPriorityCostUSD(
                model: traced.isEmpty ? row.model : traced,
                inputTokens: row.input,
                cachedInputTokens: row.cached,
                outputTokens: row.output,
                pricingDay: row.day)
        }
        return CostUsagePricing.codexCostUSD(
            model: row.model,
            inputTokens: row.input,
            cachedInputTokens: row.cached,
            outputTokens: row.output,
            pricingDay: row.day,
            modelsDevCatalog: modelsDevCatalog,
            modelsDevCacheRoot: modelsDevCacheRoot)
    }

    struct CodexRowCostBreakdown {
        var standardCostUSD: Double = 0
        var priorityCostUSD: Double = 0
        var standardTokens: Int = 0
        var priorityTokens: Int = 0
        var unpricedTokens: Int = 0
        var standardUnpricedTokens: Int = 0
        var priorityUnpricedTokens: Int = 0
        var sawStandardCost = false
        var sawPriorityCost = false

        var optionalStandardCostUSD: Double? {
            self.sawStandardCost ? self.standardCostUSD : nil
        }

        var optionalPriorityCostUSD: Double? {
            self.sawPriorityCost ? self.priorityCostUSD : nil
        }

        var optionalStandardTokens: Int? {
            self.standardTokens > 0 ? self.standardTokens : nil
        }

        var optionalPriorityTokens: Int? {
            self.priorityTokens > 0 ? self.priorityTokens : nil
        }

        var totalCostUSD: Double? {
            guard self.sawStandardCost || self.sawPriorityCost else { return nil }
            return self.standardCostUSD + self.priorityCostUSD
        }

        var hasModeSplit: Bool {
            self.sawPriorityCost || self.priorityTokens > 0
        }
    }

    static func codexRowCostBreakdown(
        rows: [CodexUsageRow],
        priorityTurns: [String: CodexPriorityTurnMetadata],
        modelsDevCatalog: ModelsDevCatalog?,
        modelsDevCacheRoot: URL?) -> CodexRowCostBreakdown
    {
        var breakdown = CodexRowCostBreakdown()
        for row in rows {
            let tokenCount = row.tokenCount
            let priorityMetadata = row.turnID.flatMap { priorityTurns[$0] }
            let isPriority = self.isAccelerated(row, priorityMetadata)
            if isPriority {
                breakdown.priorityTokens += tokenCount
            } else {
                breakdown.standardTokens += tokenCount
            }
            if let price = self.codexRequestCostUSD(
                row, priorityMetadata: priorityMetadata, modelsDevCatalog: modelsDevCatalog,
                modelsDevCacheRoot: modelsDevCacheRoot)
            {
                if isPriority {
                    breakdown.priorityCostUSD += price
                    breakdown.sawPriorityCost = true
                } else {
                    breakdown.standardCostUSD += price
                    breakdown.sawStandardCost = true
                }
            } else {
                breakdown.unpricedTokens += tokenCount
                if isPriority {
                    breakdown.priorityUnpricedTokens += tokenCount
                } else {
                    breakdown.standardUnpricedTokens += tokenCount
                }
            }
        }
        return breakdown
    }

    // MARK: - File cache construction

    static func makeFileUsage(
        mtimeUnixMs: Int64,
        size: Int64,
        days: [String: [String: [Int]]],
        parsedBytes: Int64?,
        lastModel: String? = nil,
        lastTotals: CostUsageCodexTotals? = nil,
        lastCountedTotals: CostUsageCodexTotals? = nil,
        lastRawTotalsBaseline: CostUsageCodexTotals? = nil,
        hasDivergentTotals: Bool? = nil,
        lastCodexTurnID: String? = nil,
        codexTierState: CodexTierState? = nil,
        sessionId: String? = nil,
        forkedFromId: String? = nil,
        sourceGeneration: String? = nil,
        sourceStatFingerprint: Int64? = nil,
        sourceChangeTimeNanoseconds: Int64? = nil,
        committedPrefixFingerprint: String? = nil,
        codexInventoryOnly: Bool? = nil,
        codexDuplicateQuarantined: Bool? = nil,
        codexIdentityConflict: Bool? = nil,
        codexNoncontributingDuplicate: Bool? = nil,
        lastTokenEventEndOffset: Int64? = nil,
        lastTokenEventFingerprint: String? = nil,
        lastTokenEventTimestamp: Date? = nil,
        lastTokenEventTotalTokens: Int? = nil,
        tokenEventWatermarks: [CostUsageTokenEventWatermark]? = nil,
        codexCostNanos: [String: [String: Int64]]? = nil,
        codexPrioritySurchargeNanos: [String: [String: Int64]]? = nil,
        codexStandardCostNanos: [String: [String: Int64]]? = nil,
        codexPriorityCostNanos: [String: [String: Int64]]? = nil,
        codexStandardTokens: [String: [String: Int]]? = nil,
        codexPriorityTokens: [String: [String: Int]]? = nil,
        codexUnpricedTokens: [String: [String: Int]]? = nil,
        codexStandardUnpricedTokens: [String: [String: Int]]? = nil,
        codexPriorityUnpricedTokens: [String: [String: Int]]? = nil,
        codexTurnIDs: [String]? = nil,
        codexRows: [CodexUsageRow]? = nil,
        claudeRows: [ClaudeUsageRow]? = nil) -> CostUsageFileUsage
    {
        let retainedTokenEventWatermarks: [CostUsageTokenEventWatermark]? = tokenEventWatermarks.map { watermarks in
            guard let frontier = watermarks.max(by: { $0.endOffset < $1.endOffset }) else {
                return []
            }
            return [frontier]
        }
        return CostUsageFileUsage(
            mtimeUnixMs: mtimeUnixMs,
            size: size,
            days: days,
            parsedBytes: parsedBytes,
            lastModel: lastModel,
            lastTotals: lastTotals,
            lastCountedTotals: lastCountedTotals,
            lastRawTotalsBaseline: lastRawTotalsBaseline,
            hasDivergentTotals: hasDivergentTotals,
            lastCodexTurnID: lastCodexTurnID,
            codexTierState: codexTierState,
            sessionId: sessionId,
            forkedFromId: forkedFromId,
            sourceGeneration: sourceGeneration,
            sourceStatFingerprint: sourceStatFingerprint,
            sourceChangeTimeNanoseconds: sourceChangeTimeNanoseconds,
            committedPrefixFingerprint: committedPrefixFingerprint,
            codexInventoryOnly: codexInventoryOnly,
            codexDuplicateQuarantined: codexDuplicateQuarantined,
            codexIdentityConflict: codexIdentityConflict,
            codexNoncontributingDuplicate: codexNoncontributingDuplicate,
            lastTokenEventEndOffset: lastTokenEventEndOffset,
            lastTokenEventFingerprint: lastTokenEventFingerprint,
            lastTokenEventTimestamp: lastTokenEventTimestamp,
            lastTokenEventTotalTokens: lastTokenEventTotalTokens,
            tokenEventWatermarks: retainedTokenEventWatermarks,
            codexCostNanos: codexCostNanos,
            codexPrioritySurchargeNanos: codexPrioritySurchargeNanos,
            codexStandardCostNanos: codexStandardCostNanos,
            codexPriorityCostNanos: codexPriorityCostNanos,
            codexStandardTokens: codexStandardTokens,
            codexPriorityTokens: codexPriorityTokens,
            codexUnpricedTokens: codexUnpricedTokens,
            codexStandardUnpricedTokens: codexStandardUnpricedTokens,
            codexPriorityUnpricedTokens: codexPriorityUnpricedTokens,
            codexTurnIDs: codexTurnIDs,
            codexRows: codexRows,
            claudeRows: claudeRows)
    }

    static func needsCodexCostCache(_ usage: CostUsageFileUsage) -> Bool {
        !(usage.codexRows?.isEmpty ?? true)
            && (usage.codexCostNanos == nil || self.needsCodexModeSplitCache(usage))
    }

    static func needsCodexCostCache(_ usage: CostUsageFileUsage, range: CostUsageDayRange) -> Bool {
        guard let rows = usage.codexRows, !rows.isEmpty else { return false }
        return rows.contains {
            CostUsageDayRange.isInRange(dayKey: $0.day, since: range.sinceKey, until: range.untilKey)
        } && (usage.codexCostNanos == nil || Self.needsCodexModeSplitCache(usage))
    }

    static func needsCodexModeSplitCache(_ usage: CostUsageFileUsage) -> Bool {
        usage.codexStandardCostNanos == nil
            || usage.codexPriorityCostNanos == nil
            || usage.codexStandardTokens == nil
            || usage.codexPriorityTokens == nil
    }

    static func codexFileUsageWithCostCache(
        _ usage: CostUsageFileUsage,
        context: CodexFileScanContext) -> CostUsageFileUsage
    {
        guard let rows = usage.codexRows, !rows.isEmpty else { return usage }
        var migratedRows: [CodexUsageRow] = []
        var retainedRows: [CodexUsageRow] = []
        for row in rows {
            if CostUsageDayRange.isInRange(
                dayKey: row.day,
                since: context.range.scanSinceKey,
                until: context.range.scanUntilKey)
            {
                migratedRows.append(row)
            } else {
                retainedRows.append(row)
            }
        }
        guard !migratedRows.isEmpty else { return usage }

        let splitMaps = Self.codexModeSplitMaps(
            rows: migratedRows,
            range: context.range,
            priorityTurns: context.resources.priorityTurns,
            modelsDevCatalog: context.resources.modelsDevCatalog,
            modelsDevCacheRoot: context.resources.modelsDevCacheRoot)
        var updated = usage
        updated.codexCostNanos = Self.mergeMissingCostMaps(
            usage.codexCostNanos,
            Self.codexCostNanos(
                rows: migratedRows,
                range: context.range,
                modelsDevCatalog: context.resources.modelsDevCatalog,
                modelsDevCacheRoot: context.resources.modelsDevCacheRoot))
        updated.codexPrioritySurchargeNanos = Self.mergeMissingCostMaps(
            usage.codexPrioritySurchargeNanos,
            Self.codexPrioritySurchargeNanos(
                rows: migratedRows,
                range: context.range,
                priorityTurns: context.resources.priorityTurns,
                modelsDevCatalog: context.resources.modelsDevCatalog,
                modelsDevCacheRoot: context.resources.modelsDevCacheRoot))
        updated.codexStandardCostNanos = Self.mergeMissingCostMaps(
            usage.codexStandardCostNanos,
            splitMaps.standardCostNanos)
        updated.codexPriorityCostNanos = Self.mergeMissingCostMaps(
            usage.codexPriorityCostNanos,
            splitMaps.priorityCostNanos)
        updated.codexStandardTokens = Self.mergeMissingIntMaps(
            usage.codexStandardTokens,
            splitMaps.standardTokens)
        updated.codexPriorityTokens = Self.mergeMissingIntMaps(
            usage.codexPriorityTokens,
            splitMaps.priorityTokens)
        updated.codexUnpricedTokens = Self.mergeMissingIntMaps(usage.codexUnpricedTokens, splitMaps.unpricedTokens)
        updated.codexStandardUnpricedTokens = Self.mergeMissingIntMaps(usage.codexStandardUnpricedTokens, splitMaps.standardUnpricedTokens)
        updated.codexPriorityUnpricedTokens = Self.mergeMissingIntMaps(usage.codexPriorityUnpricedTokens, splitMaps.priorityUnpricedTokens)
        updated.codexTurnIDs = Self.mergeCodexTurnIDs(usage.codexTurnIDs, rows: migratedRows)
        updated.codexRows = retainedRows.isEmpty ? nil : retainedRows
        return updated
    }

    static func codexMergedCostMap(
        _ existing: [String: [String: Int64]]?,
        deltaRows: [CodexUsageRow],
        context: CodexFileScanContext) -> [String: [String: Int64]]?
    {
        self.mergeCostMaps(
            existing,
            self.codexCostNanos(
                rows: deltaRows,
                range: context.range,
                modelsDevCatalog: context.resources.modelsDevCatalog,
                modelsDevCacheRoot: context.resources.modelsDevCacheRoot))
    }

    static func codexMergedPrioritySurchargeMap(
        _ existing: [String: [String: Int64]]?,
        deltaRows: [CodexUsageRow],
        context: CodexFileScanContext) -> [String: [String: Int64]]?
    {
        self.mergeCostMaps(
            existing,
            self.codexPrioritySurchargeNanos(
                rows: deltaRows,
                range: context.range,
                priorityTurns: context.resources.priorityTurns,
                modelsDevCatalog: context.resources.modelsDevCatalog,
                modelsDevCacheRoot: context.resources.modelsDevCacheRoot))
    }

    static func codexCostNanos(
        rows: [CodexUsageRow],
        range: CostUsageDayRange,
        modelsDevCatalog: ModelsDevCatalog?,
        modelsDevCacheRoot: URL?) -> [String: [String: Int64]]?
    {
        let rowsByDayModel = Self.codexRowsByDayModel(rows: rows, range: range)
        var out: [String: [String: Int64]] = [:]
        for (day, models) in rowsByDayModel {
            for (model, rows) in models {
                guard let cost = Self.codexRowsCostUSD(
                    rows: rows,
                    modelsDevCatalog: modelsDevCatalog,
                    modelsDevCacheRoot: modelsDevCacheRoot)
                else { continue }
                if let nanos = Int64(exactly: (cost * Self.costScale).rounded()) {
                    out[day, default: [:]][model] = nanos
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    static func codexPrioritySurchargeNanos(
        rows: [CodexUsageRow],
        range: CostUsageDayRange,
        priorityTurns: [String: CodexPriorityTurnMetadata],
        modelsDevCatalog: ModelsDevCatalog?,
        modelsDevCacheRoot: URL?) -> [String: [String: Int64]]?
    {
        guard !priorityTurns.isEmpty else { return nil }
        let rowsByDayModel = Self.codexRowsByDayModel(rows: rows, range: range)
        var out: [String: [String: Int64]] = [:]
        for (day, models) in rowsByDayModel {
            for (model, rows) in models {
                guard let surcharge = Self.codexPrioritySurchargeUSD(
                    rows: rows,
                    priorityTurns: priorityTurns,
                    modelsDevCatalog: modelsDevCatalog,
                    modelsDevCacheRoot: modelsDevCacheRoot)
                else { continue }
                if let nanos = Int64(exactly: (surcharge * Self.costScale).rounded()) {
                    out[day, default: [:]][model] = nanos
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    static func codexModeSplitMaps(
        rows: [CodexUsageRow],
        range: CostUsageDayRange,
        priorityTurns: [String: CodexPriorityTurnMetadata],
        modelsDevCatalog: ModelsDevCatalog?,
        modelsDevCacheRoot: URL?) -> (
        standardCostNanos: [String: [String: Int64]]?,
        priorityCostNanos: [String: [String: Int64]]?,
        standardTokens: [String: [String: Int]]?,
        priorityTokens: [String: [String: Int]]?,
        unpricedTokens: [String: [String: Int]]?,
        standardUnpricedTokens: [String: [String: Int]]?,
        priorityUnpricedTokens: [String: [String: Int]]?)
    {
        var standardCostNanos: [String: [String: Int64]] = [:]
        var priorityCostNanos: [String: [String: Int64]] = [:]
        var standardTokens: [String: [String: Int]] = [:]
        var priorityTokens: [String: [String: Int]] = [:]
        var unpricedTokens: [String: [String: Int]] = [:]
        var standardUnpricedTokens: [String: [String: Int]] = [:]
        var priorityUnpricedTokens: [String: [String: Int]] = [:]

        for row in rows {
            guard CostUsageDayRange.isInRange(dayKey: row.day, since: range.sinceKey, until: range.untilKey)
            else { continue }

            let tokenCount = row.tokenCount
            let priorityMetadata = row.turnID.flatMap { priorityTurns[$0] }
            let isPriority = self.isAccelerated(row, priorityMetadata)

            if isPriority {
                priorityTokens[row.day, default: [:]][row.model, default: 0] += tokenCount
            } else {
                standardTokens[row.day, default: [:]][row.model, default: 0] += tokenCount
            }

            let pricedCost = self.codexRequestCostUSD(
                row, priorityMetadata: priorityMetadata, modelsDevCatalog: modelsDevCatalog,
                modelsDevCacheRoot: modelsDevCacheRoot)
            let previous = (isPriority ? priorityCostNanos : standardCostNanos)[row.day]?[row.model] ?? 0
            if let pricedCost, let nanos = Int64(exactly: (pricedCost * Self.costScale).rounded()),
               nanos >= 0, previous <= Int64.max - nanos {
                if isPriority {
                    priorityCostNanos[row.day, default: [:]][row.model] = previous + nanos
                } else {
                    standardCostNanos[row.day, default: [:]][row.model] = previous + nanos
                }
            } else {
                unpricedTokens[row.day, default: [:]][row.model, default: 0] += tokenCount
                if isPriority {
                    priorityUnpricedTokens[row.day, default: [:]][row.model, default: 0] += tokenCount
                } else {
                    standardUnpricedTokens[row.day, default: [:]][row.model, default: 0] += tokenCount
                }
            }
        }

        return (
            standardCostNanos.isEmpty ? nil : standardCostNanos,
            priorityCostNanos.isEmpty ? nil : priorityCostNanos,
            standardTokens.isEmpty ? nil : standardTokens,
            priorityTokens.isEmpty ? nil : priorityTokens,
            unpricedTokens.isEmpty ? nil : unpricedTokens,
            standardUnpricedTokens.isEmpty ? nil : standardUnpricedTokens,
            priorityUnpricedTokens.isEmpty ? nil : priorityUnpricedTokens)
    }

    static func codexTurnIDs(rows: [CodexUsageRow]) -> [String]? {
        let ids = Set(rows.compactMap(\.turnID))
        return ids.sorted()
    }

    static func mergeCodexTurnIDs(_ existing: [String]?, rows: [CodexUsageRow]) -> [String]? {
        var ids = Set(existing ?? [])
        ids.formUnion(rows.compactMap(\.turnID))
        return ids.sorted()
    }

    static func mergeCostMaps(
        _ existing: [String: [String: Int64]]?,
        _ delta: [String: [String: Int64]]?) -> [String: [String: Int64]]?
    {
        var out = existing ?? [:]
        for (day, models) in delta ?? [:] {
            for (model, value) in models {
                let (sum, overflow) = (out[day]?[model] ?? 0).addingReportingOverflow(value)
                out[day, default: [:]][model] = overflow ? nil : sum
            }
        }
        return out.isEmpty ? nil : out
    }

    static func mergeMissingCostMaps(
        _ existing: [String: [String: Int64]]?,
        _ delta: [String: [String: Int64]]?) -> [String: [String: Int64]]?
    {
        var out = existing ?? [:]
        for (day, models) in delta ?? [:] {
            for (model, value) in models where out[day]?[model] == nil {
                out[day, default: [:]][model] = value
            }
        }
        return out.isEmpty ? nil : out
    }

    static func mergeIntMaps(
        _ existing: [String: [String: Int]]?,
        _ delta: [String: [String: Int]]?) -> [String: [String: Int]]?
    {
        var out = existing ?? [:]
        for (day, models) in delta ?? [:] {
            for (model, value) in models {
                out[day, default: [:]][model, default: 0] += value
            }
        }
        return out.isEmpty ? nil : out
    }

    static func mergeMissingIntMaps(
        _ existing: [String: [String: Int]]?,
        _ delta: [String: [String: Int]]?) -> [String: [String: Int]]?
    {
        var out = existing ?? [:]
        for (day, models) in delta ?? [:] {
            for (model, value) in models where out[day]?[model] == nil {
                out[day, default: [:]][model] = value
            }
        }
        return out.isEmpty ? nil : out
    }

    static func costMapOutsideScanWindow(
        _ map: [String: [String: Int64]]?,
        range: CostUsageDayRange) -> [String: [String: Int64]]?
    {
        let filtered = (map ?? [:]).filter {
            !CostUsageDayRange.isInRange(dayKey: $0.key, since: range.scanSinceKey, until: range.scanUntilKey)
        }
        return filtered.isEmpty ? nil : filtered
    }

    static func intMapOutsideScanWindow(
        _ map: [String: [String: Int]]?,
        range: CostUsageDayRange) -> [String: [String: Int]]?
    {
        let filtered = (map ?? [:]).filter {
            !CostUsageDayRange.isInRange(dayKey: $0.key, since: range.scanSinceKey, until: range.scanUntilKey)
        }
        return filtered.isEmpty ? nil : filtered
    }

    // MARK: - File scan orchestration

    struct CodexFileMetadata {
        let path: String
        let mtimeUnixMs: Int64
        let size: Int64
        let fileId: String?
        let statFingerprint: Int64?
        let changeTimeNanoseconds: Int64?
    }

    struct CodexFileScanInput {
        let fileURL: URL
        let metadata: CodexFileMetadata
        let cached: CostUsageFileUsage?
    }

    static func codexFileMetadata(fileURL: URL) -> CodexFileMetadata {
        let path = fileURL.path
        var info = stat()
        guard path.withCString({ fstatat(AT_FDCWD, $0, &info, 0) }) == 0 else {
            return CodexFileMetadata(
                path: path,
                mtimeUnixMs: 0,
                size: 0,
                fileId: nil,
                statFingerprint: nil,
                changeTimeNanoseconds: nil
            )
        }
        #if os(Linux)
        let modifiedSeconds = Int64(info.st_mtim.tv_sec)
        let modifiedNanoseconds = Int64(info.st_mtim.tv_nsec)
        let changedSeconds = Int64(info.st_ctim.tv_sec)
        let changedNanoseconds = Int64(info.st_ctim.tv_nsec)
        #else
        let modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        let modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        let changedSeconds = Int64(info.st_ctimespec.tv_sec)
        let changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        #endif
        return CodexFileMetadata(
            path: path,
            mtimeUnixMs: modifiedSeconds * 1000 + modifiedNanoseconds / 1_000_000,
            size: Int64(info.st_size),
            fileId: "\(info.st_dev):\(info.st_ino)",
            statFingerprint: Self.codexStableStatFingerprint(info),
            changeTimeNanoseconds: changedSeconds * 1_000_000_000 + changedNanoseconds
        )
    }

    static func codexFileMetadata(
        fileDescriptor: Int32,
        path: String
    ) -> CodexFileMetadata {
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0 else {
            return CodexFileMetadata(
                path: path,
                mtimeUnixMs: 0,
                size: 0,
                fileId: nil,
                statFingerprint: nil,
                changeTimeNanoseconds: nil
            )
        }
        #if os(Linux)
        let modifiedSeconds = Int64(info.st_mtim.tv_sec)
        let modifiedNanoseconds = Int64(info.st_mtim.tv_nsec)
        let changedSeconds = Int64(info.st_ctim.tv_sec)
        let changedNanoseconds = Int64(info.st_ctim.tv_nsec)
        #else
        let modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        let modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        let changedSeconds = Int64(info.st_ctimespec.tv_sec)
        let changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        #endif
        return CodexFileMetadata(
            path: path,
            mtimeUnixMs: modifiedSeconds * 1000 + modifiedNanoseconds / 1_000_000,
            size: Int64(info.st_size),
            fileId: "\(info.st_dev):\(info.st_ino)",
            statFingerprint: Self.codexStableStatFingerprint(info),
            changeTimeNanoseconds: changedSeconds * 1_000_000_000 + changedNanoseconds
        )
    }

    static func codexFileMetadataIsSameSnapshot(
        _ lhs: CodexFileMetadata,
        _ rhs: CodexFileMetadata
    ) -> Bool {
        lhs.fileId != nil
            && lhs.fileId == rhs.fileId
            && lhs.statFingerprint == rhs.statFingerprint
            && lhs.mtimeUnixMs == rhs.mtimeUnixMs
            && lhs.size == rhs.size
    }

    static func dropCachedCodexFile(
        path: String,
        cached: CostUsageFileUsage?,
        cache: inout CostUsageCache)
    {
        if let cached {
            self.applyFileDays(cache: &cache, fileDays: cached.days, sign: -1)
        }
        cache.files.removeValue(forKey: path)
    }

    static func codexAmbiguousDuplicateSessionError(
        sessionId: String,
        path: String
    ) -> Error {
        NSError(
            domain: "AgentSignalCostUsage.CodexConsistency",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Multiple changed Codex files claim session \(sessionId)",
                NSFilePathErrorKey: path,
            ]
        )
    }

    static func codexMissingSessionMetadataError(
        previousSessionId: String,
        path: String
    ) -> Error {
        NSError(
            domain: "AgentSignalCostUsage.CodexConsistency",
            code: 2,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Codex session metadata disappeared for cached session \(previousSessionId)",
                NSFilePathErrorKey: path,
            ]
        )
    }

    static func codexChangedDuringScanError(path: String) -> Error {
        NSError(
            domain: "AgentSignalCostUsage.CodexConsistency",
            code: 3,
            userInfo: [
                NSLocalizedDescriptionKey: "Codex session changed while its committed prefix was being scanned",
                NSFilePathErrorKey: path,
            ]
        )
    }

    static func codexCommittedPrefixFingerprint(
        fileURL: URL,
        throughOffset: Int64,
        allowingAppend: Bool = false,
        checkCancellation: CancellationCheck?
    ) throws -> String? {
        guard throughOffset > 0 else { return nil }
        let maximumAttempts = allowingAppend ? 3 : 1
        var sourceGeneration: String?
        for _ in 0..<maximumAttempts {
            let before = Self.codexFileMetadata(fileURL: fileURL)
            guard let generation = before.fileId, before.size >= throughOffset,
                  sourceGeneration == nil || sourceGeneration == generation else { return nil }
            sourceGeneration = generation
            try checkCancellation?()
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            // Bind the proof to the opened descriptor and the current path.
            // Replacement or truncation cannot be retried as an append.
            try checkCancellation?()
            let descriptorBefore = Self.codexFileMetadata(
                fileDescriptor: handle.fileDescriptor, path: fileURL.path)
            let pathBefore = Self.codexFileMetadata(fileURL: fileURL)
            guard Self.codexFileMetadataIsSameSnapshot(descriptorBefore, before),
                  Self.codexFileMetadataIsSameSnapshot(pathBefore, before) else {
                guard allowingAppend,
                      descriptorBefore.fileId == generation, pathBefore.fileId == generation,
                      descriptorBefore.size >= before.size, pathBefore.size >= before.size else { return nil }
                continue
            }
            var hasher = SHA256()
            var remaining = throughOffset
            while remaining > 0 {
                try checkCancellation?()
                let count = Int(min(remaining, 256 * 1024))
                guard let bytes = try handle.read(upToCount: count), bytes.count == count else { return nil }
                hasher.update(data: bytes)
                remaining -= Int64(count)
            }
            try checkCancellation?()
            let descriptorAfter = Self.codexFileMetadata(
                fileDescriptor: handle.fileDescriptor, path: fileURL.path)
            let after = Self.codexFileMetadata(fileURL: fileURL)
            if Self.codexFileMetadataIsSameSnapshot(descriptorAfter, before),
               Self.codexFileMetadataIsSameSnapshot(after, before) {
                return hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
            // Growth alone cannot prove append-only behavior: a writer may
            // rewrite an already-hashed block and append before this stat.
            // Discard the digest and re-read the same fixed prefix from zero.
            guard allowingAppend,
                  descriptorAfter.fileId == generation, after.fileId == generation,
                  descriptorAfter.size >= before.size, after.size >= before.size else { return nil }
        }
        throw Self.codexChangedDuringScanError(path: fileURL.path)
    }

    static func codexFileMatchesCommittedFrontier(
        fileURL: URL,
        cached: CostUsageFileUsage,
        checkCancellation: CancellationCheck?
    ) throws -> Bool {
        guard let parsedBytes = cached.parsedBytes,
              let expectedFingerprint = cached.committedPrefixFingerprint
        else {
            return false
        }
        return try Self.codexCommittedPrefixFingerprint(
            fileURL: fileURL,
            throughOffset: parsedBytes,
            allowingAppend: true,
            checkCancellation: checkCancellation
        ) == expectedFingerprint
    }

    final class CodexReadSnapshot {
        let url: URL
        init(url: URL) { self.url = url }
        deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    /// Read a fixed prefix, never chase a live writer to EOF. Keep the private
    /// copy on disk to bound memory even for multi-GB session logs.
    static func codexReadSnapshot(
        input: CodexFileScanInput, checkCancellation: CancellationCheck?
    ) throws -> CodexReadSnapshot {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-read-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let snapshot = CodexReadSnapshot(url: directory.appendingPathComponent("session.jsonl"))
        let source = try FileHandle(forReadingFrom: input.fileURL)
        defer { try? source.close() }
        let opened = Self.codexFileMetadata(fileDescriptor: source.fileDescriptor, path: input.metadata.path)
        guard opened.fileId != nil, opened.fileId == input.metadata.fileId,
              opened.size >= input.metadata.size else {
            throw Self.codexChangedDuringScanError(path: input.metadata.path)
        }
        // APFS clones avoid copying the full history on each incremental scan.
        #if canImport(Darwin)
        if fclonefileat(source.fileDescriptor, AT_FDCWD, snapshot.url.path, 0) == 0 {
            let handle = try FileHandle(forWritingTo: snapshot.url)
            defer { try? handle.close() }
            guard try handle.seekToEnd() >= UInt64(input.metadata.size) else {
                throw Self.codexChangedDuringScanError(path: input.metadata.path)
            }
            try handle.truncate(atOffset: UInt64(input.metadata.size))
            return snapshot
        }
        #endif
        guard FileManager.default.createFile(
            atPath: snapshot.url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let destination = try FileHandle(forWritingTo: snapshot.url)
        defer { try? destination.close() }
        var remaining = input.metadata.size
        while remaining > 0 {
            try checkCancellation?()
            let count = Int(min(remaining, 256 * 1024))
            guard let bytes = try source.read(upToCount: count), bytes.count == count else {
                throw Self.codexChangedDuringScanError(path: input.metadata.path)
            }
            try destination.write(contentsOf: bytes)
            remaining -= Int64(count)
        }
        return snapshot
    }

    /// A rewrite can pause inside a previously counted event. Inspect only
    /// the final record of the fixed snapshot, and only when a scan would
    /// discard committed usage. A valid last record needs no trailing newline.
    static func hasIncompleteUsageTail(
        snapshot: CodexReadSnapshot, size: Int64, provider: UsageProvider,
        through: Date? = nil, checkCancellation: CancellationCheck?
    ) throws -> Bool {
        guard size > 0 else { return false }
        try checkCancellation?()
        let handle = try FileHandle(forReadingFrom: snapshot.url)
        defer { try? handle.close() }
        // Start small. A longer record may put its counters after a large
        // block of text. Allow a preceding LF and a final CRLF as well.
        let limit = Int64(provider == .codex ? Self.codexMaxLineBytes : Self.claudeMaxLineBytes) + 3
        var length = min(size, 512 * 1024 + 2)
        let line: Data
        while true {
            try handle.seek(toOffset: UInt64(size - length))
            guard let bytes = try handle.read(upToCount: Int(length)), bytes.count == length
            else { throw CocoaError(.fileReadUnknown) }
            try checkCancellation?()
            guard let end = bytes.lastIndex(where: { ![9, 10, 13, 32].contains($0) }) else { return false }
            let separator = bytes[..<end].lastIndex(of: 10)
            if separator == nil && length < size {
                guard length < limit else { return false }
                length = min(size, limit)
                continue
            }
            let start = separator.map { $0 + 1 } ?? bytes.startIndex
            line = Data(bytes[start...end])
            break
        }
        guard (try? JSONSerialization.jsonObject(with: line)) == nil,
              let text = Self.truncatedUTF8String(from: line),
              text.first(where: { !$0.isWhitespace }) == "{" else { return false }
        let object = text[...]
        let type = Self.extractJSONStringField("type", from: object, atDepth: 1)
        if let through, let raw = Self.extractJSONStringField("timestamp", from: object, atDepth: 1),
           let timestamp = Self.dateFromTimestamp(raw), timestamp > through { return false }
        // A writer may serialize timestamps, IDs and token counters before
        // either type discriminator. Only guard an unfinished object when
        // previously counted rows would disappear. A closed, malformed object
        // or a known non-billing event must not hold the old report forever.
        func unfinishedObject() -> Bool {
            var depth = 0, inString = false, escaped = false
            for byte in line {
                if inString {
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true }
                    else if byte == 0x22 { inString = false }
                } else if byte == 0x22 {
                    inString = true
                } else if byte == 0x7B {
                    depth += 1
                } else if byte == 0x7D {
                    depth -= 1
                    if depth == 0 { return false }
                }
            }
            return depth > 0
        }
        switch provider {
        case .codex:
            guard type == nil || type == "event_msg" || type == "token_count" else { return false }
            if let payload = Self.extractJSONObjectField("payload", from: object, atDepth: 1),
               let event = Self.extractJSONStringField("type", from: payload, atDepth: 1) {
                return event == "token_count"
            }
            return unfinishedObject()
        case .claude, .vertexai:
            guard type == nil || type == "assistant" else { return false }
            guard let message = Self.extractJSONObjectField("message", from: object, atDepth: 1)
            else { return unfinishedObject() }
            if Self.extractJSONField("usage", from: message, atDepth: 1, parseValue: { object, index in
                index == object.endIndex || object[index] == "{"
            }) == true { return true }
            if type == "assistant",
               Self.extractJSONField("content", from: message, atDepth: 1, parseValue: { _, _ in true }) == true {
                return false
            }
            return unfinishedObject()
        default:
            return false
        }
    }

    static func verifiedCodexSnapshotPrefix(
        snapshot: CodexReadSnapshot, input: CodexFileScanInput,
        parsedBytes: Int64, checkCancellation: CancellationCheck?
    ) throws -> String? {
        let current = Self.codexFileMetadata(fileURL: input.fileURL)
        guard current.fileId == input.metadata.fileId, current.size >= input.metadata.size else {
            throw Self.codexChangedDuringScanError(path: input.metadata.path)
        }
        guard parsedBytes > 0 else { return nil }
        let expected = try Self.codexCommittedPrefixFingerprint(
            fileURL: snapshot.url, throughOffset: parsedBytes, checkCancellation: checkCancellation)
        let actual = try Self.codexCommittedPrefixFingerprint(
            fileURL: input.fileURL, throughOffset: parsedBytes,
            allowingAppend: true, checkCancellation: checkCancellation)
        guard let expected, actual == expected,
              Self.codexFileMetadata(fileURL: input.fileURL).fileId == input.metadata.fileId else {
            throw Self.codexChangedDuringScanError(path: input.metadata.path)
        }
        return expected
    }

    static func hasDifferentCodexSessionOwner(
        sessionId: String,
        excludingPath: String,
        cache: CostUsageCache
    ) -> Bool {
        cache.files.contains { path, usage in
            path != excludingPath
                && usage.codexInventoryOnly != true
                && usage.sessionId == sessionId
        }
    }

    static func rememberScannedCodexFile(
        fileURL: URL,
        metadata: CodexFileMetadata,
        sessionId: String?,
        context: CodexFileScanContext,
        state: inout CodexScanState)
    {
        if let sessionId {
            state.seenSessionIds.insert(sessionId)
            context.resources.fileIndex.remember(fileURL: fileURL, sessionId: sessionId)
        }
        if let fileId = metadata.fileId {
            state.seenFileIds.insert(fileId)
        }
    }

    static func keepCachedCodexFileIfFresh(
        input: CodexFileScanInput,
        context: CodexFileScanContext,
        cache: inout CostUsageCache,
        state: inout CodexScanState) -> Bool
    {
        guard let cached = input.cached else { return false }
        guard cached.codexInventoryOnly != true else { return false }
        let needsSessionId = cached.sessionId == nil
        let fixedLimit = cache.codexUnfinishedFiles?[input.metadata.path]?.oversized == true
        let parsedThroughEnd = (cached.parsedBytes ?? cached.size) >= cached.size || fixedLimit
        let currentGeneration = input.metadata.fileId
            ?? URL(fileURLWithPath: input.metadata.path).standardizedFileURL.resolvingSymlinksInPath().path
        guard cached.mtimeUnixMs == input.metadata.mtimeUnixMs,
              cached.size == input.metadata.size,
              parsedThroughEnd,
              !needsSessionId,
              cached.committedPrefixFingerprint != nil,
              cached.sourceGeneration == currentGeneration,
              cached.sourceStatFingerprint == input.metadata.statFingerprint,
              cached.sourceChangeTimeNanoseconds == input.metadata.changeTimeNanoseconds,
              !context.forceFullScan
        else { return false }

        guard !Self.cachedCodexFileNeedsPriorityRescan(cached, context: context) else { return false }

        if Self.needsCodexCostCache(cached, range: context.range) {
            cache.files[input.metadata.path] = Self.codexFileUsageWithCostCache(cached, context: context)
        }
        Self.rememberScannedCodexFile(
            fileURL: input.fileURL,
            metadata: input.metadata,
            sessionId: cached.sessionId,
            context: context,
            state: &state)
        return true
    }

    static func cachedCodexFileNeedsPriorityRescan(
        _ cached: CostUsageFileUsage,
        context: CodexFileScanContext) -> Bool
    {
        if cached.codexTurnIDs == nil {
            return context.requiresTurnIDCache
        }
        guard !context.changedPriorityTurnIDs.isEmpty else { return false }
        return !(Set(cached.codexTurnIDs ?? []).isDisjoint(with: context.changedPriorityTurnIDs))
    }

    static func appendCodexFileIncrementIfPossible(
        input: CodexFileScanInput,
        context: CodexFileScanContext,
        cache: inout CostUsageCache,
        state: inout CodexScanState) throws -> Bool
    {
        try context.checkCancellation?()
        guard let cached = input.cached, cached.sessionId != nil, !context.forceFullScan else { return false }
        guard !Self.cachedCodexFileNeedsPriorityRescan(cached, context: context) else { return false }
        let startOffset = cached.parsedBytes ?? cached.size
        let initialCountedTotals = cached.lastCountedTotals ?? cached.lastTotals
        let initialRawTotalsBaseline = cached.lastRawTotalsBaseline ?? cached.lastTotals
        let currentGeneration = input.metadata.fileId
            ?? URL(fileURLWithPath: input.metadata.path).standardizedFileURL.resolvingSymlinksInPath().path
        let fileWasNotTruncated = input.metadata.size >= cached.size
        let hasUnreadCachedBytes = startOffset < cached.size
        let hasAppendedBytes = input.metadata.size > cached.size
        let canIncremental = fileWasNotTruncated
            && (hasUnreadCachedBytes || hasAppendedBytes)
            && startOffset > 0
            && startOffset <= input.metadata.size
            && initialCountedTotals != nil
            && cached.forkedFromId == nil
            && cached.sourceGeneration == currentGeneration
        guard canIncremental else { return false }
        guard try Self.codexFileMatchesCommittedFrontier(
            fileURL: input.fileURL,
            cached: cached,
            checkCancellation: context.checkCancellation
        ) else {
            return false
        }

        let readSnapshot = try Self.codexReadSnapshot(input: input, checkCancellation: context.checkCancellation)
        // Revalidate the inherited numeric baseline against the exact bytes
        // parsed below, not just the live file checked before the copy.
        guard try Self.codexFileMatchesCommittedFrontier(
            fileURL: readSnapshot.url, cached: cached, checkCancellation: context.checkCancellation
        ) else { return false }
        let delta = try Self.parseCodexFileCancellable(
            fileURL: readSnapshot.url,
            range: context.range,
            through: context.through,
            startOffset: startOffset,
            initialModel: cached.lastModel,
            initialTotals: initialCountedTotals,
            initialRawTotalsBaseline: initialRawTotalsBaseline,
            initialHasDivergentTotals: cached.hasDivergentTotals ?? (cached.lastTotals == nil),
            initialCodexTurnID: cached.lastCodexTurnID,
            initialTierState: cached.codexTierState,
            initialSessionID: cached.sessionId,
            checkCancellation: context.checkCancellation)
        // A cache recovery that reaches into the committed prefix must update its
        // per-turn prices too. Revisit this file instead of appending a partial fix.
        if delta.forkedFromId != nil || delta.needsEarlierCacheRows {
            return false
        }
        if delta.oversizedUsage {
            guard context.resources.allowUnfinishedFiles else { throw CocoaError(.fileReadTooLarge) }
            state.oversizedFiles.insert(input.metadata.path)
        }
        context.resources.beforeSnapshotValidation?(input.fileURL)
        guard let committedPrefixFingerprint = try Self.verifiedCodexSnapshotPrefix(
            snapshot: readSnapshot, input: input, parsedBytes: delta.parsedBytes,
            checkCancellation: context.checkCancellation
        ) else {
            throw Self.codexChangedDuringScanError(path: input.metadata.path)
        }
        let sessionId = delta.sessionId ?? cached.sessionId
        if let sessionId,
           state.seenSessionIds.contains(sessionId)
            || Self.hasDifferentCodexSessionOwner(
                sessionId: sessionId,
                excludingPath: input.metadata.path,
                cache: cache
            ) {
            throw Self.codexAmbiguousDuplicateSessionError(
                sessionId: sessionId,
                path: input.metadata.path
            )
        }

        if context.resources.allowUnfinishedFiles,
           try delta.oversizedUsage || ((delta.lastTokenEventEndOffset ?? 0) < input.metadata.size - 2
               && Self.hasIncompleteUsageTail(snapshot: readSnapshot, size: input.metadata.size, provider: .codex,
                                               through: context.through, checkCancellation: context.checkCancellation)) {
            state.unfinished[input.metadata.path] = input.metadata
            state.verifiedPrefixes.insert(input.metadata.path)
        }
        let migratedCached = Self.codexFileUsageWithCostCache(cached, context: context)
        if !delta.days.isEmpty {
            Self.applyFileDays(cache: &cache, fileDays: delta.days, sign: 1)
        }

        var mergedDays = migratedCached.days
        Self.mergeFileDays(existing: &mergedDays, delta: delta.days)
        let splitMaps = Self.codexModeSplitMaps(
            rows: delta.rows,
            range: context.range,
            priorityTurns: context.resources.priorityTurns,
            modelsDevCatalog: context.resources.modelsDevCatalog,
            modelsDevCacheRoot: context.resources.modelsDevCacheRoot)
        cache.files[input.metadata.path] = Self.makeFileUsage(
            mtimeUnixMs: input.metadata.mtimeUnixMs,
            size: input.metadata.size,
            days: mergedDays,
            parsedBytes: delta.parsedBytes,
            lastModel: delta.lastModel,
            lastTotals: delta.lastTotals,
            lastCountedTotals: delta.lastCountedTotals,
            lastRawTotalsBaseline: delta.lastRawTotalsBaseline,
            hasDivergentTotals: delta.hasDivergentTotals,
            lastCodexTurnID: delta.lastCodexTurnID,
            codexTierState: delta.codexTierState,
            sessionId: sessionId,
            forkedFromId: delta.forkedFromId ?? migratedCached.forkedFromId,
            sourceGeneration: currentGeneration,
            sourceStatFingerprint: input.metadata.statFingerprint,
            sourceChangeTimeNanoseconds: input.metadata.changeTimeNanoseconds,
            committedPrefixFingerprint: committedPrefixFingerprint,
            lastTokenEventEndOffset: delta.lastTokenEventEndOffset ?? migratedCached.lastTokenEventEndOffset,
            lastTokenEventFingerprint: delta.lastTokenEventFingerprint ?? migratedCached.lastTokenEventFingerprint,
            lastTokenEventTimestamp: delta.lastTokenEventTimestamp ?? migratedCached.lastTokenEventTimestamp,
            lastTokenEventTotalTokens: delta.lastTokenEventTimestamp == nil
                ? migratedCached.lastTokenEventTotalTokens
                : delta.lastTokenEventTotalTokens,
            // A sequential parser's greatest exact offset proves that all
            // earlier offsets in the same file generation were committed.
            // `makeFileUsage` compacts this list to that single frontier.
            tokenEventWatermarks: (migratedCached.tokenEventWatermarks ?? [])
                + delta.tokenEventWatermarks,
            codexCostNanos: Self.codexMergedCostMap(
                migratedCached.codexCostNanos,
                deltaRows: delta.rows,
                context: context),
            codexPrioritySurchargeNanos: Self.codexMergedPrioritySurchargeMap(
                migratedCached.codexPrioritySurchargeNanos,
                deltaRows: delta.rows,
                context: context),
            codexStandardCostNanos: Self.mergeCostMaps(
                migratedCached.codexStandardCostNanos,
                splitMaps.standardCostNanos),
            codexPriorityCostNanos: Self.mergeCostMaps(
                migratedCached.codexPriorityCostNanos,
                splitMaps.priorityCostNanos),
            codexStandardTokens: Self.mergeIntMaps(
                migratedCached.codexStandardTokens,
                splitMaps.standardTokens),
            codexPriorityTokens: Self.mergeIntMaps(
                migratedCached.codexPriorityTokens,
                splitMaps.priorityTokens),
            codexUnpricedTokens: Self.mergeIntMaps(migratedCached.codexUnpricedTokens, splitMaps.unpricedTokens),
            codexStandardUnpricedTokens: Self.mergeIntMaps(migratedCached.codexStandardUnpricedTokens, splitMaps.standardUnpricedTokens),
            codexPriorityUnpricedTokens: Self.mergeIntMaps(migratedCached.codexPriorityUnpricedTokens, splitMaps.priorityUnpricedTokens),
            codexTurnIDs: Self.mergeCodexTurnIDs(migratedCached.codexTurnIDs, rows: delta.rows),
            codexRows: migratedCached.codexRows)
        Self.rememberScannedCodexFile(
            fileURL: input.fileURL,
            metadata: input.metadata,
            sessionId: sessionId,
            context: context,
            state: &state)
        return true
    }

    static func rescanCodexFile(
        input: CodexFileScanInput,
        context: CodexFileScanContext,
        cache: inout CostUsageCache,
        state: inout CodexScanState) throws
    {
        try context.checkCancellation?()
        if let cached = input.cached {
            self.applyFileDays(cache: &cache, fileDays: cached.days, sign: -1)
        }
        let migratedCached = input.cached.map { Self.codexFileUsageWithCostCache($0, context: context) }
        var usageDays = context.dropDeferredCodexRows
            ? [:]
            : Self.fileDaysOutsideScanWindow(migratedCached?.days ?? [:], range: context.range)

        let readSnapshot = try Self.codexReadSnapshot(input: input, checkCancellation: context.checkCancellation)
        var forkProof: CostUsageFileUsage.CodexForkProof?
        let parsed = try Self.parseCodexFileCancellable(
            fileURL: readSnapshot.url,
            range: context.range,
            through: context.through,
            inheritedTotalsResolver: { id, cutoff in
                let baseline = try context.resources.inheritedResolver.inheritedTotals(for: id, atOrBefore: cutoff)
                if case let .resolved(totals?) = baseline, let date = Self.dateFromTimestamp(cutoff) {
                    forkProof = .init(cutoff: date, totals: totals)
                }
                return baseline
            },
            checkCancellation: context.checkCancellation)
        if parsed.oversizedUsage {
            guard context.resources.allowUnfinishedFiles, parsed.forkedFromId == nil, parsed.sessionId != nil
            else { throw CocoaError(.fileReadTooLarge) }
            state.oversizedFiles.insert(input.metadata.path)
        }
        context.resources.beforeSnapshotValidation?(input.fileURL)
        let committedPrefixFingerprint = try Self.verifiedCodexSnapshotPrefix(
            snapshot: readSnapshot, input: input, parsedBytes: parsed.parsedBytes,
            checkCancellation: context.checkCancellation
        )
        if parsed.sessionId == nil,
           let cached = input.cached,
           cached.codexInventoryOnly != true,
           let previousSessionId = cached.sessionId,
           !previousSessionId.isEmpty {
            throw Self.codexMissingSessionMetadataError(
                previousSessionId: previousSessionId,
                path: input.metadata.path
            )
        }
        let sessionId = parsed.sessionId ?? input.cached?.sessionId
        guard let sessionId, !sessionId.isEmpty else {
            cache.files[input.metadata.path] = Self.makeFileUsage(
                mtimeUnixMs: input.metadata.mtimeUnixMs,
                size: input.metadata.size,
                days: [:],
                parsedBytes: 0,
                sourceGeneration: input.metadata.fileId
                    ?? input.fileURL.standardizedFileURL.resolvingSymlinksInPath().path,
                sourceStatFingerprint: input.metadata.statFingerprint,
                sourceChangeTimeNanoseconds: input.metadata.changeTimeNanoseconds,
                codexInventoryOnly: true
            )
            Self.rememberScannedCodexFile(
                fileURL: input.fileURL,
                metadata: input.metadata,
                sessionId: nil,
                context: context,
                state: &state
            )
            return
        }
        if state.seenSessionIds.contains(sessionId)
            || Self.hasDifferentCodexSessionOwner(
                sessionId: sessionId,
                excludingPath: input.metadata.path,
                cache: cache
            ) {
            throw Self.codexAmbiguousDuplicateSessionError(
                sessionId: sessionId,
                path: input.metadata.path
            )
        }
        let prior = context.resources.committedFiles[input.metadata.path]
        let wouldLoseRows = prior.map {
            $0.sessionId == sessionId
                && $0.touchesCodexScanWindow(sinceKey: context.range.scanSinceKey, untilKey: context.range.scanUntilKey)
                && (parsed.days.isEmpty || parsed.rows.count < ($0.codexRows?.count ?? 0)
                    || (parsed.lastTokenEventEndOffset ?? 0) < ($0.lastTokenEventEndOffset ?? 0))
        } ?? false
        let inspectTail = wouldLoseRows || (context.resources.allowUnfinishedFiles
            && (parsed.lastTokenEventEndOffset ?? 0) < input.metadata.size - 2)
        if try parsed.oversizedUsage || (inspectTail && Self.hasIncompleteUsageTail(
               snapshot: readSnapshot, size: input.metadata.size, provider: .codex,
               through: context.through, checkCancellation: context.checkCancellation)) {
            // A writer may be replacing the last line of an otherwise
            // independent session. Retain its confirmed values without
            // advancing its cursor, and still scan the other sessions.
            guard context.resources.allowUnfinishedFiles, parsed.forkedFromId == nil,
                  prior?.forkedFromId == nil
            else { throw Self.codexChangedDuringScanError(path: input.metadata.path) }
            state.unfinished[input.metadata.path] = input.metadata
            if wouldLoseRows, let prior {
                guard !context.dropDeferredCodexRows, prior.codexInventoryOnly != true,
                      !Self.cachedCodexFileNeedsPriorityRescan(prior, context: context)
                else { throw Self.codexChangedDuringScanError(path: input.metadata.path) }
                cache.files[input.metadata.path] = prior
                Self.applyFileDays(cache: &cache, fileDays: prior.days, sign: 1)
                Self.rememberScannedCodexFile(fileURL: input.fileURL, metadata: input.metadata,
                    sessionId: sessionId, context: context, state: &state)
                return
            }
            if parsed.lastTokenEventEndOffset != nil {
                state.verifiedPrefixes.insert(input.metadata.path)
            }
        }
        Self.mergeFileDays(existing: &usageDays, delta: parsed.days)
        let splitMaps = Self.codexModeSplitMaps(
            rows: parsed.rows,
            range: context.range,
            priorityTurns: context.resources.priorityTurns,
            modelsDevCatalog: context.resources.modelsDevCatalog,
            modelsDevCacheRoot: context.resources.modelsDevCacheRoot)

        cache.files[input.metadata.path] = Self.makeFileUsage(
            mtimeUnixMs: input.metadata.mtimeUnixMs,
            size: input.metadata.size,
            days: usageDays,
            parsedBytes: parsed.parsedBytes,
            lastModel: parsed.lastModel,
            lastTotals: parsed.lastTotals,
            lastCountedTotals: parsed.lastCountedTotals,
            lastRawTotalsBaseline: parsed.lastRawTotalsBaseline,
            hasDivergentTotals: parsed.hasDivergentTotals,
            lastCodexTurnID: parsed.lastCodexTurnID,
            codexTierState: parsed.codexTierState,
            sessionId: sessionId,
            forkedFromId: parsed.forkedFromId,
            sourceGeneration: input.metadata.fileId
                ?? URL(fileURLWithPath: input.metadata.path).standardizedFileURL.resolvingSymlinksInPath().path,
            sourceStatFingerprint: input.metadata.statFingerprint,
            sourceChangeTimeNanoseconds: input.metadata.changeTimeNanoseconds,
            committedPrefixFingerprint: committedPrefixFingerprint,
            lastTokenEventEndOffset: parsed.lastTokenEventEndOffset,
            lastTokenEventFingerprint: parsed.lastTokenEventFingerprint,
            lastTokenEventTimestamp: parsed.lastTokenEventTimestamp,
            lastTokenEventTotalTokens: parsed.lastTokenEventTotalTokens,
            tokenEventWatermarks: parsed.tokenEventWatermarks,
            codexCostNanos: Self.mergeCostMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.costMapOutsideScanWindow(migratedCached?.codexCostNanos, range: context.range),
                Self.codexCostNanos(
                    rows: parsed.rows,
                    range: context.range,
                    modelsDevCatalog: context.resources.modelsDevCatalog,
                    modelsDevCacheRoot: context.resources.modelsDevCacheRoot)),
            codexPrioritySurchargeNanos: Self.mergeCostMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.costMapOutsideScanWindow(migratedCached?.codexPrioritySurchargeNanos, range: context.range),
                Self.codexPrioritySurchargeNanos(
                    rows: parsed.rows,
                    range: context.range,
                    priorityTurns: context.resources.priorityTurns,
                    modelsDevCatalog: context.resources.modelsDevCatalog,
                    modelsDevCacheRoot: context.resources.modelsDevCacheRoot)),
            codexStandardCostNanos: Self.mergeCostMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.costMapOutsideScanWindow(migratedCached?.codexStandardCostNanos, range: context.range),
                splitMaps.standardCostNanos),
            codexPriorityCostNanos: Self.mergeCostMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.costMapOutsideScanWindow(migratedCached?.codexPriorityCostNanos, range: context.range),
                splitMaps.priorityCostNanos),
            codexStandardTokens: Self.mergeIntMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.intMapOutsideScanWindow(migratedCached?.codexStandardTokens, range: context.range),
                splitMaps.standardTokens),
            codexPriorityTokens: Self.mergeIntMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.intMapOutsideScanWindow(migratedCached?.codexPriorityTokens, range: context.range),
                splitMaps.priorityTokens),
            codexUnpricedTokens: Self.mergeIntMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.intMapOutsideScanWindow(migratedCached?.codexUnpricedTokens, range: context.range),
                splitMaps.unpricedTokens),
            codexStandardUnpricedTokens: Self.mergeIntMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.intMapOutsideScanWindow(migratedCached?.codexStandardUnpricedTokens, range: context.range),
                splitMaps.standardUnpricedTokens),
            codexPriorityUnpricedTokens: Self.mergeIntMaps(
                context.dropDeferredCodexRows
                    ? nil
                    : Self.intMapOutsideScanWindow(migratedCached?.codexPriorityUnpricedTokens, range: context.range),
                splitMaps.priorityUnpricedTokens),
            codexTurnIDs: context.dropDeferredCodexRows
                ? Self.codexTurnIDs(rows: parsed.rows)
                : Self.mergeCodexTurnIDs(migratedCached?.codexTurnIDs, rows: parsed.rows),
            codexRows: context.dropDeferredCodexRows ? nil : migratedCached?.codexRows)
        if let forkProof { cache.files[input.metadata.path]?.codexForkProof = forkProof }
        Self.applyFileDays(cache: &cache, fileDays: cache.files[input.metadata.path]?.days ?? [:], sign: 1)
        Self.rememberScannedCodexFile(
            fileURL: input.fileURL,
            metadata: input.metadata,
            sessionId: sessionId,
            context: context,
            state: &state)
    }

    static func mergeFileDays(
        existing: inout [String: [String: [Int]]],
        delta: [String: [String: [Int]]])
    {
        for (day, models) in delta {
            var dayModels = existing[day] ?? [:]
            for (model, packed) in models {
                let existingPacked = dayModels[model] ?? []
                let merged = self.addPacked(a: existingPacked, b: packed, sign: 1)
                if merged.allSatisfy({ $0 == 0 }) {
                    dayModels.removeValue(forKey: model)
                } else {
                    dayModels[model] = merged
                }
            }

            if dayModels.isEmpty {
                existing.removeValue(forKey: day)
            } else {
                existing[day] = dayModels
            }
        }
    }

    static func fileDaysOutsideScanWindow(
        _ days: [String: [String: [Int]]],
        range: CostUsageDayRange) -> [String: [String: [Int]]]
    {
        days.filter {
            !CostUsageDayRange.isInRange(dayKey: $0.key, since: range.scanSinceKey, until: range.scanUntilKey)
        }
    }

    static func applyFileDays(cache: inout CostUsageCache, fileDays: [String: [String: [Int]]], sign: Int) {
        for (day, models) in fileDays {
            var dayModels = cache.days[day] ?? [:]
            for (model, packed) in models {
                let existing = dayModels[model] ?? []
                let merged = self.addPacked(a: existing, b: packed, sign: sign)
                if merged.allSatisfy({ $0 == 0 }) {
                    dayModels.removeValue(forKey: model)
                } else {
                    dayModels[model] = merged
                }
            }

            if dayModels.isEmpty {
                cache.days.removeValue(forKey: day)
            } else {
                cache.days[day] = dayModels
            }
        }
    }

    static func pruneDays(cache: inout CostUsageCache, sinceKey: String, untilKey: String) {
        for key in cache.days.keys where !CostUsageDayRange.isInRange(dayKey: key, since: sinceKey, until: untilKey) {
            cache.days.removeValue(forKey: key)
        }
    }

    static func pruneForceRescanFilesOutsideWindow(
        cache: inout CostUsageCache,
        range: CostUsageDayRange,
        isForceRescan: Bool,
        preservingPaths: Set<String> = [])
    {
        guard isForceRescan else { return }
        for key in cache.files.keys where !preservingPaths.contains(key) {
            guard let old = cache.files[key] else { continue }
            guard !old.touchesCodexScanWindow(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
            else { continue }
            Self.applyFileDays(cache: &cache, fileDays: old.days, sign: -1)
            cache.files.removeValue(forKey: key)
        }
    }

    static func requestedWindowExpandsCache(range: CostUsageDayRange, cache: CostUsageCache) -> Bool {
        guard let cachedSince = cache.scanSinceKey,
              let cachedUntil = cache.scanUntilKey
        else {
            return cache.lastScanUnixMs != 0 || !cache.files.isEmpty || !cache.days.isEmpty
        }
        return range.scanSinceKey < cachedSince || range.scanUntilKey > cachedUntil
    }

    static func addPacked(a: [Int], b: [Int], sign: Int) -> [Int] {
        let len = max(a.count, b.count)
        var out: [Int] = Array(repeating: 0, count: len)
        for idx in 0..<len {
            let next = (a[safe: idx] ?? 0) + sign * (b[safe: idx] ?? 0)
            out[idx] = max(0, next)
        }
        return out
    }

    static func buildCodexReportFromCache(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        modelsDevCatalog: ModelsDevCatalog? = nil,
        modelsDevCacheRoot: URL? = nil,
        priorityTurns: [String: CodexPriorityTurnMetadata] = [:]) -> CostUsageDailyReport
    {
        let cache = Self.cacheIncludingCodexPaginatedHistory(cache)
        var entries: [CostUsageDailyReport.Entry] = []
        var totalInput = 0
        var totalOutput = 0
        var totalTokens = 0
        var totalCost: Double = 0
        var costSeen = false

        let dayKeys = cache.days.keys.sorted().filter {
            CostUsageDayRange.isInRange(dayKey: $0, since: range.sinceKey, until: range.untilKey)
        }
        let costNanosByDayModel = self.codexCostNanosByDayModel(cache: cache, range: range)
        let prioritySurchargeNanosByDayModel = self.codexPrioritySurchargeNanosByDayModel(cache: cache, range: range)
        let standardCostNanosByDayModel = self.codexStandardCostNanosByDayModel(cache: cache, range: range)
        let priorityCostNanosByDayModel = self.codexPriorityCostNanosByDayModel(cache: cache, range: range)
        let standardTokensByDayModel = self.codexStandardTokensByDayModel(cache: cache, range: range)
        let priorityTokensByDayModel = self.codexPriorityTokensByDayModel(cache: cache, range: range)
        let unpricedTokensByDayModel = self.codexIntByDayModel(cache: cache, range: range) { $0.codexUnpricedTokens }
        let standardUnpricedTokensByDayModel = self.codexIntByDayModel(cache: cache, range: range) { $0.codexStandardUnpricedTokens }
        let priorityUnpricedTokensByDayModel = self.codexIntByDayModel(cache: cache, range: range) { $0.codexPriorityUnpricedTokens }

        let hasCodexRows = cache.files.values.contains {
            !($0.codexRows?.isEmpty ?? true)
        }
        let rowsByDayModel = hasCodexRows ? self.codexRowsByDayModel(cache: cache, range: range) : [:]

        for day in dayKeys {
            guard let models = cache.days[day] else { continue }
            let modelNames = models.keys.sorted()

            var dayInput = 0
            var dayOutput = 0
            var dayUnclassified = 0
            var breakdown: [CostUsageDailyReport.ModelBreakdown] = []
            var dayCost: Double = 0
            var dayCostSeen = false

            for model in modelNames {
                let packed = models[model] ?? [0, 0, 0]
                let input = packed[safe: 0] ?? 0
                let cached = packed[safe: 1] ?? 0
                let output = packed[safe: 2] ?? 0
                let unclassified = packed[safe: 3] ?? 0
                let totalTokens = input + output + unclassified

                dayUnclassified += unclassified
                dayInput += input
                dayOutput += output

                let rows = rowsByDayModel[day]?[model]
                let rowCostBreakdown = rows.map {
                    self.codexRowCostBreakdown(
                        rows: $0,
                        priorityTurns: priorityTurns,
                        modelsDevCatalog: modelsDevCatalog,
                        modelsDevCacheRoot: modelsDevCacheRoot)
                }
                let cachedBaseCost = costNanosByDayModel[day]?[model].map { Double($0) / Self.costScale }
                let rowTotalCost = cachedBaseCost == nil ? rowCostBreakdown?.totalCostUSD : nil
                let standardCost = standardCostNanosByDayModel[day]?[model].map { Double($0) / Self.costScale }
                    ?? (rowCostBreakdown?.hasModeSplit == true ? rowCostBreakdown?.optionalStandardCostUSD : nil)
                let priorityCost = priorityCostNanosByDayModel[day]?[model].map { Double($0) / Self.costScale }
                    ?? (rowCostBreakdown?.hasModeSplit == true ? rowCostBreakdown?.optionalPriorityCostUSD : nil)
                let splitTotalCost: Double? = if standardCost != nil || priorityCost != nil {
                    (standardCost ?? 0) + (priorityCost ?? 0)
                } else {
                    nil
                }
                let standardModeTokens = standardTokensByDayModel[day]?[model]
                    ?? (rowCostBreakdown?.hasModeSplit == true ? rowCostBreakdown?.optionalStandardTokens : nil)
                let priorityModeTokens = priorityTokensByDayModel[day]?[model]
                    ?? (rowCostBreakdown?.hasModeSplit == true ? rowCostBreakdown?.optionalPriorityTokens : nil)
                let hasModeSplit = priorityCost != nil || priorityModeTokens != nil
                // A known Fast request can have no verified Fast price. Its
                // standard-price cache is not a fallback for that missing rate.
                var cost = hasModeSplit ? splitTotalCost : (splitTotalCost
                    ?? cachedBaseCost
                    ?? rowTotalCost
                    ?? (unclassified > 0 || model == "unknown" ? nil : CostUsagePricing.codexCostUSD(
                        model: model,
                        inputTokens: input,
                        cachedInputTokens: cached,
                        outputTokens: output,
                        pricingDay: day,
                        modelsDevCatalog: modelsDevCatalog,
                        modelsDevCacheRoot: modelsDevCacheRoot)))
                if !hasModeSplit,
                   let surchargeNanos = prioritySurchargeNanosByDayModel[day]?[model],
                   cachedBaseCost != nil
                {
                    cost = (cost ?? 0) + (Double(surchargeNanos) / Self.costScale)
                } else if !hasModeSplit,
                          rowTotalCost == nil,
                          !priorityTurns.isEmpty,
                          let rows,
                          let surcharge = self.codexPrioritySurchargeUSD(
                              rows: rows,
                              priorityTurns: priorityTurns,
                              modelsDevCatalog: modelsDevCatalog,
                              modelsDevCacheRoot: modelsDevCacheRoot)
                {
                    cost = (cost ?? 0) + surcharge
                }
                breakdown.append(
                    CostUsageDailyReport.ModelBreakdown(
                        modelName: model,
                        costUSD: cost,
                        totalTokens: totalTokens,
                        standardCostUSD: hasModeSplit ? standardCost : nil,
                        priorityCostUSD: hasModeSplit ? priorityCost : nil,
                        standardTokens: hasModeSplit ? standardModeTokens : nil,
                        priorityTokens: hasModeSplit ? priorityModeTokens : nil,
                        unpricedTokens: unpricedTokensByDayModel[day]?[model] ?? rowCostBreakdown?.unpricedTokens,
                        standardUnpricedTokens: standardUnpricedTokensByDayModel[day]?[model] ?? rowCostBreakdown?.standardUnpricedTokens,
                        priorityUnpricedTokens: priorityUnpricedTokensByDayModel[day]?[model] ?? rowCostBreakdown?.priorityUnpricedTokens))
                if let cost {
                    dayCost += cost
                    dayCostSeen = true
                }
            }

            let dayTotal = dayInput + dayOutput + dayUnclassified
            let entryCost = dayCostSeen ? dayCost : nil
            entries.append(CostUsageDailyReport.Entry(
                date: day,
                inputTokens: dayInput,
                outputTokens: dayOutput,
                totalTokens: dayTotal,
                costUSD: entryCost,
                modelsUsed: modelNames,
                modelBreakdowns: Self.sortedModelBreakdowns(breakdown)))

            totalInput += dayInput
            totalOutput += dayOutput
            totalTokens += dayTotal
            if let entryCost {
                totalCost += entryCost
                costSeen = true
            }
        }

        let summary: CostUsageDailyReport.Summary? = entries.isEmpty
            ? nil
            : CostUsageDailyReport.Summary(
                totalInputTokens: totalInput,
                totalOutputTokens: totalOutput,
                totalTokens: totalTokens,
                totalCostUSD: costSeen ? totalCost : nil)

        return CostUsageDailyReport(data: entries, summary: summary, warnings: cache.codexScanWarnings ?? [])
    }

    static func sortedModelBreakdowns(_ breakdowns: [CostUsageDailyReport.ModelBreakdown])
        -> [CostUsageDailyReport.ModelBreakdown]
    {
        breakdowns.sorted { lhs, rhs in
            let lhsCost = lhs.costUSD ?? -1
            let rhsCost = rhs.costUSD ?? -1
            if lhsCost != rhsCost {
                return lhsCost > rhsCost
            }

            let lhsTokens = lhs.totalTokens ?? -1
            let rhsTokens = rhs.totalTokens ?? -1
            if lhsTokens != rhsTokens {
                return lhsTokens > rhsTokens
            }

            return lhs.modelName > rhs.modelName
        }
    }

    static func parseDayKey(_ key: String) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3 else { return nil }
        guard
            let year = Int(parts[0]),
            let month = Int(parts[1]),
            let day = Int(parts[2])
        else { return nil }

        var comps = DateComponents()
        comps.calendar = Calendar.current
        comps.timeZone = TimeZone.current
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 12
        return comps.date
    }
}

extension Data {
    func containsAscii(_ needle: String) -> Bool {
        guard let n = needle.data(using: .utf8) else { return false }
        return self.range(of: n) != nil
    }
}

extension [Int] {
    subscript(safe index: Int) -> Int? {
        if index < 0 { return nil }
        if index >= self.count { return nil }
        return self[index]
    }
}

extension [UInt8] {
    subscript(safe index: Int) -> UInt8? {
        if index < 0 { return nil }
        if index >= self.count { return nil }
        return self[index]
    }
}

extension CostUsageFileUsage {
    func touchesCodexScanWindow(sinceKey: String, untilKey: String) -> Bool {
        self.days.keys.contains {
            CostUsageScanner.CostUsageDayRange.isInRange(dayKey: $0, since: sinceKey, until: untilKey)
        }
    }
}
