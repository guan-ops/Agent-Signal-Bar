#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import AgentSignalLightCore
import Foundation

// swiftlint:disable type_body_length file_length
enum CostUsageScanner {
    typealias CancellationCheck = () throws -> Void

    static let log = AgentSignalCostUsageLog.logger(LogCategories.tokenCost)
    static let codexActiveSessionLookbackDays = 30
    static let codexIdentityPolicyVersion = 5
    // The parent baseline, session identity, and billable rows must agree
    // on which records are readable or a fork can be counted twice.
    static let codexMaxLineBytes = 8 * 1024 * 1024
    static let costScale = 1_000_000_000.0

    enum ClaudeLogProviderFilter: String {
        case all
        case vertexAIOnly
        case excludeVertexAI
    }

    struct Options {
        var codexScanProgress: (@Sendable (TokenScanProgress) -> Void)?
        /// Opt-in for UI callers that explicitly report partial coverage.
        var allowUnfinishedCodexFiles = false
        var codexSessionsRoot: URL?
        var codexSessionsRoots: [URL]?
        var claudeProjectsRoots: [URL]?
        var cacheRoot: URL?
        var codexTraceDatabaseURL: URL?
        var codexScanCheckpoint: CodexScanCheckpoint?
        var refreshMinIntervalSeconds: TimeInterval = 60
        var claudeLogProviderFilter: ClaudeLogProviderFilter = .all
        /// Force a full rescan, ignoring per-file cache and incremental offsets.
        var forceRescan: Bool = false
        /// Test seam used to mutate a sessions tree between inventory capture
        /// and its final consistency validation.
        var codexInventoryBeforeCommitHook: (() -> Void)?
        /// Test seam used to mutate an existing file after inventory metadata
        /// has been captured but before the inventory is validated.
        var codexInventoryAfterMetadataHook: (() -> Void)?
        var codexFileBeforeSnapshotValidationHook: ((URL) -> Void)?
        var claudeFileBeforeSnapshotValidationHook: ((URL) -> Void)?

        init(
            codexSessionsRoot: URL? = nil,
            codexSessionsRoots: [URL]? = nil,
            claudeProjectsRoots: [URL]? = nil,
            cacheRoot: URL? = nil,
            codexTraceDatabaseURL: URL? = nil,
            codexScanCheckpoint: CodexScanCheckpoint? = nil,
            claudeLogProviderFilter: ClaudeLogProviderFilter = .all,
            forceRescan: Bool = false)
        {
            self.codexSessionsRoot = codexSessionsRoot
            self.codexSessionsRoots = codexSessionsRoots
            self.claudeProjectsRoots = claudeProjectsRoots
            self.cacheRoot = cacheRoot
            self.codexTraceDatabaseURL = codexTraceDatabaseURL
            self.codexScanCheckpoint = codexScanCheckpoint
            self.claudeLogProviderFilter = claudeLogProviderFilter
            self.forceRescan = forceRescan
        }
    }

    struct CodexParseResult {
        let days: [String: [String: [Int]]]
        var parsedBytes: Int64
        let lastModel: String?
        let lastTotals: CostUsageCodexTotals?
        let lastCountedTotals: CostUsageCodexTotals?
        let lastRawTotalsBaseline: CostUsageCodexTotals?
        let hasDivergentTotals: Bool
        let lastCodexTurnID: String?
        let sessionId: String?
        let forkedFromId: String?
        let lastTokenEventEndOffset: Int64?
        let lastTokenEventFingerprint: String?
        let lastTokenEventTimestamp: Date?
        let lastTokenEventTotalTokens: Int?
        let tokenEventWatermarks: [CostUsageTokenEventWatermark]
        let rows: [CodexUsageRow]
        var oversizedUsage = false
        var needsEarlierCacheRows = false
        var codexTierState: CodexTierState? = nil
    }

    enum CodexServiceTier: String, Codable, Equatable {
        case standard, priority, ultrafast

        static func reported(_ value: Any?) -> Self? {
            guard let value else { return nil }
            switch (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "priority", "fast": return .priority
            case "ultrafast": return .ultrafast
            // An explicit reset or unsupported value must not inherit a previous Fast setting.
            default: return .standard
            }
        }

        static func request(_ payload: [String: Any]) -> Self? {
            let info = payload["info"] as? [String: Any]
            return reported(info?["service_tier"] ?? payload["service_tier"])
        }

        static func context(_ payload: [String: Any]) -> (model: String?, tier: Self?) {
            let info = payload["info"] as? [String: Any]
            let model = payload["model"] as? String ?? payload["model_name"] as? String
                ?? info?["model"] as? String ?? info?["model_name"] as? String
            // In a turn context the outer setting owns the turn, even when
            // explicitly reset. Request-specific usage takes the opposite order.
            return (model, reported(payload["service_tier"] ?? info?["service_tier"]))
        }
    }

    /// File-local state. Settings are applied at a turn boundary, while a
    /// token_count override belongs only to the request carrying it.
    struct CodexTierState: Codable, Equatable {
        var thread: CodexServiceTier?
        var current: CodexServiceTier?
        private var acceleratedTurns: [String: CodexServiceTier] = [:]
        // A token_count can arrive after another turn has changed the model.
        // Keep this separate from the task_started ID used for trace matching.
        private var modelTurnID: String?
        private var modelsByTurn: [String: String]?

        mutating func recordModel(_ model: String?, turnID: String?, starting: Bool = false) {
            if starting || turnID != nil { modelTurnID = turnID }
            guard let modelTurnID, !modelTurnID.isEmpty,
                  let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return }
            if modelsByTurn == nil { modelsByTurn = [:] }
            modelsByTurn?[modelTurnID] = model
        }

        func resolvedModel(explicit: String?, turnID: String?, fallback: String?) -> String? {
            if let name = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
            if let turnID, !turnID.isEmpty {
                if let saved = modelsByTurn?[turnID] { return saved }
                if let modelTurnID, turnID != modelTurnID { return nil }
            }
            guard let name = fallback?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            return name
        }

        mutating func applySettings(_ payload: [String: Any], sessionID: String?) {
            if let owner = payload["thread_id"] as? String, let sessionID, owner != sessionID { return }
            guard let settings = payload["thread_settings"] as? [String: Any] else { return }
            thread = CodexServiceTier.reported(settings["service_tier"])
        }

        mutating func begin(turnID: String?, tier: CodexServiceTier? = nil) {
            if let tier { thread = tier }
            current = thread
            if let turnID {
                // Delayed events with an older explicit turn ID keep their own tier.
                acceleratedTurns[turnID] = current == .standard ? nil : current
            }
        }

        mutating func resume(turnID: String?, tier: CodexServiceTier?, active: inout String?) {
            // Untiered rollouts historically use task_started to join SQLite
            // traces. A model-only context must not redirect that join.
            guard tier != nil || thread != nil || current != nil else { return }
            if let turnID { active = turnID }
            begin(turnID: active, tier: tier)
        }

        func effective(for turnID: String?, active: String?) -> CodexServiceTier? {
            if let turnID, let active, turnID != active { return acceleratedTurns[turnID] }
            return current
        }

        var checkpoint: Self? {
            thread == nil && current == nil && acceleratedTurns.isEmpty
                && modelTurnID == nil && modelsByTurn == nil ? nil : self
        }
    }

    struct CodexUsageRow: Codable, Equatable {
        let day: String
        let model: String
        let turnID: String?
        let input: Int
        var cached: Int
        let output: Int
        var unclassified: Int? = nil
        var serviceTier: CodexServiceTier? = nil
        var requestTimestamp: Date? = nil

        var tokenCount: Int { input + output + (unclassified ?? 0) }
        var canPrice: Bool { unclassified == nil && model != "unknown" }
    }

    struct CodexScanState {
        var seenSessionIds: Set<String> = []
        var seenFileIds: Set<String> = []
        var unfinished: [String: CodexFileMetadata] = [:]
        var verifiedPrefixes: Set<String> = []
        var oversizedFiles: Set<String> = []
    }

    private struct CodexTimestampedTotals {
        let timestamp: String
        let date: Date?
        let totals: CostUsageCodexTotals
    }

    enum CodexForkBaseline {
        case resolved(CostUsageCodexTotals?)
        case unresolved
    }

    private static func codexTotalsEqual(_ lhs: CostUsageCodexTotals?, _ rhs: CostUsageCodexTotals?) -> Bool {
        if let lhs, let rhs, lhs.unclassified != nil || rhs.unclassified != nil {
            return lhs.tokenCount == rhs.tokenCount
        }
        return lhs?.input == rhs?.input && lhs?.cached == rhs?.cached && lhs?.output == rhs?.output
    }

    private static func codexTotalsAtLeast(_ lhs: CostUsageCodexTotals, _ rhs: CostUsageCodexTotals) -> Bool {
        if lhs.unclassified != nil || rhs.unclassified != nil { return lhs.tokenCount >= rhs.tokenCount }
        return lhs.input >= rhs.input && lhs.cached >= rhs.cached && lhs.output >= rhs.output
    }

    private static func codexTotalsAtMost(_ lhs: CostUsageCodexTotals, _ rhs: CostUsageCodexTotals) -> Bool {
        if lhs.unclassified != nil || rhs.unclassified != nil { return lhs.tokenCount <= rhs.tokenCount }
        return lhs.input <= rhs.input && lhs.cached <= rhs.cached && lhs.output <= rhs.output
    }

    private static func codexShouldPreferTotalDelta(
        rawBaseline: CostUsageCodexTotals?,
        currentTotal: CostUsageCodexTotals,
        totalDelta: CostUsageCodexTotals,
        lastDelta: CostUsageCodexTotals,
        sawDivergentTotals: Bool) -> Bool
    {
        guard !sawDivergentTotals, let rawBaseline else { return false }
        // Prefer an equally sized, fully itemized turn over an unclassified cumulative delta.
        if totalDelta.unclassified != nil, totalDelta.tokenCount == lastDelta.tokenCount { return false }
        return Self.codexTotalsAtLeast(currentTotal, rawBaseline)
            && Self.codexTotalsAtMost(totalDelta, lastDelta)
    }

    private static func codexAddTotals(
        _ lhs: CostUsageCodexTotals,
        _ rhs: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        let unclassified = (lhs.unclassified ?? 0) + (rhs.unclassified ?? 0)
        return CostUsageCodexTotals(
            input: lhs.input + rhs.input,
            cached: lhs.cached + rhs.cached,
            output: lhs.output + rhs.output,
            unclassified: unclassified > 0 ? unclassified : nil)
    }

    private static func codexMinTotals(
        _ lhs: CostUsageCodexTotals,
        _ rhs: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        if lhs.unclassified != nil || rhs.unclassified != nil {
            return lhs.tokenCount <= rhs.tokenCount ? lhs : rhs
        }
        return CostUsageCodexTotals(
            input: min(lhs.input, rhs.input),
            cached: min(lhs.cached, rhs.cached),
            output: min(lhs.output, rhs.output))
    }

    private static func codexTotalDelta(
        from baseline: CostUsageCodexTotals?,
        to current: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        let baseline = baseline ?? .init(input: 0, cached: 0, output: 0)
        if baseline.unclassified != nil || current.unclassified != nil {
            return .totalOnly(max(0, current.tokenCount - baseline.tokenCount))
        }
        return CostUsageCodexTotals(
            input: max(0, current.input - baseline.input),
            cached: max(0, current.cached - baseline.cached),
            output: max(0, current.output - baseline.output))
    }

    private static func codexDivergentTotalDelta(
        rawBaseline: CostUsageCodexTotals?,
        countedBaseline: CostUsageCodexTotals?,
        current: CostUsageCodexTotals) -> CostUsageCodexTotals
    {
        let rawBaseline = rawBaseline ?? .init(input: 0, cached: 0, output: 0)
        let countedBaseline = countedBaseline ?? .init(input: 0, cached: 0, output: 0)

        func delta(raw: Int, counted: Int, current: Int) -> Int {
            if current >= raw {
                return max(0, current - raw)
            }
            return max(0, current - counted)
        }

        if rawBaseline.unclassified != nil || countedBaseline.unclassified != nil || current.unclassified != nil {
            return .totalOnly(delta(raw: rawBaseline.tokenCount, counted: countedBaseline.tokenCount,
                                    current: current.tokenCount))
        }
        return CostUsageCodexTotals(
            input: delta(raw: rawBaseline.input, counted: countedBaseline.input, current: current.input),
            cached: delta(raw: rawBaseline.cached, counted: countedBaseline.cached, current: current.cached),
            output: delta(raw: rawBaseline.output, counted: countedBaseline.output, current: current.output))
    }

    struct CodexScanResources {
        let fileIndex: CodexSessionFileIndex
        let inheritedResolver: CodexInheritedTotalsResolver
        let committedFiles: [String: CostUsageFileUsage]
        let modelsDevCatalog: ModelsDevCatalog?
        let modelsDevCacheRoot: URL?
        let priorityTurns: [String: CodexPriorityTurnMetadata]
        var beforeSnapshotValidation: ((URL) -> Void)? = nil
        var allowUnfinishedFiles = false
    }

    struct CodexFileScanContext {
        let range: CostUsageDayRange
        let through: Date
        let forceFullScan: Bool
        let dropDeferredCodexRows: Bool
        let requiresTurnIDCache: Bool
        let changedPriorityTurnIDs: Set<String>
        let resources: CodexScanResources
        let checkCancellation: CancellationCheck?
    }

    struct CodexRefreshPlan {
        let refreshMs: Int64
        let roots: [URL]
        let rootsFingerprint: [String: Int64]
        let rootsChanged: Bool
        let needsSessionInventory: Bool
        let windowExpanded: Bool
        let needsCostCacheMigration: Bool
        let modelsDevCatalog: ModelsDevCatalog?
        let codexPricingKey: String
        let codexPriorityMetadataKey: String
        let hasPriorityMetadata: Bool
        let priorityTurns: [String: CodexPriorityTurnMetadata]
        let priorityTurnKeys: [String: String]
        let priorityTurnIDsByDay: [String: [String]]
        let pricingChanged: Bool
        let priorityMetadataChanged: Bool
        let priorityTurnsChanged: Bool
        let needsTurnIDCacheMigration: Bool
        let changedPriorityTurnIDs: Set<String>
        let shouldRefresh: Bool
    }

    final class CodexSessionFileIndex {
        private let files: [URL]
        private let filePaths: Set<String>
        private let roots: [URL]
        private let excludedSessionIDs: Set<String>
        private let excludedSourcePaths: Set<String>
        private let checkCancellation: CancellationCheck?
        private var nextUnindexedFile = 0
        private var didIndexRoots = false
        private var fileURLBySessionId: [String: URL] = [:]
        private var missingSessionIds: Set<String> = []

        init(
            files: [URL],
            roots: [URL],
            cachedSessionFiles: [String: URL] = [:],
            excludedSessionIDs: Set<String> = [],
            excludedSourcePaths: Set<String> = [],
            checkCancellation: CancellationCheck? = nil)
        {
            self.files = files.filter { !excludedSourcePaths.contains($0.path) }
            self.filePaths = Set(files.map(\.path)).union(excludedSourcePaths)
            self.roots = roots
            self.excludedSessionIDs = excludedSessionIDs
            self.excludedSourcePaths = excludedSourcePaths
            self.fileURLBySessionId = cachedSessionFiles.filter {
                !excludedSessionIDs.contains($0.key) && !excludedSourcePaths.contains($0.value.path)
            }
            self.checkCancellation = checkCancellation
        }

        func remember(fileURL: URL, sessionId: String?) {
            guard let sessionId, !sessionId.isEmpty, !self.excludedSessionIDs.contains(sessionId),
                  !self.excludedSourcePaths.contains(fileURL.path) else { return }
            self.fileURLBySessionId[sessionId] = fileURL
        }

        func fileURL(for sessionId: String) throws -> URL? {
            guard !self.excludedSessionIDs.contains(sessionId) else { return nil }
            if let cached = self.fileURLBySessionId[sessionId] {
                return cached
            }
            if self.missingSessionIds.contains(sessionId) {
                return nil
            }

            while self.nextUnindexedFile < self.files.count {
                try self.checkCancellation?()
                let fileURL = self.files[self.nextUnindexedFile]
                self.nextUnindexedFile += 1
                guard let indexedSessionId = try CostUsageScanner.parseCodexSessionIdentifier(
                    fileURL: fileURL,
                    checkCancellation: self.checkCancellation)
                else {
                    continue
                }
                guard !self.excludedSessionIDs.contains(indexedSessionId) else { continue }
                self.fileURLBySessionId[indexedSessionId] = fileURL
                if indexedSessionId == sessionId {
                    return fileURL
                }
            }

            if !self.didIndexRoots {
                try self.indexRoots()
                if let indexed = self.fileURLBySessionId[sessionId] {
                    return indexed
                }
            }

            self.missingSessionIds.insert(sessionId)
            return nil
        }

        private func indexRoots() throws {
            self.didIndexRoots = true
            guard !self.roots.isEmpty else { return }
            for root in self.roots {
                try self.checkCancellation?()
                guard let enumerator = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
                else { continue }

                while let fileURL = enumerator.nextObject() as? URL {
                    try self.checkCancellation?()
                    guard fileURL.pathExtension.lowercased() == "jsonl" else { continue }
                    guard !self.filePaths.contains(fileURL.path) else { continue }
                    guard let indexedSessionId = try CostUsageScanner.parseCodexSessionIdentifier(
                        fileURL: fileURL,
                        checkCancellation: self.checkCancellation)
                    else {
                        continue
                    }
                    guard !self.excludedSessionIDs.contains(indexedSessionId) else { continue }
                    // An unrelated root lookup must not replace a proven owner
                    // with an arbitrary duplicate encountered by enumeration.
                    if self.fileURLBySessionId[indexedSessionId] == nil {
                        self.fileURLBySessionId[indexedSessionId] = fileURL
                    }
                }
            }
        }
    }

    final class CodexInheritedTotalsResolver {
        private let fileIndex: CodexSessionFileIndex
        private let checkCancellation: CancellationCheck?
        private var snapshotsBySessionId: [String: [CodexTimestampedTotals]] = [:]

        init(fileIndex: CodexSessionFileIndex, checkCancellation: CancellationCheck?) {
            self.fileIndex = fileIndex
            self.checkCancellation = checkCancellation
        }

        func inheritedTotals(for sessionId: String, atOrBefore cutoffTimestamp: String) throws -> CodexForkBaseline {
            guard !cutoffTimestamp.isEmpty else {
                CostUsageScanner.log.warning(
                    "Codex cost usage fork timestamp missing; treating parent baseline as unresolved",
                    metadata: ["sessionId": sessionId])
                return .unresolved
            }
            let cutoffDate = CostUsageScanner.dateFromTimestamp(cutoffTimestamp)
            if cutoffDate == nil {
                CostUsageScanner.log.warning(
                    "Codex cost usage could not parse fork timestamp; falling back to lexical comparison",
                    metadata: ["sessionId": sessionId, "timestamp": cutoffTimestamp])
            }
            guard let snapshots = try self.snapshots(for: sessionId) else { return .unresolved }
            var inherited: CostUsageCodexTotals?
            for snapshot in snapshots {
                let isAtOrBefore: Bool = if let snapshotDate = snapshot.date, let cutoffDate {
                    snapshotDate <= cutoffDate
                } else {
                    snapshot.timestamp <= cutoffTimestamp
                }
                if isAtOrBefore {
                    inherited = snapshot.totals
                }
            }
            return .resolved(inherited)
        }

        private func snapshots(for sessionId: String) throws -> [CodexTimestampedTotals]? {
            if let cached = self.snapshotsBySessionId[sessionId] {
                return cached
            }
            try self.checkCancellation?()
            guard let fileURL = try self.fileIndex.fileURL(for: sessionId) else {
                CostUsageScanner.log.warning(
                    "Codex cost usage parent session file not found",
                    metadata: ["sessionId": sessionId])
                return nil
            }
            let parsed = try CostUsageScanner.parseCodexTokenSnapshots(
                fileURL: fileURL,
                checkCancellation: self.checkCancellation)
            guard let parsedSessionId = parsed.sessionId else {
                CostUsageScanner.log.warning(
                    "Codex cost usage parent session missing session metadata",
                    metadata: ["sessionId": sessionId, "path": fileURL.path])
                return nil
            }
            if parsedSessionId != sessionId {
                CostUsageScanner.log.warning(
                    "Codex cost usage parent session resolved to mismatched session id",
                    metadata: [
                        "requestedSessionId": sessionId,
                        "resolvedSessionId": parsedSessionId,
                        "path": fileURL.path,
                    ])
                return nil
            }
            self.snapshotsBySessionId[sessionId] = parsed.snapshots
            return parsed.snapshots
        }
    }

    struct ClaudeParseResult {
        let days: [String: [String: [Int]]]
        let rows: [ClaudeUsageRow]
        let parsedBytes: Int64
        var oversizedUsage = false
    }

    enum ClaudePathRole: String, Codable {
        case parent
        case subagent
    }

    struct ClaudeUsageRow: Codable {
        let dayKey: String
        let model: String
        let sessionId: String?
        let messageId: String?
        let requestId: String?
        let timestampUnixMs: Int64?
        let isSidechain: Bool
        let pathRole: ClaudePathRole
        let input: Int
        let cacheRead: Int
        let cacheCreate: Int
        let cacheCreate1h: Int?
        let output: Int
        let costNanos: Int
        let costPriced: Bool?
        var isIncomplete: Bool? = nil
        var isFast: Bool? = nil
    }

    static func loadDailyReport(
        provider: UsageProvider,
        since: Date,
        until: Date,
        now: Date = Date(),
        options: Options = Options()) -> CostUsageDailyReport
    {
        (
            try? self.loadDailyReportCancellable(
                provider: provider,
                since: since,
                until: until,
                now: now,
                options: options,
                requireClaudeCacheCommit: false,
                checkCancellation: nil)) ?? CostUsageDailyReport(data: [], summary: nil)
    }

    static func loadDailyReportCancellable(
        provider: UsageProvider,
        since: Date,
        until: Date,
        now: Date = Date(),
        options: Options = Options(),
        requireClaudeCacheCommit: Bool = true,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        let range = CostUsageDayRange(since: since, until: until)
        let emptyReport = CostUsageDailyReport(data: [], summary: nil)
        try checkCancellation?()

        switch provider {
        case .codex:
            return try self.loadCodexDaily(
                range: range,
                now: now,
                options: options,
                checkCancellation: checkCancellation)
        case .claude:
            return try self.loadClaudeDaily(
                provider: .claude,
                range: range,
                now: now,
                options: options,
                output: requireClaudeCacheCommit ? .committedReport : .report,
                checkCancellation: checkCancellation).report
        case .vertexai:
            var filtered = options
            if filtered.claudeLogProviderFilter == .all {
                filtered.claudeLogProviderFilter = .vertexAIOnly
            }
            return try self.loadClaudeDaily(
                provider: .vertexai,
                range: range,
                now: now,
                options: filtered,
                output: requireClaudeCacheCommit ? .committedReport : .report,
                checkCancellation: checkCancellation).report
        case .openai, .azureopenai, .zai, .gemini, .antigravity, .cursor, .opencode, .opencodego, .alibaba,
             .alibabatokenplan, .factory,
             .copilot, .devin, .minimax, .manus, .kilo, .kiro, .kimi, .kimik2, .moonshot, .augment, .jetbrains, .amp,
             .ollama, .t3chat, .synthetic, .openrouter, .elevenlabs, .warp, .perplexity, .mimo, .doubao, .abacus,
             .mistral, .deepseek, .codebuff, .crof, .windsurf, .zed, .venice, .commandcode, .stepfun, .bedrock, .grok,
             .groq, .llmproxy, .litellm, .deepgram, .poe, .chutes:
            return emptyReport
        }
    }

    // MARK: - Day keys

    struct CostUsageDayRange {
        let sinceKey: String
        let untilKey: String
        let scanSinceKey: String
        let scanUntilKey: String

        init(since: Date, until: Date) {
            self.sinceKey = Self.dayKey(from: since)
            self.untilKey = Self.dayKey(from: until)
            self.scanSinceKey = Self.dayKey(from: Calendar.current.date(byAdding: .day, value: -1, to: since) ?? since)
            self.scanUntilKey = Self.dayKey(from: Calendar.current.date(byAdding: .day, value: 1, to: until) ?? until)
        }

        static func dayKey(from date: Date) -> String {
            let cal = Calendar.current
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            let y = comps.year ?? 1970
            let m = comps.month ?? 1
            let d = comps.day ?? 1
            return String(format: "%04d-%02d-%02d", y, m, d)
        }

        static func isInRange(dayKey: String, since: String, until: String) -> Bool {
            if dayKey < since { return false }
            if dayKey > until { return false }
            return true
        }
    }

    // MARK: - Codex

    private static func defaultCodexSessionsRoot(options: Options) -> URL {
        if let override = options.codexSessionsRoot { return override }
        let env = ProcessInfo.processInfo.environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let env, !env.isEmpty {
            return URL(fileURLWithPath: env).appendingPathComponent("sessions", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    private static func codexSessionsRoots(options: Options) -> [URL] {
        let candidateRoots: [URL]
        if let explicitRoots = options.codexSessionsRoots, !explicitRoots.isEmpty {
            candidateRoots = explicitRoots
        } else {
            let root = self.defaultCodexSessionsRoot(options: options)
            if let archived = self.codexArchivedSessionsRoot(sessionsRoot: root) {
                candidateRoots = [root, archived]
            } else {
                candidateRoots = [root]
            }
        }

        // Cache keys, containment checks and token cursors all use canonical
        // paths. Re-resolving here on every refresh also turns a symlink
        // retarget into a roots fingerprint change.
        var seen = Set<String>()
        return candidateRoots.compactMap { root in
            let canonical = root.standardizedFileURL.resolvingSymlinksInPath()
            return seen.insert(canonical.path).inserted ? canonical : nil
        }
    }

    private static func codexArchivedSessionsRoot(sessionsRoot: URL) -> URL? {
        guard sessionsRoot.lastPathComponent == "sessions" else { return nil }
        return sessionsRoot
            .deletingLastPathComponent()
            .appendingPathComponent("archived_sessions", isDirectory: true)
    }

    private static func listCodexSessionFiles(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String,
        includeRecursive: Bool) throws -> [URL]
    {
        let partitioned = try self.listCodexSessionFilesByDatePartition(
            root: root,
            scanSinceKey: scanSinceKey,
            scanUntilKey: scanUntilKey)
        let flat = try self.listCodexSessionFilesFlat(
            root: root,
            scanSinceKey: scanSinceKey,
            scanUntilKey: scanUntilKey
        )
        let recursive = includeRecursive ? try self.listCodexLegacySessionFilesRecursive(root: root) : []
        var seen: Set<String> = []
        var out: [URL] = []
        for item in partitioned + flat + recursive where !seen.contains(item.path) {
            seen.insert(item.path)
            out.append(item)
        }
        return out
    }

    private static func cachedCodexSessionFiles(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        roots: [URL],
        excludingPaths: Set<String>) -> [URL]
    {
        cache.files.compactMap { path, usage in
            guard !excludingPaths.contains(path) else { return nil }
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            let fileURL = URL(fileURLWithPath: path)
            guard Self.isWithinCodexRoots(fileURL: fileURL, roots: roots) else { return nil }

            let hasRelevantDay = usage.days.keys.contains {
                CostUsageDayRange.isInRange(dayKey: $0, since: range.scanSinceKey, until: range.scanUntilKey)
            }
            let metadata = Self.codexFileMetadata(fileURL: fileURL)
            let currentGeneration = metadata.fileId
                ?? fileURL.standardizedFileURL.resolvingSymlinksInPath().path
            let cachedParsedBytes = usage.parsedBytes ?? usage.size
            let changedOrDeferred = usage.sourceGeneration != currentGeneration
                || usage.sourceStatFingerprint != metadata.statFingerprint
                || usage.sourceChangeTimeNanoseconds != metadata.changeTimeNanoseconds
                || usage.mtimeUnixMs != metadata.mtimeUnixMs
                || usage.size != metadata.size
                || cachedParsedBytes < metadata.size
            // A rollout can remain open for months. If an old cached file is
            // appended today, its historical contribution may be outside the
            // current window, but the new bytes still have to be scanned.
            guard hasRelevantDay || changedOrDeferred else { return nil }
            return fileURL
        }
    }

    private static func cachedCodexSessionIndex(
        cache: CostUsageCache,
        roots: [URL],
        knownExistingPaths: Set<String>) -> [String: URL]
    {
        var out: [String: URL] = [:]
        for (path, usage) in cache.files {
            guard usage.codexInventoryOnly != true else { continue }
            guard let sessionId = usage.sessionId, !sessionId.isEmpty else { continue }
            if knownExistingPaths.contains(path) {
                out[sessionId] = URL(fileURLWithPath: path)
                continue
            }
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let fileURL = URL(fileURLWithPath: path)
            guard Self.isWithinCodexRoots(fileURL: fileURL, roots: roots) else { continue }
            out[sessionId] = fileURL
        }
        return out
    }

    private static func codexRootsFingerprint(_ roots: [URL]) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for root in roots {
            let canonical = root.standardizedFileURL.resolvingSymlinksInPath()
            let metadata = Self.codexFileMetadata(fileURL: canonical)
            let identity = metadata.fileId ?? "missing"
            out["\(canonical.path)|\(identity)"] =
                (try? Self.codexDirectoryFingerprint(at: canonical)) ?? -1
        }
        return out
    }

    static func codexRootsFingerprint(options: Options) -> [String: Int64] {
        self.codexRootsFingerprint(self.codexSessionsRoots(options: options))
    }

    private static func codexPricingKey(modelsDevArtifact: ModelsDevCacheArtifact?) -> String {
        let builtInFingerprint = CostUsagePricing.codexBuiltInPricingFingerprint()
        let builtInHash = Self.sha256Hex(Data(builtInFingerprint.utf8))
        guard let modelsDevArtifact else {
            return "builtin-\(builtInHash)"
        }
        let modelsDevFingerprint = self.modelsDevPricingFingerprint(modelsDevArtifact.catalog)
        let modelsDevHash = Self.sha256Hex(Data(modelsDevFingerprint.utf8))
        return "models-dev-v\(modelsDevArtifact.version)-\(modelsDevHash)-builtin-\(builtInHash)"
    }

    private static func modelsDevPricingFingerprint(_ catalog: ModelsDevCatalog) -> String {
        var parts: [String] = []
        for providerID in catalog.providers.keys.sorted() {
            guard let provider = catalog.providers[providerID] else { continue }
            parts.append("provider=\(providerID)|\(provider.id ?? "")")
            for modelKey in provider.models.keys.sorted() {
                guard let model = provider.models[modelKey] else { continue }
                let cost = model.cost
                let contextOver200K = cost?.contextOver200K
                parts.append([
                    "model=\(modelKey)",
                    model.id,
                    Self.optionalDoubleFingerprint(cost?.input),
                    Self.optionalDoubleFingerprint(cost?.output),
                    Self.optionalDoubleFingerprint(cost?.cacheRead),
                    Self.optionalDoubleFingerprint(cost?.cacheWrite),
                    Self.optionalDoubleFingerprint(contextOver200K?.input),
                    Self.optionalDoubleFingerprint(contextOver200K?.output),
                    Self.optionalDoubleFingerprint(contextOver200K?.cacheRead),
                    Self.optionalDoubleFingerprint(contextOver200K?.cacheWrite),
                    model.limit?.context.map(String.init) ?? "nil",
                ].joined(separator: "|"))
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func optionalDoubleFingerprint(_ value: Double?) -> String {
        guard let value else { return "nil" }
        return String(format: "%.17g", value)
    }

    private static func codexPriorityMetadataKey(databaseURL: URL?) -> String {
        let url = databaseURL ?? self.defaultCodexPriorityDatabaseURL()
        let path = url.standardizedFileURL.path
        return FileManager.default.fileExists(atPath: path) ? "sqlite:\(path)" : "missing:\(path)"
    }

    private static func codexPriorityMetadataChanged(old: String?, new: String) -> Bool {
        guard let old, old != new else { return false }
        return new.hasPrefix("sqlite:")
    }

    private static func codexPriorityTurnKeys(
        _ priorityTurns: [String: CodexPriorityTurnMetadata]) -> [String: String]
    {
        var partsByDay: [String: [String]] = [:]
        for (turnID, turn) in priorityTurns {
            guard let dayKey = self.codexPriorityDayKey(turn) else { continue }
            partsByDay[dayKey, default: []].append([
                turnID,
                turn.model ?? "",
                turn.timestamp ?? "",
                turn.threadID ?? "",
            ].joined(separator: "|"))
        }
        var out: [String: String] = [:]
        for (dayKey, parts) in partsByDay {
            out[dayKey] = self.sha256Hex(Data(parts.sorted().joined(separator: "\n").utf8))
        }
        return out
    }

    private static func codexPriorityTurnIDsByDay(
        _ priorityTurns: [String: CodexPriorityTurnMetadata]) -> [String: [String]]
    {
        var out: [String: Set<String>] = [:]
        for (turnID, turn) in priorityTurns {
            guard let dayKey = self.codexPriorityDayKey(turn) else { continue }
            out[dayKey, default: []].insert(turnID)
        }
        return out.mapValues { $0.sorted() }
    }

    private static func codexPriorityDayKey(_ turn: CodexPriorityTurnMetadata) -> String? {
        guard let timestamp = turn.timestamp else { return nil }
        let dayKeyFromEpoch = Int64(timestamp).map {
            CostUsageDayRange.dayKey(from: Date(timeIntervalSince1970: TimeInterval($0)))
        }
        return dayKeyFromEpoch ?? self.dayKeyFromTimestamp(timestamp) ?? self.dayKeyFromParsedISO(timestamp)
    }

    private static func codexPriorityTurnKeysChanged(
        old: [String: String]?,
        new: [String: String],
        range: CostUsageDayRange) -> Bool
    {
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
            where old?[dayKey] != new[dayKey]
        {
            return true
        }
        return false
    }

    private static func changedPriorityTurnIDs(
        old: [String: [String]]?,
        new: [String: [String]],
        oldKeys: [String: String]?,
        newKeys: [String: String],
        range: CostUsageDayRange) -> Set<String>
    {
        var out = Set<String>()
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey) {
            let oldIDs = Set(old?[dayKey] ?? [])
            let newIDs = Set(new[dayKey] ?? [])
            if oldIDs != newIDs || oldKeys?[dayKey] != newKeys[dayKey] {
                out.formUnion(oldIDs)
                out.formUnion(newIDs)
            }
        }
        return out
    }

    private static func mergePriorityTurnKeys(
        existing: [String: String]?,
        new: [String: String],
        range: CostUsageDayRange,
        retainedSinceKey: String,
        retainedUntilKey: String) -> [String: String]?
    {
        var out = existing ?? [:]
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey) {
            out[dayKey] = new[dayKey]
        }
        out = out.filter { key, _ in
            CostUsageDayRange.isInRange(dayKey: key, since: retainedSinceKey, until: retainedUntilKey)
        }
        return out.isEmpty ? nil : out
    }

    private static func mergePriorityTurnIDsByDay(
        existing: [String: [String]]?,
        new: [String: [String]],
        range: CostUsageDayRange,
        retainedSinceKey: String,
        retainedUntilKey: String) -> [String: [String]]?
    {
        var out = existing ?? [:]
        for dayKey in self.dayKeys(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey) {
            out[dayKey] = new[dayKey] ?? []
        }
        out = out.filter { key, _ in
            CostUsageDayRange.isInRange(dayKey: key, since: retainedSinceKey, until: retainedUntilKey)
        }
        return out.isEmpty ? nil : out
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct CodexSessionInventoryFile {
        let url: URL
        let metadata: CodexFileMetadata
        let sessionId: String?
        let forkedFromId: String?
        let forkTimestamp: String?
    }

    private struct CodexSessionInventory {
        let files: [CodexSessionInventoryFile]
        let directoryFingerprints: [String: Int64]
    }

    private struct CodexDuplicateCurrentCopy {
        let path: String
        let url: URL
        let cached: CostUsageFileUsage
        let metadata: CodexFileMetadata
        let currentSessionId: String
        let currentForkedFromId: String?
        let changed: Bool
    }

    private struct CodexDuplicateReconciliation {
        let scanURLs: [URL]
        let quarantinedPaths: Set<String>
    }

    enum CodexInventoryError: Error {
        case changedDuringEnumeration
        case ambiguousDuplicateSession(String)
    }

    enum CodexFilePrefixRelationship {
        case identical
        case lhsIsPrefix
        case rhsIsPrefix
        case divergent
    }

    static func codexStableStatFingerprint(_ info: stat) -> Int64 {
        #if os(Linux)
        let modifiedSeconds = Int64(info.st_mtim.tv_sec)
        let modifiedNanoseconds = Int64(info.st_mtim.tv_nsec)
        let changedSeconds = Int64(info.st_ctim.tv_sec)
        let changedNanoseconds = Int64(info.st_ctim.tv_nsec)
        let createdSeconds: Int64 = 0
        let createdNanoseconds: Int64 = 0
        #else
        let modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        let modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        let changedSeconds = Int64(info.st_ctimespec.tv_sec)
        let changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        let createdSeconds = Int64(info.st_birthtimespec.tv_sec)
        let createdNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        #endif
        var hash: UInt64 = 14_695_981_039_346_656_037
        func mix(_ value: Int64) {
            hash ^= UInt64(bitPattern: value)
            hash &*= 1_099_511_628_211
        }
        mix(Int64(info.st_dev))
        mix(Int64(info.st_ino))
        mix(Int64(info.st_mode))
        mix(modifiedSeconds)
        mix(modifiedNanoseconds)
        mix(changedSeconds)
        mix(changedNanoseconds)
        mix(createdSeconds)
        mix(createdNanoseconds)
        return Int64(bitPattern: hash)
    }

    private static func codexDirectoryFingerprint(at url: URL) throws -> Int64 {
        var info = stat()
        let result = url.path.withCString { lstat($0, &info) }
        if result != 0 {
            if errno == ENOENT { return -1 }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Self.codexStableStatFingerprint(info)
    }

    private static func currentCodexDirectoryFingerprints(
        paths: Dictionary<String, Int64>.Keys
    ) throws -> [String: Int64] {
        var result: [String: Int64] = [:]
        for path in paths {
            result[path] = try self.codexDirectoryFingerprint(at: URL(fileURLWithPath: path))
        }
        return result
    }

    private static func inventoryCodexSessionFiles(
        roots: [URL],
        afterMetadataHook: (() -> Void)?,
        checkCancellation: CancellationCheck?
    ) throws -> CodexSessionInventory {
        var rawFiles: [(url: URL, metadata: CodexFileMetadata)] = []
        var directoryFingerprints: [String: Int64] = [:]
        var seenPaths = Set<String>()

        for root in roots {
            try checkCancellation?()
            let normalizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
            directoryFingerprints[normalizedRoot.path] = try self.codexDirectoryFingerprint(at: normalizedRoot)
            guard FileManager.default.fileExists(atPath: normalizedRoot.path) else { continue }

            var enumerationError: Error?
            guard let enumerator = FileManager.default.enumerator(
                at: normalizedRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, error in
                    enumerationError = error
                    return false
                }
            ) else {
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileReadUnknownError,
                    userInfo: [NSFilePathErrorKey: normalizedRoot.path]
                )
            }

            while let item = enumerator.nextObject() as? URL {
                try checkCancellation?()
                let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                if values.isDirectory == true {
                    let normalizedDirectory = item.standardizedFileURL.resolvingSymlinksInPath()
                    directoryFingerprints[normalizedDirectory.path] = try self.codexDirectoryFingerprint(
                        at: normalizedDirectory
                    )
                    continue
                }
                guard values.isRegularFile == true,
                      item.pathExtension.lowercased() == "jsonl"
                else { continue }

                let metadata = Self.codexFileMetadata(fileURL: item)
                guard metadata.fileId != nil else {
                    throw NSError(
                        domain: NSCocoaErrorDomain,
                        code: NSFileReadUnknownError,
                        userInfo: [NSFilePathErrorKey: item.path]
                    )
                }
                guard seenPaths.insert(metadata.path).inserted else { continue }
                rawFiles.append((url: item, metadata: metadata))
            }
            if let enumerationError { throw enumerationError }
        }

        var files: [CodexSessionInventoryFile] = []
        files.reserveCapacity(rawFiles.count)
        for rawFile in rawFiles {
            try checkCancellation?()
            let sessionMetadata = try Self.parseCodexSessionMetadata(
                fileURL: rawFile.url,
                checkCancellation: checkCancellation
            )
            files.append(CodexSessionInventoryFile(
                url: rawFile.url,
                metadata: rawFile.metadata,
                sessionId: sessionMetadata?.sessionId,
                forkedFromId: sessionMetadata?.forkedFromId,
                forkTimestamp: sessionMetadata?.forkTimestamp
            ))
        }

        afterMetadataHook?()

        // Do not commit a mixed inventory if a directory changed while it was
        // being walked. An append to an existing generation is allowed: its
        // captured size remains a safe lower frontier and the normal scan path
        // will consume the appended bytes now or on the next refresh.
        guard try Self.currentCodexDirectoryFingerprints(paths: directoryFingerprints.keys)
            == directoryFingerprints
        else {
            throw CodexInventoryError.changedDuringEnumeration
        }
        for file in files {
            let current = Self.codexFileMetadata(fileURL: file.url)
            guard current.fileId == file.metadata.fileId else {
                throw CodexInventoryError.changedDuringEnumeration
            }
        }

        return CodexSessionInventory(
            files: files,
            directoryFingerprints: directoryFingerprints
        )
    }

    static func codexFilePrefixRelationship(
        lhsURL: URL,
        rhsURL: URL,
        checkCancellation: CancellationCheck?
    ) throws -> CodexFilePrefixRelationship {
        let lhsStart = Self.codexFileMetadata(fileURL: lhsURL)
        let rhsStart = Self.codexFileMetadata(fileURL: rhsURL)
        guard lhsStart.fileId != nil, rhsStart.fileId != nil else {
            throw CodexInventoryError.changedDuringEnumeration
        }
        let lhsFingerprint = try Self.codexDirectoryFingerprint(at: lhsURL)
        let rhsFingerprint = try Self.codexDirectoryFingerprint(at: rhsURL)

        try checkCancellation?()
        let lhsHandle = try FileHandle(forReadingFrom: lhsURL)
        defer { try? lhsHandle.close() }
        let rhsHandle = try FileHandle(forReadingFrom: rhsURL)
        defer { try? rhsHandle.close() }
        try checkCancellation?()

        let lhsDescriptorStart = Self.codexFileMetadata(
            fileDescriptor: lhsHandle.fileDescriptor,
            path: lhsURL.path
        )
        let rhsDescriptorStart = Self.codexFileMetadata(
            fileDescriptor: rhsHandle.fileDescriptor,
            path: rhsURL.path
        )
        guard Self.codexFileMetadataIsSameSnapshot(lhsDescriptorStart, lhsStart),
              Self.codexFileMetadataIsSameSnapshot(rhsDescriptorStart, rhsStart),
              Self.codexFileMetadataIsSameSnapshot(
                  Self.codexFileMetadata(fileURL: lhsURL),
                  lhsStart
              ),
              Self.codexFileMetadataIsSameSnapshot(
                  Self.codexFileMetadata(fileURL: rhsURL),
                  rhsStart
              )
        else {
            throw CodexInventoryError.changedDuringEnumeration
        }

        var remaining = min(lhsStart.size, rhsStart.size)
        var matched = true
        while remaining > 0 {
            try checkCancellation?()
            let count = Int(min(remaining, 64 * 1024))
            guard let lhsChunk = try lhsHandle.read(upToCount: count), lhsChunk.count == count,
                  let rhsChunk = try rhsHandle.read(upToCount: count), rhsChunk.count == count
            else {
                throw CodexInventoryError.changedDuringEnumeration
            }
            if lhsChunk != rhsChunk {
                matched = false
                break
            }
            remaining -= Int64(count)
        }

        let lhsDescriptorEnd = Self.codexFileMetadata(
            fileDescriptor: lhsHandle.fileDescriptor,
            path: lhsURL.path
        )
        let rhsDescriptorEnd = Self.codexFileMetadata(
            fileDescriptor: rhsHandle.fileDescriptor,
            path: rhsURL.path
        )
        let lhsEnd = Self.codexFileMetadata(fileURL: lhsURL)
        let rhsEnd = Self.codexFileMetadata(fileURL: rhsURL)
        guard Self.codexFileMetadataIsSameSnapshot(lhsDescriptorEnd, lhsDescriptorStart),
              Self.codexFileMetadataIsSameSnapshot(rhsDescriptorEnd, rhsDescriptorStart),
              Self.codexFileMetadataIsSameSnapshot(lhsEnd, lhsStart),
              Self.codexFileMetadataIsSameSnapshot(rhsEnd, rhsStart),
              try Self.codexDirectoryFingerprint(at: lhsURL) == lhsFingerprint,
              try Self.codexDirectoryFingerprint(at: rhsURL) == rhsFingerprint
        else {
            throw CodexInventoryError.changedDuringEnumeration
        }

        guard matched else { return .divergent }
        if lhsStart.size == rhsStart.size { return .identical }
        return lhsStart.size < rhsStart.size ? .lhsIsPrefix : .rhsIsPrefix
    }

    private enum CodexContributionEvidence {
        case noUsage(fingerprint: String)
        case hasUsage
        case unresolved
    }

    /// Absence of usage is only evidence after every complete JSON line has
    /// been validated. A malformed, oversized or unfinished line is not zero.
    private static func codexContributionEvidence(
        entry: CodexSessionInventoryFile,
        checkCancellation: CancellationCheck?
    ) throws -> CodexContributionEvidence {
        let handle = try FileHandle(forReadingFrom: entry.url)
        defer { try? handle.close() }
        func validateSnapshot() throws {
            guard Self.codexFileMetadataIsSameSnapshot(
                Self.codexFileMetadata(fileDescriptor: handle.fileDescriptor, path: entry.metadata.path),
                entry.metadata
            ), Self.codexFileMetadataIsSameSnapshot(Self.codexFileMetadata(fileURL: entry.url), entry.metadata)
            else { throw CodexInventoryError.changedDuringEnumeration }
        }
        try validateSnapshot()
        var buffer = Data()
        var digest = SHA256()
        var readBytes: Int64 = 0
        var sawMetadata = false
        let newline = Data([0x0A])
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try checkCancellation?()
            readBytes += Int64(chunk.count)
            digest.update(data: chunk)
            buffer.append(chunk)
            while let newlineRange = buffer.range(of: newline) {
                let line = buffer.subdata(in: 0..<newlineRange.lowerBound)
                buffer.removeSubrange(0..<newlineRange.upperBound)
                if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { continue }
                let evidence: CodexContributionEvidence? = autoreleasepool {
                    guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                          let type = object["type"] as? String,
                          !type.isEmpty else { return .unresolved }
                    let payload = object["payload"] as? [String: Any]
                    if type == "session_meta" {
                        guard !sawMetadata,
                              Self.codexSessionId(from: object, payload: payload) == entry.sessionId,
                              Self.codexForkParentId(from: payload) == entry.forkedFromId,
                              (payload?["timestamp"] as? String ?? object["timestamp"] as? String)
                                == entry.forkTimestamp
                        else { return .unresolved }
                        sawMetadata = true
                    } else if !sawMetadata {
                        return .unresolved
                    }
                    if type == "token_count" { return .unresolved }
                    if payload?["type"] as? String == "token_count" {
                        guard type == "event_msg" else { return .unresolved }
                        guard let info = payload?["info"], !(info is NSNull) else { return nil }
                        guard let info = info as? [String: Any] else { return .unresolved }
                        for key in ["total_token_usage", "last_token_usage"] {
                            guard let value = info[key], !(value is NSNull) else { continue }
                            guard let usage = value as? [String: Any],
                                  ["input_tokens", "cached_input_tokens", "output_tokens", "total_tokens"]
                                    .contains(where: { usage[$0] as? Int != nil })
                            else { return .unresolved }
                            return .hasUsage
                        }
                    }
                    return nil
                }
                if let evidence {
                    try validateSnapshot()
                    return evidence
                }
            }
            // This is a conservative proof path, not a lossy usage parser.
            if buffer.count > Self.codexMaxLineBytes + 1 { return .unresolved }
        }
        try validateSnapshot()
        guard buffer.isEmpty, sawMetadata, readBytes == entry.metadata.size else { return .unresolved }
        return .noUsage(fingerprint: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private static func codexInventoryOwnerPaths(
        files: [CodexSessionInventoryFile],
        cache: CostUsageCache,
        previousOwnerUsageBySessionId: [String: CostUsageFileUsage],
        previousNoncontributingSessionIDs: Set<String>,
        noncontributingProofs: inout [String: String],
        quarantinedPaths: inout Set<String>,
        identityConflicts: inout [CostUsageScanWarning],
        checkCancellation: CancellationCheck?
    ) throws -> [String: String] {
        let grouped = Dictionary(grouping: files) { entry in
            entry.sessionId.flatMap { $0.isEmpty ? nil : $0 }
        }
        var result: [String: String] = [:]

        for (sessionID, entries) in grouped {
            guard let sessionID else { continue }
            let eligibleEntries = entries.filter { entry in
                guard let cached = cache.files[entry.metadata.path],
                      cached.codexDuplicateQuarantined == true
                else { return true }
                let generation = entry.metadata.fileId
                    ?? entry.url.standardizedFileURL.resolvingSymlinksInPath().path
                let quarantineIsStillCurrent = cached.sessionId == sessionID
                    && cached.sourceGeneration == generation
                    && cached.sourceStatFingerprint == entry.metadata.statFingerprint
                    && cached.sourceChangeTimeNanoseconds == entry.metadata.changeTimeNanoseconds
                    && cached.mtimeUnixMs == entry.metadata.mtimeUnixMs
                    && cached.size == entry.metadata.size
                return !quarantineIsStillCurrent
            }
            guard !eligibleEntries.isEmpty else {
                throw CodexInventoryError.ambiguousDuplicateSession(sessionID)
            }
            if eligibleEntries.count == 1 {
                result[sessionID] = eligibleEntries[0].metadata.path
                continue
            }

            let cachedOwnerPaths = Set(cache.files.compactMap { path, usage in
                usage.codexInventoryOnly != true && usage.sessionId == sessionID ? path : nil
            })
            let candidates = eligibleEntries.sorted { lhs, rhs in
                let lhsWasOwner = cachedOwnerPaths.contains(lhs.metadata.path)
                let rhsWasOwner = cachedOwnerPaths.contains(rhs.metadata.path)
                if lhsWasOwner != rhsWasOwner { return lhsWasOwner }
                if lhs.metadata.size != rhs.metadata.size { return lhs.metadata.size > rhs.metadata.size }
                return lhs.metadata.path < rhs.metadata.path
            }

            var selected: CodexSessionInventoryFile?
            for candidate in candidates {
                var coversEveryCopy = true
                for other in eligibleEntries where other.metadata.path != candidate.metadata.path {
                    let relationship = try Self.codexFilePrefixRelationship(
                        lhsURL: candidate.url,
                        rhsURL: other.url,
                        checkCancellation: checkCancellation
                    )
                    guard relationship == .identical || relationship == .rhsIsPrefix else {
                        coversEveryCopy = false
                        break
                    }
                }
                if coversEveryCopy {
                    selected = candidate
                    break
                }
            }

            if selected == nil {
                // A cancelled initialization rollout can share the same ID
                // with the later real rollout without being a byte prefix.
                // Ignore only fully proven no-usage copies; never choose by size.
                let first = eligibleEntries[0]
                let sameForkBoundary = eligibleEntries.allSatisfy {
                    $0.forkedFromId == first.forkedFromId
                        && (first.forkedFromId == nil
                            || (first.forkTimestamp?.isEmpty == false && $0.forkTimestamp == first.forkTimestamp))
                }
                var proofs: [String: String] = [:]
                var usageEntries: [CodexSessionInventoryFile] = []
                var hasUnresolvedCopy = false
                if sameForkBoundary {
                    for entry in eligibleEntries {
                        switch try Self.codexContributionEvidence(entry: entry, checkCancellation: checkCancellation) {
                        case let .noUsage(fingerprint): proofs[entry.metadata.path] = fingerprint
                        case .hasUsage: usageEntries.append(entry)
                        case .unresolved: hasUnresolvedCopy = true
                        }
                    }
                }
                if !proofs.isEmpty, !hasUnresolvedCopy, !usageEntries.isEmpty {
                    for candidate in usageEntries {
                        var coversUsageCopies = true
                        for other in usageEntries where other.metadata.path != candidate.metadata.path {
                            let relation = try Self.codexFilePrefixRelationship(
                                lhsURL: candidate.url, rhsURL: other.url, checkCancellation: checkCancellation
                            )
                            if relation != .identical && relation != .rhsIsPrefix {
                                coversUsageCopies = false
                                break
                            }
                        }
                        if coversUsageCopies {
                            selected = candidate
                            noncontributingProofs.merge(proofs) { _, new in new }
                            break
                        }
                    }
                }
            }

            if selected == nil {
                // Inventory runs before the global duplicate reconciler. Apply
                // the same committed-frontier fallback here so an atomic owner
                // replacement cannot block recovery from a stable full copy.
                let cachedOwners = cache.files.filter { _, usage in
                    usage.codexInventoryOnly != true && usage.sessionId == sessionID
                }.sorted(by: { $0.key < $1.key })
                guard cachedOwners.count <= 1 else {
                    throw CodexInventoryError.ambiguousDuplicateSession(sessionID)
                }
                let cachedOwnerUsage = cachedOwners.first?.value ?? previousOwnerUsageBySessionId[sessionID]
                guard !previousNoncontributingSessionIDs.contains(sessionID), let cachedOwnerUsage
                else {
                    // A reused ID is not proof that one divergent rollout is
                    // authoritative. Keep every source, exclude only this group
                    // from the aggregate, and expose the omission to the caller.
                    // Other independent sessions can still be counted safely.
                    identityConflicts.append(CostUsageScanWarning(
                        reason: .ambiguousSessionIdentity,
                        sessionID: sessionID,
                        sourcePaths: entries.map(\.metadata.path)
                    ))
                    continue
                }
                var frontierCandidates: [CodexSessionInventoryFile] = []
                for candidate in eligibleEntries {
                    if try Self.codexFileMatchesCommittedFrontier(
                        fileURL: candidate.url,
                        cached: cachedOwnerUsage,
                        checkCancellation: checkCancellation
                    ) {
                        frontierCandidates.append(candidate)
                    }
                }
                let orderedTrusted = frontierCandidates.sorted { lhs, rhs in
                    if lhs.metadata.size != rhs.metadata.size {
                        return lhs.metadata.size > rhs.metadata.size
                    }
                    return lhs.metadata.path < rhs.metadata.path
                }
                for candidate in orderedTrusted {
                    var coversEveryTrustedCopy = true
                    for other in frontierCandidates
                        where other.metadata.path != candidate.metadata.path
                    {
                        let relationship = try Self.codexFilePrefixRelationship(
                            lhsURL: candidate.url,
                            rhsURL: other.url,
                            checkCancellation: checkCancellation
                        )
                        guard relationship == .identical || relationship == .rhsIsPrefix else {
                            coversEveryTrustedCopy = false
                            break
                        }
                    }
                    if coversEveryTrustedCopy {
                        selected = candidate
                        break
                    }
                }
                guard let trusted = selected else {
                    throw CodexInventoryError.ambiguousDuplicateSession(sessionID)
                }
                for candidate in eligibleEntries where candidate.metadata.path != trusted.metadata.path {
                    let relationship = try Self.codexFilePrefixRelationship(
                        lhsURL: trusted.url,
                        rhsURL: candidate.url,
                        checkCancellation: checkCancellation
                    )
                    if relationship != .identical && relationship != .rhsIsPrefix {
                        quarantinedPaths.insert(candidate.metadata.path)
                    }
                }
            }
            guard let selected else { throw CodexInventoryError.ambiguousDuplicateSession(sessionID) }
            result[sessionID] = selected.metadata.path
        }

        return result
    }

    private static func reconcileCodexDuplicateRolesBeforeScan(
        cache: inout CostUsageCache,
        checkCancellation: CancellationCheck?
    ) throws -> CodexDuplicateReconciliation {
        var pathsNeedingScan: [URL] = []
        var quarantinedPaths = Set<String>()

        func coveringCopy(
            in candidates: [CodexDuplicateCurrentCopy],
            preferExistingOwner: Bool
        ) throws -> CodexDuplicateCurrentCopy? {
            let ordered = candidates.sorted { lhs, rhs in
                if preferExistingOwner {
                    let lhsWasOwner = lhs.cached.codexInventoryOnly != true
                        && lhs.cached.sessionId == lhs.currentSessionId
                    let rhsWasOwner = rhs.cached.codexInventoryOnly != true
                        && rhs.cached.sessionId == rhs.currentSessionId
                    if lhsWasOwner != rhsWasOwner { return lhsWasOwner }
                }
                if lhs.metadata.size != rhs.metadata.size { return lhs.metadata.size > rhs.metadata.size }
                return lhs.path < rhs.path
            }
            for candidate in ordered {
                var coversEveryCopy = true
                for other in candidates where other.path != candidate.path {
                    let relationship = try Self.codexFilePrefixRelationship(
                        lhsURL: candidate.url,
                        rhsURL: other.url,
                        checkCancellation: checkCancellation
                    )
                    guard relationship == .identical || relationship == .rhsIsPrefix else {
                        coversEveryCopy = false
                        break
                    }
                }
                if coversEveryCopy { return candidate }
            }
            return nil
        }

        // Reconcile every duplicate component from one immutable filesystem/cache
        // snapshot. Mutating one cached session group before inspecting another
        // makes simultaneous A -> B / B -> C moves depend on dictionary order.
        let cachedFilesSnapshot = cache.files
        let originalEntries: [(path: String, usage: CostUsageFileUsage, sessionId: String)] =
            cachedFilesSnapshot.compactMap { path, usage in
                guard usage.codexIdentityConflict != true,
                      usage.codexNoncontributingDuplicate != true,
                      let sessionId = usage.sessionId, !sessionId.isEmpty else { return nil }
                return (path: path, usage: usage, sessionId: sessionId)
            }
        let originalGroups = Dictionary(grouping: originalEntries, by: { $0.sessionId })

        var copiesByPath: [String: CodexDuplicateCurrentCopy] = [:]
        var snapshotErrorsByPath: [String: Error] = [:]
        var missingMetadataPaths = Set<String>()
        var repairedNoMetadataSessionIds = Set<String>()
        copiesByPath.reserveCapacity(originalEntries.count)

        for entry in originalEntries.sorted(by: { $0.path < $1.path }) {
            try checkCancellation?()
            let url = URL(fileURLWithPath: entry.path)
            let metadata = Self.codexFileMetadata(fileURL: url)
            guard metadata.fileId != nil else {
                missingMetadataPaths.insert(entry.path)
                continue
            }
            let currentGeneration = metadata.fileId
                ?? url.standardizedFileURL.resolvingSymlinksInPath().path
            let changed = entry.usage.sourceGeneration != currentGeneration
                || entry.usage.sourceStatFingerprint != metadata.statFingerprint
                || entry.usage.sourceChangeTimeNanoseconds != metadata.changeTimeNanoseconds
                || entry.usage.mtimeUnixMs != metadata.mtimeUnixMs
                || entry.usage.size != metadata.size

            var parsedMetadata: CodexSessionMetadata?
            if changed {
                do {
                    parsedMetadata = try Self.parseCodexSessionMetadata(
                        fileURL: url,
                        checkCancellation: checkCancellation
                    )
                } catch {
                    snapshotErrorsByPath[entry.path] = error
                    continue
                }
            }
            let currentSessionId = parsedMetadata?.sessionId ?? (changed ? nil : entry.sessionId)
            guard let currentSessionId, !currentSessionId.isEmpty else {
                missingMetadataPaths.insert(entry.path)
                continue
            }
            copiesByPath[entry.path] = CodexDuplicateCurrentCopy(
                path: entry.path,
                url: url,
                cached: entry.usage,
                metadata: metadata,
                currentSessionId: currentSessionId,
                currentForkedFromId: parsedMetadata?.forkedFromId ?? entry.usage.forkedFromId,
                changed: changed
            )
        }

        // A metadata-less inventory sentinel may be repaired or replaced later.
        // Parse all such paths into the same immutable plan so two repairs to the
        // same session cannot manufacture an owner stub in path order.
        let deferredNoMetadataEntries = cachedFilesSnapshot.filter { _, usage in
            usage.codexInventoryOnly == true && usage.sessionId == nil
        }.sorted(by: { $0.key < $1.key })
        for (path, usage) in deferredNoMetadataEntries {
            try checkCancellation?()
            let url = URL(fileURLWithPath: path)
            let metadata = Self.codexFileMetadata(fileURL: url)
            guard metadata.fileId != nil else { continue }
            guard let parsedMetadata = try Self.parseCodexSessionMetadata(
                fileURL: url,
                checkCancellation: checkCancellation
            ), let sessionId = parsedMetadata.sessionId, !sessionId.isEmpty else {
                continue
            }
            copiesByPath[path] = CodexDuplicateCurrentCopy(
                path: path,
                url: url,
                cached: usage,
                metadata: metadata,
                currentSessionId: sessionId,
                currentForkedFromId: parsedMetadata.forkedFromId,
                changed: true
            )
            repairedNoMetadataSessionIds.insert(sessionId)
        }

        let currentGroups = Dictionary(grouping: copiesByPath.values, by: { $0.currentSessionId })
        var affectedSessionIds = Set(
            originalGroups.compactMap { sessionId, entries in entries.count > 1 ? sessionId : nil }
        )
        affectedSessionIds.formUnion(
            currentGroups.compactMap { sessionId, entries in entries.count > 1 ? sessionId : nil }
        )
        affectedSessionIds.formUnion(repairedNoMetadataSessionIds)

        // Session-ID rewrites connect the cached identity and the identity now
        // on disk. Expand from every duplicate so all related groups are planned
        // together, including an external owner that moves again in this scan.
        var adjacentSessionIds: [String: Set<String>] = [:]
        for copy in copiesByPath.values {
            guard let originalSessionId = copy.cached.sessionId,
                  originalSessionId != copy.currentSessionId
            else { continue }
            adjacentSessionIds[originalSessionId, default: []].insert(copy.currentSessionId)
            adjacentSessionIds[copy.currentSessionId, default: []].insert(originalSessionId)
        }
        var pendingSessionIds = Array(affectedSessionIds)
        while let sessionId = pendingSessionIds.popLast() {
            for adjacent in adjacentSessionIds[sessionId] ?? []
                where affectedSessionIds.insert(adjacent).inserted
            {
                pendingSessionIds.append(adjacent)
            }
        }

        if !affectedSessionIds.isEmpty {
            for entry in originalEntries where affectedSessionIds.contains(entry.sessionId) {
                if let error = snapshotErrorsByPath[entry.path] { throw error }
                guard !missingMetadataPaths.contains(entry.path), copiesByPath[entry.path] != nil else {
                    throw Self.codexMissingSessionMetadataError(
                        previousSessionId: entry.sessionId,
                        path: entry.path
                    )
                }
            }

            var originalOwnerBySessionId: [String: (path: String, usage: CostUsageFileUsage)] = [:]
            for sessionId in affectedSessionIds.sorted() {
                let entries = originalGroups[sessionId] ?? []
                let owners = entries.filter { $0.usage.codexInventoryOnly != true }
                guard owners.count <= 1 else {
                    throw Self.codexAmbiguousDuplicateSessionError(
                        sessionId: sessionId,
                        path: entries.map(\.path).sorted().first ?? ""
                    )
                }
                if entries.count > 1, owners.isEmpty {
                    throw Self.codexAmbiguousDuplicateSessionError(
                        sessionId: sessionId,
                        path: entries.map(\.path).sorted().first ?? ""
                    )
                }
                if let owner = owners.first {
                    originalOwnerBySessionId[sessionId] = (owner.path, owner.usage)
                }
            }

            let affectedCopies = copiesByPath.values.filter { copy in
                copy.cached.sessionId.map(affectedSessionIds.contains) == true
                    || affectedSessionIds.contains(copy.currentSessionId)
            }
            let affectedCurrentGroups = Dictionary(
                grouping: affectedCopies,
                by: { $0.currentSessionId }
            )
            var ownerPathByCurrentSessionId: [String: String] = [:]

            for currentSessionId in affectedCurrentGroups.keys.sorted() {
                try checkCancellation?()
                guard let candidates = affectedCurrentGroups[currentSessionId] else { continue }
                if !candidates.contains(where: \.changed) {
                    let cachedOwners = candidates.filter {
                        $0.cached.codexInventoryOnly != true
                            && $0.cached.sessionId == currentSessionId
                    }
                    if cachedOwners.count == 1 {
                        ownerPathByCurrentSessionId[currentSessionId] = cachedOwners[0].path
                        continue
                    }

                    // The former owner can move to another session while an
                    // unchanged, previously proven sentinel remains behind. Its
                    // full committed-prefix proof below makes promotion safe.
                    guard cachedOwners.isEmpty,
                          let originalOwner = originalOwnerBySessionId[currentSessionId],
                          copiesByPath[originalOwner.path]?.currentSessionId != currentSessionId,
                          let trusted = try coveringCopy(
                              in: candidates,
                              preferExistingOwner: true
                          )
                    else {
                        throw Self.codexAmbiguousDuplicateSessionError(
                            sessionId: currentSessionId,
                            path: candidates.map(\.path).sorted().first ?? ""
                        )
                    }
                    ownerPathByCurrentSessionId[currentSessionId] = trusted.path
                    continue
                }
                if let covering = try coveringCopy(in: candidates, preferExistingOwner: true) {
                    ownerPathByCurrentSessionId[currentSessionId] = covering.path
                    continue
                }

                // A destructively rewritten former owner is less trustworthy
                // than another copy that still covers its committed frontier.
                // Select the longest mutually consistent trusted chain, even if
                // that chain contains a valid append from this same refresh.
                guard let originalOwner = originalOwnerBySessionId[currentSessionId],
                      candidates.contains(where: {
                          $0.path == originalOwner.path && $0.changed
                      })
                else {
                    throw Self.codexAmbiguousDuplicateSessionError(
                        sessionId: currentSessionId,
                        path: candidates.map(\.path).sorted().first ?? ""
                    )
                }
                var frontierCandidates: [CodexDuplicateCurrentCopy] = []
                for candidate in candidates {
                    if try Self.codexFileMatchesCommittedFrontier(
                        fileURL: candidate.url,
                        cached: originalOwner.usage,
                        checkCancellation: checkCancellation
                    ) {
                        frontierCandidates.append(candidate)
                    }
                }
                guard let trusted = try coveringCopy(
                    in: frontierCandidates,
                    preferExistingOwner: true
                ) else {
                    throw Self.codexAmbiguousDuplicateSessionError(
                        sessionId: currentSessionId,
                        path: candidates.map(\.path).sorted().first ?? ""
                    )
                }
                ownerPathByCurrentSessionId[currentSessionId] = trusted.path
                for candidate in candidates where candidate.path != trusted.path {
                    let relationship = try Self.codexFilePrefixRelationship(
                        lhsURL: trusted.url,
                        rhsURL: candidate.url,
                        checkCancellation: checkCancellation
                    )
                    if relationship != .identical && relationship != .rhsIsPrefix {
                        quarantinedPaths.insert(candidate.path)
                    }
                }
            }

            // Validate every old aggregate frontier before mutating any role or
            // total. This is the transaction boundary for the global plan.
            var transferredUsageByReplacementPath: [String: CostUsageFileUsage] = [:]
            var transferredOriginalOwnerPaths = Set<String>()
            for originalSessionId in originalOwnerBySessionId.keys.sorted() {
                guard let originalOwner = originalOwnerBySessionId[originalSessionId] else { continue }
                guard let replacementPath = ownerPathByCurrentSessionId[originalSessionId],
                      let replacement = copiesByPath[replacementPath]
                else {
                    throw Self.codexAmbiguousDuplicateSessionError(
                        sessionId: originalSessionId,
                        path: originalOwner.path
                    )
                }
                let keepsOriginalOwner = replacementPath == originalOwner.path
                    && replacement.currentSessionId == originalSessionId
                if !keepsOriginalOwner {
                    guard try Self.codexFileMatchesCommittedFrontier(
                        fileURL: replacement.url,
                        cached: originalOwner.usage,
                        checkCancellation: checkCancellation
                    ) else {
                        throw Self.codexAmbiguousDuplicateSessionError(
                            sessionId: originalSessionId,
                            path: replacementPath
                        )
                    }
                    var transferred = originalOwner.usage
                    transferred.sessionId = originalSessionId
                    transferred.forkedFromId = replacement.currentForkedFromId
                    transferred.sourceGeneration = replacement.metadata.fileId
                        ?? replacement.url.standardizedFileURL.resolvingSymlinksInPath().path
                    transferred.sourceStatFingerprint = replacement.metadata.statFingerprint
                    transferred.sourceChangeTimeNanoseconds = replacement.metadata.changeTimeNanoseconds
                    transferred.codexInventoryOnly = false
                    transferred.codexDuplicateQuarantined = nil
                    transferredUsageByReplacementPath[replacementPath] = transferred
                    transferredOriginalOwnerPaths.insert(originalOwner.path)
                }
            }

            for copy in affectedCopies.sorted(by: { $0.path < $1.path }) {
                let isOwner = ownerPathByCurrentSessionId[copy.currentSessionId] == copy.path
                let keptExistingOwner = isOwner
                    && copy.cached.codexInventoryOnly != true
                    && copy.cached.sessionId == copy.currentSessionId
                let keptStableSentinel = !isOwner
                    && !copy.changed
                    && copy.cached.codexInventoryOnly == true
                    && copy.cached.sessionId == copy.currentSessionId

                if isOwner, let transferred = transferredUsageByReplacementPath[copy.path] {
                    // The replacement proved the exact committed prefix, so move
                    // the full retained ledger instead of rebuilding only the
                    // currently requested reporting window.
                    cache.files[copy.path] = transferred
                    pathsNeedingScan.append(copy.url)
                    continue
                }

                if keptExistingOwner {
                    if copy.changed { pathsNeedingScan.append(copy.url) }
                    continue
                }
                if keptStableSentinel { continue }

                if copy.cached.codexInventoryOnly != true,
                   !transferredOriginalOwnerPaths.contains(copy.path) {
                    Self.applyFileDays(cache: &cache, fileDays: copy.cached.days, sign: -1)
                }
                cache.files[copy.path] = Self.makeFileUsage(
                    mtimeUnixMs: copy.metadata.mtimeUnixMs,
                    size: copy.metadata.size,
                    days: [:],
                    parsedBytes: isOwner ? 0 : copy.metadata.size,
                    sessionId: copy.currentSessionId,
                    forkedFromId: copy.currentForkedFromId,
                    sourceGeneration: copy.metadata.fileId
                        ?? copy.url.standardizedFileURL.resolvingSymlinksInPath().path,
                    sourceStatFingerprint: copy.metadata.statFingerprint,
                    sourceChangeTimeNanoseconds: copy.metadata.changeTimeNanoseconds,
                    codexInventoryOnly: !isOwner,
                    codexDuplicateQuarantined: quarantinedPaths.contains(copy.path) ? true : nil
                )
                if isOwner { pathsNeedingScan.append(copy.url) }
            }
        }

        let ownerEntries: [(path: String, sessionId: String)] = cache.files.compactMap { path, usage in
            guard usage.codexInventoryOnly != true,
                  let sessionId = usage.sessionId,
                  !sessionId.isEmpty
            else { return nil }
            return (path: path, sessionId: sessionId)
        }
        let duplicateOwners = Dictionary(grouping: ownerEntries, by: { $0.sessionId })
            .first { $0.value.count > 1 }
        if let duplicateOwners {
            throw Self.codexAmbiguousDuplicateSessionError(
                sessionId: duplicateOwners.key,
                path: duplicateOwners.value.map { $0.path }.sorted().first ?? ""
            )
        }

        var seenPaths = Set<String>()
        return CodexDuplicateReconciliation(
            scanURLs: pathsNeedingScan.filter { seenPaths.insert($0.path).inserted },
            quarantinedPaths: quarantinedPaths
        )
    }

    private static func listCodexRecentlyModifiedFiles(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String,
        modifiedSince: Date) throws -> [URL]
    {
        let lookbackSinceKey = self.dayKey(scanSinceKey, addingDays: -self.codexActiveSessionLookbackDays)
            ?? scanSinceKey
        let partitioned = try self.listCodexSessionFilesByDatePartition(
            root: root,
            scanSinceKey: lookbackSinceKey,
            scanUntilKey: scanUntilKey)
        let partitionedModified = try self.filterRecentlyModified(
            files: partitioned,
            modifiedSince: modifiedSince
        )

        let legacyRecursive = try self.listCodexRecentlyModifiedFilesRecursive(
            root: root,
            modifiedSince: modifiedSince
        )
        var seen = Set(partitionedModified.map(\.path))
        var out = partitionedModified
        for fileURL in legacyRecursive where !seen.contains(fileURL.path) {
            seen.insert(fileURL.path)
            out.append(fileURL)
        }
        return out
    }

    private static func filterRecentlyModified(files: [URL], modifiedSince: Date) throws -> [URL] {
        var output: [URL] = []
        for fileURL in files {
            do {
                let values = try fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]
                )
                guard values.isRegularFile == true,
                      let modifiedAt = values.contentModificationDate,
                      modifiedAt >= modifiedSince
                else {
                    continue
                }
                output.append(fileURL)
            } catch {
                if self.isMissingFileError(error) { continue }
                throw error
            }
        }
        return output
    }

    private static func isDatePartitionComponent(_ value: String, length: Int) -> Bool {
        value.count == length && value.allSatisfy(\.isNumber)
    }

    private static func dayKey(_ dayKey: String, addingDays days: Int) -> String? {
        guard let date = self.parseDayKey(dayKey) else { return nil }
        guard let shifted = Calendar.current.date(byAdding: .day, value: days, to: date) else { return nil }
        return CostUsageDayRange.dayKey(from: shifted)
    }

    private static func dayKeys(sinceKey: String, untilKey: String) -> [String] {
        guard let since = self.parseDayKey(sinceKey),
              self.parseDayKey(untilKey) != nil
        else { return sinceKey <= untilKey ? [sinceKey] : [] }

        var out: [String] = []
        var cursor = since
        let calendar = Calendar.current
        while CostUsageDayRange.dayKey(from: cursor) <= untilKey {
            out.append(CostUsageDayRange.dayKey(from: cursor))
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            if next <= cursor { break }
            cursor = next
        }
        return out
    }

    private static func listCodexRecentlyModifiedFilesRecursive(
        root: URL,
        modifiedSince: Date
    ) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                enumerationError = error
                return false
            })
        else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileReadUnknownError,
                userInfo: [NSFilePathErrorKey: root.path]
            )
        }

        var out: [URL] = []
        while let fileURL = enumerator.nextObject() as? URL {
            guard fileURL.pathExtension.lowercased() == "jsonl" else { continue }
            do {
                let values = try fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey]
                )
                guard values.isRegularFile == true,
                      let modifiedAt = values.contentModificationDate,
                      modifiedAt >= modifiedSince
                else {
                    continue
                }
                out.append(fileURL)
            } catch {
                if self.isMissingFileError(error) { continue }
                throw error
            }
        }
        if let enumerationError { throw enumerationError }
        return out
    }

    private static func isWithinCodexRoots(fileURL: URL, roots: [URL]) -> Bool {
        let filePath = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
        return roots.contains { root in
            let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
            if filePath == rootPath { return true }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            return filePath.hasPrefix(prefix)
        }
    }

    private static func listCodexSessionFilesByDatePartition(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String) throws -> [URL]
    {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        var out: [URL] = []
        var date = Self.parseDayKey(scanSinceKey) ?? Date()
        let untilDate = Self.parseDayKey(scanUntilKey) ?? date

        while date <= untilDate {
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
            let y = String(format: "%04d", comps.year ?? 1970)
            let m = String(format: "%02d", comps.month ?? 1)
            let d = String(format: "%02d", comps.day ?? 1)

            let dayDir = root.appendingPathComponent(y, isDirectory: true)
                .appendingPathComponent(m, isDirectory: true)
                .appendingPathComponent(d, isDirectory: true)

            do {
                guard FileManager.default.fileExists(atPath: dayDir.path) else {
                    date = Calendar.current.date(byAdding: .day, value: 1, to: date)
                        ?? untilDate.addingTimeInterval(1)
                    continue
                }
                let items = try FileManager.default.contentsOfDirectory(
                    at: dayDir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
                for item in items where item.pathExtension.lowercased() == "jsonl" {
                    out.append(item)
                }
            } catch {
                if !self.isMissingFileError(error) { throw error }
            }

            date = Calendar.current.date(byAdding: .day, value: 1, to: date) ?? untilDate.addingTimeInterval(1)
        }

        return out
    }

    private static func listCodexSessionFilesFlat(
        root: URL,
        scanSinceKey: String,
        scanUntilKey: String
    ) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        } catch {
            if self.isMissingFileError(error) { return [] }
            throw error
        }

        var out: [URL] = []
        for item in items where item.pathExtension.lowercased() == "jsonl" {
            if let dayKey = Self.dayKeyFromFilename(item.lastPathComponent) {
                if !CostUsageDayRange.isInRange(dayKey: dayKey, since: scanSinceKey, until: scanUntilKey) {
                    continue
                }
            }
            out.append(item)
        }
        return out
    }

    private static func listCodexLegacySessionFilesRecursive(root: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let rootPath = root.standardizedFileURL.path
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                enumerationError = error
                return false
            })
        else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileReadUnknownError,
                userInfo: [NSFilePathErrorKey: root.path]
            )
        }

        var out: [URL] = []
        while let item = enumerator.nextObject() as? URL {
            if Self.isCodexDatePartitionAncestor(item, rootPath: rootPath) {
                enumerator.skipDescendants()
                continue
            }
            guard item.pathExtension.lowercased() == "jsonl" else { continue }
            out.append(item)
        }
        if let enumerationError { throw enumerationError }
        return out
    }

    private static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain
            && nsError.code == NSFileNoSuchFileError
    }

    private static func isCodexDatePartitionAncestor(_ url: URL, rootPath: String) -> Bool {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return false }
        let relative = String(path.dropFirst(rootPath.count + 1))
        let parts = relative.split(separator: "/")
        guard parts.count == 1 else { return false }
        return Self.isDatePartitionComponent(String(parts[0]), length: 4)
    }

    private static let codexFilenameDateRegex = try? NSRegularExpression(pattern: "(\\d{4}-\\d{2}-\\d{2})")

    private static func dayKeyFromFilename(_ filename: String) -> String? {
        guard let regex = self.codexFilenameDateRegex else { return nil }
        let range = NSRange(filename.startIndex..<filename.endIndex, in: filename)
        guard let match = regex.firstMatch(in: filename, range: range) else { return nil }
        guard let matchRange = Range(match.range(at: 1), in: filename) else { return nil }
        return String(filename[matchRange])
    }

    private struct CodexSessionMetadata {
        let sessionId: String?
        let forkedFromId: String?
        let forkTimestamp: String?
    }

    // Keep missing fields distinct from a genuine reset to zero until the previous
    // cumulative counts and the per-turn delta are available.
    private struct CodexLoggedCounts {
        let input: Int?
        let cached: Int?
        let output: Int?
        let total: Int?

        /// A missing counter means there is no known value to carry forward.
        /// Preserve a total-only checkpoint instead of fabricating a zero
        /// output or input that would be charged on a later day.
        var checkpointAfterGap: CostUsageCodexTotals? {
            if let input, let output {
                if cached != nil { return resolved() }
                return .totalOnly(input + output)
            }
            if let total, total >= (input ?? 0) + (output ?? 0) { return .totalOnly(total) }
            return nil
        }

        func resolved(
            baseline: CostUsageCodexTotals? = nil,
            last: CostUsageCodexTotals? = nil,
            inherited: CostUsageCodexTotals? = nil
        ) -> CostUsageCodexTotals? {
            if input == nil, output == nil {
                if let total { return .totalOnly(total) }
                if cached == nil { return nil }
            }
            func carried(_ field: KeyPath<CostUsageCodexTotals, Int>) -> Int {
                let previous = baseline?[keyPath: field] ?? 0
                let inheritedCount = inherited?[keyPath: field] ?? 0
                return previous + inheritedCount + (last?[keyPath: field] ?? 0)
            }
            return CostUsageCodexTotals(input: input ?? carried(\.input), cached: cached ?? carried(\.cached),
                                        output: output ?? carried(\.output))
        }

        func cumulative(
            baseline: CostUsageCodexTotals?,
            inherited: CostUsageCodexTotals? = nil,
            last: inout CostUsageCodexTotals?,
            gaps: inout CodexCounterGaps
        ) -> CostUsageCodexTotals? {
            guard let counts = resolved(baseline: baseline, last: last, inherited: inherited) else { return nil }
            guard counts.unclassified == nil else {
                gaps = .init()
                return counts
            }
            guard let baseline, baseline.unclassified == nil else {
                gaps = .init(input: input == nil, cached: cached == nil, output: output == nil)
                return counts
            }
            if counts.input < baseline.input || counts.cached < baseline.cached { gaps.deferredCached = 0 }
            // A recovered cumulative field can include several turns. The latest turn
            // alone would drop the missing growth and misattribute it to a fork.
            func reconcile(_ value: Int?, _ key: WritableKeyPath<CostUsageCodexTotals, Int>, gap: inout Bool) {
                defer { gap = value == nil }
                guard gap, let value, let turn = last, turn.unclassified == nil else { return }
                let growth = value - baseline[keyPath: key] - (inherited?[keyPath: key] ?? 0)
                if growth > turn[keyPath: key] { last?[keyPath: key] = growth }
            }
            reconcile(input, \.input, gap: &gaps.input)
            reconcile(cached, \.cached, gap: &gaps.cached)
            reconcile(output, \.output, gap: &gaps.output)
            return counts
        }
    }

    private struct CodexTokenCountRecord {
        let timestamp: String
        let model: String?
        let turnID: String?
        let last: CodexLoggedCounts?
        let total: CodexLoggedCounts?
        let serviceTier: CodexServiceTier?
    }

    private enum CodexFastLine {
        case sessionMeta(CodexSessionMetadata)
        case turnContext(model: String?, turnID: String?, tier: CodexServiceTier?)
        case taskStarted(turnID: String?)
        case tokenCount(CodexTokenCountRecord)
    }

    private static let codexJSONFieldCachedInputTokens = Array("cached_input_tokens".utf8)
    private static let codexJSONFieldCacheReadInputTokens = Array("cache_read_input_tokens".utf8)
    private static let codexJSONFieldForkedFromId = Array("forked_from_id".utf8)
    private static let codexJSONFieldForkedFromIdCamel = Array("forkedFromId".utf8)
    private static let codexJSONFieldId = Array("id".utf8)
    private static let codexJSONFieldInfo = Array("info".utf8)
    private static let codexJSONFieldInputTokens = Array("input_tokens".utf8)
    private static let codexJSONFieldLastTokenUsage = Array("last_token_usage".utf8)
    private static let codexJSONFieldModel = Array("model".utf8)
    private static let codexJSONFieldModelName = Array("model_name".utf8)
    private static let codexJSONFieldOutputTokens = Array("output_tokens".utf8)
    private static let codexJSONFieldParentSessionId = Array("parent_session_id".utf8)
    private static let codexJSONFieldParentSessionIdCamel = Array("parentSessionId".utf8)
    private static let codexJSONFieldPayload = Array("payload".utf8)
    private static let codexJSONFieldSessionId = Array("session_id".utf8)
    private static let codexJSONFieldSessionIdCamel = Array("sessionId".utf8)
    private static let codexJSONFieldTimestamp = Array("timestamp".utf8)
    private static let codexJSONFieldTotalTokens = Array("total_tokens".utf8)
    private static let codexJSONFieldTotalTokenUsage = Array("total_token_usage".utf8)
    private static let codexJSONFieldTurnId = Array("turn_id".utf8)
    private static let codexJSONFieldTurnIdCamel = Array("turnId".utf8)
    private static let codexJSONFieldType = Array("type".utf8)

    private static func codexForkParentId(from payload: [String: Any]?) -> String? {
        guard let payload else { return nil }
        for key in ["forked_from_id", "forkedFromId", "parent_session_id", "parentSessionId"] {
            guard let value = payload[key] as? String else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func codexForkParentId(
        from bytes: UnsafeBufferPointer<UInt8>,
        in payloadRange: Range<Int>) -> String?
    {
        for key in [
            self.codexJSONFieldForkedFromId,
            self.codexJSONFieldForkedFromIdCamel,
            self.codexJSONFieldParentSessionId,
            self.codexJSONFieldParentSessionIdCamel,
        ] {
            guard let value = extractJSONByteStringField(key, from: bytes, in: payloadRange, atDepth: 1)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            else { continue }
            return value
        }
        return nil
    }

    private static func codexTurnID(from bytes: UnsafeBufferPointer<UInt8>, in payloadRange: Range<Int>) -> String? {
        for key in [self.codexJSONFieldTurnId, self.codexJSONFieldTurnIdCamel, self.codexJSONFieldId] {
            if let value = extractJSONByteStringField(key, from: bytes, in: payloadRange, atDepth: 1), !value.isEmpty {
                return value
            }
        }
        if let infoRange = extractJSONByteObjectField(codexJSONFieldInfo, from: bytes, in: payloadRange, atDepth: 1) {
            for key in [self.codexJSONFieldTurnId, self.codexJSONFieldTurnIdCamel, self.codexJSONFieldId] {
                if let value = extractJSONByteStringField(key, from: bytes, in: infoRange, atDepth: 1), !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func codexSessionId(
        from bytes: UnsafeBufferPointer<UInt8>,
        in rootRange: Range<Int>,
        payloadRange: Range<Int>?) -> String?
    {
        if let payloadRange {
            // Codex child rollouts share the root's session_id but have their
            // own id. Prefer that per-rollout identity before legacy aliases.
            for key in [self.codexJSONFieldId, self.codexJSONFieldSessionId, self.codexJSONFieldSessionIdCamel] {
                if let value = extractJSONByteStringField(key, from: bytes, in: payloadRange, atDepth: 1)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty
                {
                    return value
                }
            }
        }
        for key in [Self.codexJSONFieldId, Self.codexJSONFieldSessionId, Self.codexJSONFieldSessionIdCamel] {
            if let value = Self.extractJSONByteStringField(key, from: bytes, in: rootRange, atDepth: 1)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty
            {
                return value
            }
        }
        return nil
    }

    private static func codexTotals(
        from bytes: UnsafeBufferPointer<UInt8>,
        in objectRange: Range<Int>?) -> CodexLoggedCounts?
    {
        guard let objectRange else { return nil }
        func field(_ key: [UInt8]) -> Int? {
            Self.extractJSONByteIntField(key, from: bytes, in: objectRange, atDepth: 1)
        }
        let input = field(codexJSONFieldInputTokens)
        let output = field(codexJSONFieldOutputTokens)
        let cached = field(codexJSONFieldCachedInputTokens) ?? field(codexJSONFieldCacheReadInputTokens)
        return CodexLoggedCounts(input: input, cached: cached, output: output,
                                 total: input == nil || output == nil ? field(codexJSONFieldTotalTokens) : nil)
    }

    private static func codexTotals(from usage: [String: Any]) -> CodexLoggedCounts {
        func field(_ key: String) -> Int? { AgentTokenUsage.validatedCount(usage[key] as? NSNumber) }
        return CodexLoggedCounts(input: field("input_tokens"),
                                 cached: field("cached_input_tokens") ?? field("cache_read_input_tokens"),
                                 output: field("output_tokens"), total: field("total_tokens"))
    }

    private static func codexTimestamp(in lineData: Data) -> Date? {
        let timestamp: Date? = lineData.withUnsafeBytes { rawBytes in
            let bytes = rawBytes.bindMemory(to: UInt8.self)
            guard !bytes.isEmpty,
                  let timestamp = Self.extractJSONByteStringField(
                      Self.codexJSONFieldTimestamp,
                      from: bytes,
                      in: 0..<bytes.count,
                      atDepth: 1
                  )
            else {
                return nil
            }
            return Self.dateFromTimestamp(timestamp)
        }
        if let timestamp { return timestamp }
        guard lineData.containsAscii(#"\u"#),
              let object = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
              let raw = object["timestamp"] as? String else { return nil }
        return Self.dateFromTimestamp(raw)
    }

    private static func parseCodexFastLine(_ bytes: Data) -> CodexFastLine? {
        // Keys and discriminator values may contain valid JSON escapes.
        // The caller's full decoder handles those without dropping counters.
        guard !bytes.containsAscii(#"\u"#) else { return nil }
        return bytes.withUnsafeBytes { rawBytes in
            let rawBuffer = rawBytes.bindMemory(to: UInt8.self)
            guard !rawBuffer.isEmpty else { return nil }
            let objectRange = 0..<rawBuffer.count
            guard let type = Self.extractJSONByteStringField(
                Self.codexJSONFieldType,
                from: rawBuffer,
                in: objectRange,
                atDepth: 1)
            else { return nil }

            switch type {
            case "session_meta":
                let payloadRange = Self.extractJSONByteObjectField(
                    Self.codexJSONFieldPayload,
                    from: rawBuffer,
                    in: objectRange,
                    atDepth: 1)
                return .sessionMeta(CodexSessionMetadata(
                    sessionId: Self.codexSessionId(from: rawBuffer, in: objectRange, payloadRange: payloadRange),
                    forkedFromId: payloadRange.flatMap { Self.codexForkParentId(from: rawBuffer, in: $0) },
                    forkTimestamp: payloadRange.flatMap {
                        Self.extractJSONByteStringField(
                            Self.codexJSONFieldTimestamp,
                            from: rawBuffer,
                            in: $0,
                            atDepth: 1)
                    } ?? Self.extractJSONByteStringField(
                        Self.codexJSONFieldTimestamp,
                        from: rawBuffer,
                        in: objectRange,
                        atDepth: 1)))

            case "turn_context":
                guard let payloadRange = Self.extractJSONByteObjectField(
                    Self.codexJSONFieldPayload,
                    from: rawBuffer,
                    in: objectRange,
                    atDepth: 1)
                else { return nil }
                let infoRange = Self.extractJSONByteObjectField(
                    Self.codexJSONFieldInfo, from: rawBuffer, in: payloadRange, atDepth: 1)
                let model = Self.extractJSONByteStringField(
                    Self.codexJSONFieldModel,
                    from: rawBuffer,
                    in: payloadRange,
                    atDepth: 1)
                    ?? Self.extractJSONByteStringField(
                        Self.codexJSONFieldModelName,
                        from: rawBuffer,
                        in: payloadRange,
                        atDepth: 1)
                    ?? infoRange.flatMap {
                        Self.extractJSONByteStringField(
                            Self.codexJSONFieldModel,
                            from: rawBuffer,
                            in: $0,
                            atDepth: 1)
                            ?? Self.extractJSONByteStringField(
                                Self.codexJSONFieldModelName,
                                from: rawBuffer,
                                in: $0,
                                atDepth: 1)
                    }
                let turnID = Self.extractJSONByteStringField(
                    Self.codexJSONFieldTurnId, from: rawBuffer, in: payloadRange, atDepth: 1)
                    ?? Self.extractJSONByteStringField(
                        Self.codexJSONFieldTurnIdCamel, from: rawBuffer, in: payloadRange, atDepth: 1)
                let tier = Self.codexServiceTier(from: rawBuffer, in: payloadRange)
                    ?? infoRange.flatMap { Self.codexServiceTier(from: rawBuffer, in: $0) }
                return .turnContext(model: model, turnID: turnID, tier: tier)

            case "event_msg":
                guard let payloadRange = Self.extractJSONByteObjectField(
                    Self.codexJSONFieldPayload,
                    from: rawBuffer,
                    in: objectRange,
                    atDepth: 1),
                    let payloadType = Self.extractJSONByteStringField(
                        Self.codexJSONFieldType,
                        from: rawBuffer,
                        in: payloadRange,
                        atDepth: 1)
                else { return nil }

                if payloadType == "task_started" {
                    return .taskStarted(turnID: Self.codexTurnID(from: rawBuffer, in: payloadRange))
                }

                guard payloadType == "token_count",
                      let timestamp = Self.extractJSONByteStringField(
                          Self.codexJSONFieldTimestamp,
                          from: rawBuffer,
                          in: objectRange,
                          atDepth: 1),
                      let infoRange = Self.extractJSONByteObjectField(
                          Self.codexJSONFieldInfo,
                          from: rawBuffer,
                          in: payloadRange,
                          atDepth: 1)
                else { return nil }

                let model = Self.extractJSONByteStringField(
                    Self.codexJSONFieldModel,
                    from: rawBuffer,
                    in: infoRange,
                    atDepth: 1)
                    ?? Self.extractJSONByteStringField(
                        Self.codexJSONFieldModelName,
                        from: rawBuffer,
                        in: infoRange,
                        atDepth: 1)
                    ?? Self.extractJSONByteStringField(
                        Self.codexJSONFieldModel,
                        from: rawBuffer,
                        in: payloadRange,
                        atDepth: 1)
                    ?? Self.extractJSONByteStringField(
                        Self.codexJSONFieldModel,
                        from: rawBuffer,
                        in: objectRange,
                        atDepth: 1)
                let total = Self.codexTotals(
                    from: rawBuffer,
                    in: Self.extractJSONByteObjectField(
                        Self.codexJSONFieldTotalTokenUsage,
                        from: rawBuffer,
                        in: infoRange,
                        atDepth: 1))
                let last = Self.codexTotals(
                    from: rawBuffer,
                    in: Self.extractJSONByteObjectField(
                        Self.codexJSONFieldLastTokenUsage,
                        from: rawBuffer,
                        in: infoRange,
                        atDepth: 1))
                return .tokenCount(CodexTokenCountRecord(
                    timestamp: timestamp,
                    model: model,
                    turnID: Self.codexTurnID(from: rawBuffer, in: payloadRange),
                    last: last,
                    total: total,
                    serviceTier: Self.codexServiceTier(from: rawBuffer, in: infoRange)
                        ?? Self.codexServiceTier(from: rawBuffer, in: payloadRange)))

            default:
                return nil
            }
        }
    }

    private static func parseCodexSessionIdentifier(
        fileURL: URL,
        checkCancellation: CancellationCheck? = nil) throws -> String?
    {
        try self.parseCodexSessionMetadata(fileURL: fileURL, checkCancellation: checkCancellation)?.sessionId
    }

    private static func parseCodexSessionMetadata(
        fileURL: URL,
        checkCancellation: CancellationCheck? = nil) throws -> CodexSessionMetadata?
    {
        func parseSessionMetadata(from lineData: Data) -> CodexSessionMetadata? {
            guard !lineData.isEmpty else { return nil }
            if case let .sessionMeta(metadata) = Self.parseCodexFastLine(lineData) {
                return metadata
            }
            return autoreleasepool {
                guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any]
                else { return nil }
                guard obj["type"] as? String == "session_meta" else { return nil }
                let payload = obj["payload"] as? [String: Any]
                return CodexSessionMetadata(
                    sessionId: Self.codexSessionId(from: obj, payload: payload),
                    forkedFromId: Self.codexForkParentId(from: payload),
                    forkTimestamp: payload?["timestamp"] as? String
                        ?? obj["timestamp"] as? String)
            }
        }

        var metadata: CodexSessionMetadata?
        var oversizedIdentity = false
        try CostUsageJsonl.scan(
            fileURL: fileURL, maxLineBytes: Self.codexMaxLineBytes, prefixBytes: Self.codexMaxLineBytes,
            checkCancellation: checkCancellation,
            stopBeforeOversizedObject: { object in
                oversizedIdentity = object.type == "session_meta" || object.type == nil
                return oversizedIdentity
            },
            stopBeforeLine: { line in
                guard !line.wasTruncated else { return false }
                metadata = parseSessionMetadata(from: line.bytes)
                return metadata != nil
            },
            onLine: { _ in })
        if oversizedIdentity { throw CocoaError(.fileReadTooLarge) }
        return metadata
    }

    private static func mayAffectCodexUsage(_ object: CostUsageJsonl.OversizedObject) -> Bool {
        switch object.type {
        case nil, "session_meta", "token_count": return true
        case "event_msg": return object.payloadType == nil || object.payloadType == "token_count"
        default: return false
        }
    }

    private static func parseCodexTokenSnapshots(
        fileURL: URL,
        checkCancellation: CancellationCheck? = nil) throws -> (
        sessionId: String?,
        snapshots: [CodexTimestampedTotals])
    {
        var sessionId: String?
        var previousTotals: CostUsageCodexTotals?
        var rawTotalsBaseline: CostUsageCodexTotals?
        var gaps = CodexCounterGaps()
        var sawDivergentTotals = false
        var snapshots: [CodexTimestampedTotals] = []
        var warnedAboutUnparsedTimestamp = false

        func parsedSnapshotDate(timestamp: String) -> Date? {
            let date = Self.dateFromTimestamp(timestamp)
            if date == nil, !warnedAboutUnparsedTimestamp {
                warnedAboutUnparsedTimestamp = true
                self.log.warning(
                    "Codex cost usage could not parse parent token snapshot timestamp; "
                        + "falling back to lexical comparison",
                    metadata: ["path": fileURL.path, "timestamp": timestamp])
            }
            return date
        }

        func appendSnapshot(timestamp: String, last: CodexLoggedCounts?, total: CodexLoggedCounts?) {
            var last = last?.resolved()
            let total = total?.cumulative(baseline: rawTotalsBaseline, last: &last, gaps: &gaps)
            if let last {
                let rawDelta = last
                let base = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                var countedDelta = rawDelta

                if let total {
                    let rawTotals = total
                    let totalDelta = Self.codexTotalDelta(from: rawTotalsBaseline, to: rawTotals)
                    if Self.codexShouldPreferTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        currentTotal: rawTotals,
                        totalDelta: totalDelta,
                        lastDelta: rawDelta,
                        sawDivergentTotals: sawDivergentTotals)
                    {
                        countedDelta = totalDelta
                    }
                    let next = Self.codexAddTotals(base, countedDelta)
                    previousTotals = next
                    rawTotalsBaseline = rawTotals
                    if !Self.codexTotalsEqual(rawTotals, next) {
                        sawDivergentTotals = true
                    }
                } else {
                    let next = Self.codexAddTotals(base, countedDelta)
                    previousTotals = next
                    rawTotalsBaseline = next
                }

                snapshots.append(CodexTimestampedTotals(
                    timestamp: timestamp,
                    date: parsedSnapshotDate(timestamp: timestamp),
                    totals: previousTotals ?? base))
            } else if let total {
                let next = total
                let delta = sawDivergentTotals
                    ? Self.codexDivergentTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        countedBaseline: previousTotals,
                        current: next)
                    : Self.codexTotalDelta(from: rawTotalsBaseline, to: next)
                let base = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                let countedTotals = Self.codexAddTotals(base, delta)
                previousTotals = countedTotals
                rawTotalsBaseline = next
                if !Self.codexTotalsEqual(next, countedTotals) {
                    sawDivergentTotals = true
                }
                snapshots.append(CodexTimestampedTotals(
                    timestamp: timestamp,
                    date: parsedSnapshotDate(timestamp: timestamp),
                    totals: countedTotals))
            }
        }

        var oversizedUsage = false
        do {
            _ = try CostUsageJsonl.scan(
                fileURL: fileURL,
                maxLineBytes: Self.codexMaxLineBytes,
                prefixBytes: Self.codexMaxLineBytes,
                checkCancellation: checkCancellation,
                stopBeforeOversizedObject: { object in
                    oversizedUsage = Self.mayAffectCodexUsage(object)
                    return oversizedUsage
                },
                onLine: { line in
                    guard !line.bytes.isEmpty, !line.wasTruncated else { return }
                    if let fastLine = Self.parseCodexFastLine(line.bytes) {
                        switch fastLine {
                        case let .sessionMeta(metadata):
                            if sessionId == nil {
                                sessionId = metadata.sessionId
                            }
                        case let .tokenCount(record):
                            appendSnapshot(timestamp: record.timestamp, last: record.last, total: record.total)
                        case .turnContext, .taskStarted:
                            break
                        }
                        return
                    }

                    autoreleasepool {
                        guard let obj = (try? JSONSerialization.jsonObject(with: line.bytes)) as? [String: Any]
                        else { return }

                        if obj["type"] as? String == "session_meta" {
                            let payload = obj["payload"] as? [String: Any]
                            if sessionId == nil {
                                sessionId = Self.codexSessionId(from: obj, payload: payload)
                            }
                            return
                        }

                        guard obj["type"] as? String == "event_msg" else { return }
                        guard let payload = obj["payload"] as? [String: Any] else { return }
                        guard payload["type"] as? String == "token_count" else { return }
                        guard let info = payload["info"] as? [String: Any] else { return }
                        guard let timestamp = obj["timestamp"] as? String else { return }

                        let total = (info["total_token_usage"] as? [String: Any]).map { Self.codexTotals(from: $0) }
                        let last = (info["last_token_usage"] as? [String: Any]).map { Self.codexTotals(from: $0) }
                        appendSnapshot(timestamp: timestamp, last: last, total: total)
                    }
                })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            self.log.warning(
                "Codex cost usage failed while scanning parent token snapshots",
                metadata: ["path": fileURL.path, "error": error.localizedDescription])
            throw error
        }
        if oversizedUsage { throw CocoaError(.fileReadTooLarge) }
        return (sessionId, snapshots)
    }

    static func parseCodexFile(
        fileURL: URL,
        range: CostUsageDayRange,
        through: Date? = nil,
        startOffset: Int64 = 0,
        initialModel: String? = nil,
        initialTotals: CostUsageCodexTotals? = nil,
        initialRawTotalsBaseline: CostUsageCodexTotals? = nil,
        initialHasDivergentTotals: Bool = false,
        initialCodexTurnID: String? = nil,
        initialTierState: CodexTierState? = nil,
        initialSessionID: String? = nil,
        inheritedTotalsResolver: ((String, String) -> CodexForkBaseline)? = nil) -> CodexParseResult
    {
        let throwingResolver: ((String, String) throws -> CodexForkBaseline)? = inheritedTotalsResolver
            .map { resolver in
                { sessionId, timestamp in resolver(sessionId, timestamp) }
            }
        return (
            try? Self.parseCodexFileCancellable(
                fileURL: fileURL,
                range: range,
                through: through,
                startOffset: startOffset,
                initialModel: initialModel,
                initialTotals: initialTotals,
                initialRawTotalsBaseline: initialRawTotalsBaseline,
                initialHasDivergentTotals: initialHasDivergentTotals,
                initialCodexTurnID: initialCodexTurnID,
                initialTierState: initialTierState,
                initialSessionID: initialSessionID,
                inheritedTotalsResolver: throwingResolver,
                checkCancellation: nil)) ?? CodexParseResult(
            days: [:],
            parsedBytes: startOffset,
            lastModel: initialModel,
            lastTotals: initialTotals,
            lastCountedTotals: initialTotals,
            lastRawTotalsBaseline: initialRawTotalsBaseline,
            hasDivergentTotals: initialHasDivergentTotals,
            lastCodexTurnID: initialCodexTurnID,
            sessionId: nil,
            forkedFromId: nil,
            lastTokenEventEndOffset: nil,
            lastTokenEventFingerprint: nil,
            lastTokenEventTimestamp: nil,
            lastTokenEventTotalTokens: nil,
            tokenEventWatermarks: [],
            rows: [], codexTierState: initialTierState)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func parseCodexFileCancellable(
        fileURL: URL,
        range: CostUsageDayRange,
        through: Date? = nil,
        startOffset: Int64 = 0,
        initialModel: String? = nil,
        initialTotals: CostUsageCodexTotals? = nil,
        initialRawTotalsBaseline: CostUsageCodexTotals? = nil,
        initialHasDivergentTotals: Bool = false,
        initialCodexTurnID: String? = nil,
        initialTierState: CodexTierState? = nil,
        initialSessionID: String? = nil,
        inheritedTotalsResolver: ((String, String) throws -> CodexForkBaseline)? = nil,
        checkCancellation: CancellationCheck? = nil) throws -> CodexParseResult
    {
        var currentModel = initialModel
        var previousTotals = initialTotals
        var sessionId: String?
        var forkedFromId: String?
        var inheritedTotals: CostUsageCodexTotals?
        var remainingInheritedTotals: CostUsageCodexTotals?
        var forkBaselineResolved = false
        var hasUnresolvedForkBaseline = false
        var unresolvedForkTotalWatermark: CostUsageCodexTotals?
        var currentTurnID = initialCodexTurnID
        var tierState = initialTierState ?? CodexTierState()
        var rawTotalsBaseline = initialRawTotalsBaseline ?? initialTotals
        var gaps = rawTotalsBaseline?.gaps ?? CodexCounterGaps()
        var gapBeforeAppend = startOffset > 0 && gaps.cached
        var needsEarlierCacheRows = false
        var pendingCacheRows: [Int] = []
        var sawDivergentTotals = initialHasDivergentTotals
        var missingCounter = false
        var deferredError: Error?
        var lastTokenEventEndOffset: Int64?
        var lastTokenEventFingerprint: String?
        var lastTokenEventTimestamp: Date?
        var lastTokenEventTotalTokens: Int?
        var tokenEventWatermarks: [CostUsageTokenEventWatermark] = []

        var days: [String: [String: [Int]]] = [:]
        var rows: [CodexUsageRow] = []

        func add(dayKey: String, model: String, input: Int, cached: Int, output: Int, unclassified: Int?) {
            guard CostUsageDayRange.isInRange(dayKey: dayKey, since: range.scanSinceKey, until: range.scanUntilKey)
            else { return }
            let normModel = CostUsagePricing.normalizeCodexModel(model)

            var dayModels = days[dayKey] ?? [:]
            var packed = dayModels[normModel] ?? [0, 0, 0]
            packed[0] = (packed[safe: 0] ?? 0) + input
            packed[1] = (packed[safe: 1] ?? 0) + cached
            packed[2] = (packed[safe: 2] ?? 0) + output
            if let unclassified {
                if packed.count == 3 { packed.append(0) }
                packed[3] += unclassified
            }
            dayModels[normModel] = packed
            days[dayKey] = dayModels
        }

        func resolveForkBaseline(parentSessionId: String, forkedAt: String) throws {
            guard !forkBaselineResolved else { return }
            guard let inheritedTotalsResolver else { return }
            forkBaselineResolved = true
            switch try inheritedTotalsResolver(parentSessionId, forkedAt) {
            case let .resolved(totals):
                inheritedTotals = totals
                remainingInheritedTotals = totals
                hasUnresolvedForkBaseline = false
            case .unresolved:
                hasUnresolvedForkBaseline = true
            }
        }

        func handleSessionMetadata(_ metadata: CodexSessionMetadata) throws {
            if sessionId == nil {
                sessionId = metadata.sessionId
            }
            if forkedFromId == nil {
                forkedFromId = metadata.forkedFromId
            }
            if let forkedFromId {
                try resolveForkBaseline(parentSessionId: forkedFromId, forkedAt: metadata.forkTimestamp ?? "")
            }
        }

        // swiftlint:disable:next function_body_length
        func handleTokenCount(_ record: CodexTokenCountRecord, line: CostUsageJsonl.Line) throws {
            let eventTimestamp = Self.dateFromTimestamp(record.timestamp)
            let eventDayKey = Self.dayKeyFromTimestamp(record.timestamp)
                ?? Self.dayKeyFromParsedISO(record.timestamp)
            lastTokenEventEndOffset = line.endOffset
            lastTokenEventFingerprint = CodexTokenObservationCursor.fingerprint(for: line.bytes)
            lastTokenEventTimestamp = eventTimestamp
            var last = record.last?.resolved()
            let total = missingCounter ? record.total?.checkpointAfterGap : record.total?.cumulative(
                baseline: hasUnresolvedForkBaseline ? unresolvedForkTotalWatermark : rawTotalsBaseline,
                inherited: inheritedTotals, last: &last, gaps: &gaps)
            lastTokenEventTotalTokens = total?.tokenCount
            guard let dayKey = eventDayKey else { return }

            let model = tierState.resolvedModel(explicit: record.model, turnID: record.turnID,
                                                fallback: currentModel) ?? "unknown"

            var usageDelta = CostUsageCodexTotals(input: 0, cached: 0, output: 0)

            func adjustedLastDelta(_ rawDelta: CostUsageCodexTotals) -> CostUsageCodexTotals {
                guard let remaining = remainingInheritedTotals else { return rawDelta }
                let adjusted = Self.codexTotalDelta(from: remaining, to: rawDelta)
                let rest = Self.codexTotalDelta(from: rawDelta, to: remaining)
                remainingInheritedTotals = rest.tokenCount == 0 && rest.cached == 0 ? nil : rest
                return adjusted
            }

            let recovering = missingCounter
            let handledUnresolvedForkTotal = hasUnresolvedForkBaseline && total != nil
            if recovering {
                // A total after an unreadable event includes unknown usage.
                // It establishes a new baseline, never a billable delta.
                if let total {
                    rawTotalsBaseline = Self.codexTotalDelta(from: inheritedTotals, to: total)
                    previousTotals = rawTotalsBaseline
                    remainingInheritedTotals = nil
                    sawDivergentTotals = false
                    missingCounter = false
                }
                guard let last else { return }
                usageDelta = last
            } else if hasUnresolvedForkBaseline, let total {
                let currentRawTotals = total
                defer {
                    unresolvedForkTotalWatermark = currentRawTotals
                }
                guard let last else { return }

                let rawLastDelta = last
                let adjustedDelta = if let watermark = unresolvedForkTotalWatermark {
                    Self.codexMinTotals(
                        rawLastDelta,
                        Self.codexTotalDelta(from: watermark, to: currentRawTotals)
                    )
                } else {
                    // The parent file is unavailable, but last_token_usage is
                    // still the fork child's own completed turn. This is the
                    // same conservative baseline used by the live poll path.
                    rawLastDelta
                }
                usageDelta = adjustedDelta
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                previousTotals = Self.codexAddTotals(prev, adjustedDelta)
                rawTotalsBaseline = previousTotals
            }

            if !recovering, !handledUnresolvedForkTotal,
               let total,
               forkedFromId != nil,
               !hasUnresolvedForkBaseline
            {
                let rawTotals = total
                let currentTotals = Self.codexTotalDelta(from: inheritedTotals, to: rawTotals)
                let delta = sawDivergentTotals
                    ? Self.codexDivergentTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        countedBaseline: previousTotals,
                        current: currentTotals)
                    : Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                usageDelta = delta
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                previousTotals = Self.codexAddTotals(prev, delta)
                rawTotalsBaseline = currentTotals
                if !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals) {
                    sawDivergentTotals = true
                }
                remainingInheritedTotals = nil
            } else if !recovering, !handledUnresolvedForkTotal, let last {
                let rawDelta = last
                let hadRemainingInheritedTotals = remainingInheritedTotals != nil
                var adjustedDelta = adjustedLastDelta(rawDelta)
                usageDelta = adjustedDelta
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)

                if let total, !hasUnresolvedForkBaseline {
                    let rawTotals = total
                    let currentTotals = Self.codexTotalDelta(from: inheritedTotals, to: rawTotals)
                    let totalDelta = Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                    if !hadRemainingInheritedTotals,
                       Self.codexShouldPreferTotalDelta(
                           rawBaseline: rawTotalsBaseline,
                           currentTotal: currentTotals,
                           totalDelta: totalDelta,
                           lastDelta: rawDelta,
                           sawDivergentTotals: sawDivergentTotals)
                    {
                        adjustedDelta = totalDelta
                        usageDelta = adjustedDelta
                        remainingInheritedTotals = nil
                    }
                    let countedTotals = Self.codexAddTotals(prev, adjustedDelta)
                    previousTotals = countedTotals
                    rawTotalsBaseline = currentTotals
                    if !Self.codexTotalsEqual(currentTotals, countedTotals) {
                        sawDivergentTotals = true
                    }
                } else {
                    let countedTotals = Self.codexAddTotals(prev, adjustedDelta)
                    previousTotals = countedTotals
                    rawTotalsBaseline = countedTotals
                }
            } else if !recovering, !handledUnresolvedForkTotal, let total {
                let rawTotals = total

                let currentTotals = Self.codexTotalDelta(from: inheritedTotals, to: rawTotals)

                let delta = sawDivergentTotals
                    ? Self.codexDivergentTotalDelta(
                        rawBaseline: rawTotalsBaseline,
                        countedBaseline: previousTotals,
                        current: currentTotals)
                    : Self.codexTotalDelta(from: rawTotalsBaseline, to: currentTotals)
                usageDelta = delta
                let prev = previousTotals ?? .init(input: 0, cached: 0, output: 0)
                previousTotals = Self.codexAddTotals(prev, delta)
                rawTotalsBaseline = currentTotals
                if !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals) {
                    sawDivergentTotals = true
                }
                remainingInheritedTotals = nil
            } else if !recovering, !handledUnresolvedForkTotal {
                return
            }

            if CostUsageDayRange.isInRange(
                dayKey: dayKey,
                since: range.scanSinceKey,
                until: range.scanUntilKey
            ) {
                tokenEventWatermarks.append(CostUsageTokenEventWatermark(
                    endOffset: line.endOffset,
                    lineFingerprint: CodexTokenObservationCursor.fingerprint(for: line.bytes),
                    eventTimestamp: eventTimestamp,
                    totalTokens: lastTokenEventTotalTokens
                ))
            }
            // A recovered cache total can cover earlier turns. Keep each row's
            // cached count within its own input, and reprice the affected rows.
            if !gaps.cached && (gapBeforeAppend || !pendingCacheRows.isEmpty) {
                let knownThisTurn = min(usageDelta.input, record.last?.cached ?? usageDelta.input)
                var backfill = max(0, usageDelta.cached - knownThisTurn)
                for index in pendingCacheRows.reversed() {
                    guard backfill > 0 else { break }
                    let row = rows[index]
                    let assigned = min(backfill, row.input - row.cached)
                    rows[index].cached += assigned
                    days[row.day]?[row.model]?[1] += assigned
                    usageDelta.cached -= assigned
                    backfill -= assigned
                }
                if gapBeforeAppend && backfill > 0 { needsEarlierCacheRows = true }
                gapBeforeAppend = false
                pendingCacheRows.removeAll(keepingCapacity: true)
            }
            let cachedClamp = gaps.attributeCached(usageDelta)
            if usageDelta.tokenCount == 0 { return }
            let normModel = CostUsagePricing.normalizeCodexModel(model)
            add(
                dayKey: dayKey,
                model: normModel,
                input: usageDelta.input,
                cached: cachedClamp,
                output: usageDelta.output, unclassified: usageDelta.unclassified)
            if CostUsageDayRange.isInRange(
                dayKey: dayKey,
                since: range.scanSinceKey,
                until: range.scanUntilKey)
            {
                if gaps.cached && record.last?.cached == nil && usageDelta.input > cachedClamp {
                    pendingCacheRows.append(rows.count)
                }
                let serviceTier = record.serviceTier
                    ?? tierState.effective(for: record.turnID, active: currentTurnID)
                rows.append(CodexUsageRow(
                    day: dayKey,
                    model: normModel,
                    turnID: record.turnID ?? currentTurnID,
                    input: usageDelta.input,
                    cached: cachedClamp,
                    output: usageDelta.output, unclassified: usageDelta.unclassified,
                    serviceTier: serviceTier, requestTimestamp: serviceTier == .ultrafast ? eventTimestamp : nil))
            }
        }

        func handleFastLine(_ fastLine: CodexFastLine, line: CostUsageJsonl.Line) throws {
            switch fastLine {
            case let .sessionMeta(metadata):
                try handleSessionMetadata(metadata)
            case let .turnContext(model, turnID, tier):
                if let model { currentModel = model }
                tierState.recordModel(currentModel, turnID: turnID)
                tierState.resume(turnID: turnID, tier: tier, active: &currentTurnID)
            case let .taskStarted(turnID):
                currentTurnID = turnID
                tierState.recordModel(currentModel, turnID: turnID, starting: true)
                tierState.begin(turnID: turnID)
            case let .tokenCount(record):
                try handleTokenCount(record, line: line)
            }
        }

        // The discriminator and model can follow a long prompt. For longer
        // rows the streaming reader keeps only bounded routing fields.
        var oversizedUsage = false

        if startOffset == 0,
           let metadata = try Self.parseCodexSessionMetadata(
               fileURL: fileURL,
               checkCancellation: checkCancellation)
        {
            sessionId = metadata.sessionId
            forkedFromId = metadata.forkedFromId
            if let forkedFromId = metadata.forkedFromId,
               inheritedTotals == nil
            {
                let forkedAt = metadata.forkTimestamp ?? ""
                try resolveForkBaseline(parentSessionId: forkedFromId, forkedAt: forkedAt)
            }
        }

        var parsedBytes: Int64
        do {
            parsedBytes = try CostUsageJsonl.scan(
                fileURL: fileURL,
                offset: startOffset,
                maxLineBytes: Self.codexMaxLineBytes,
                prefixBytes: Self.codexMaxLineBytes,
                checkCancellation: checkCancellation,
                stopBeforeOversizedObject: { object in
                    if let through, let raw = object.timestamp, let date = Self.dateFromTimestamp(raw),
                       date > through { return true }
                    if Self.mayAffectCodexUsage(object) {
                        oversizedUsage = true
                        missingCounter = true
                        rawTotalsBaseline = nil
                        gapBeforeAppend = false
                        gaps = .init()
                        pendingCacheRows.removeAll()
                    } else if object.type == "turn_context" {
                        let payload = object.context
                        let context = CodexServiceTier.context(payload)
                        let turnID = Self.codexTurnID(from: payload)
                        if let model = context.model, !model.isEmpty { currentModel = model }
                        tierState.recordModel(currentModel, turnID: turnID)
                        tierState.resume(turnID: turnID, tier: context.tier, active: &currentTurnID)
                    } else if object.type == "thread_settings_applied"
                        || (object.type == "event_msg" && object.payloadType == "thread_settings_applied") {
                        tierState.applySettings(object.context, sessionID: sessionId ?? initialSessionID)
                    } else if object.type == "event_msg" && object.payloadType == "task_started" {
                        currentTurnID = Self.codexTurnID(from: object.context)
                        tierState.recordModel(currentModel, turnID: currentTurnID, starting: true)
                        tierState.begin(turnID: currentTurnID)
                    }
                    return false
                },
                stopBeforeLine: { line in
                    guard let through,
                          let timestamp = Self.codexTimestamp(in: line.bytes)
                    else {
                        return false
                    }
                    return timestamp > through
                },
                onLine: { line in
                    if deferredError != nil { return }
                    guard !line.bytes.isEmpty else { return }
                    guard !line.wasTruncated else { return }

                    // Filter by values, not the whitespace around a JSON key separator.
                    guard line.bytes.containsAscii(#""token_count""#)
                        || line.bytes.containsAscii(#""turn_context""#)
                        || line.bytes.containsAscii(#""session_meta""#)
                        || line.bytes.containsAscii(#""task_started""#)
                        || line.bytes.containsAscii(#""thread_settings_applied""#)
                        || line.bytes.containsAscii(#"\u"#)
                    else { return }

                    if let fastLine = Self.parseCodexFastLine(line.bytes) {
                        do {
                            try handleFastLine(fastLine, line: line)
                        } catch {
                            deferredError = error
                        }
                        return
                    }

                    autoreleasepool {
                        guard
                            let obj = (try? JSONSerialization.jsonObject(with: line.bytes)) as? [String: Any],
                            let type = obj["type"] as? String
                        else { return }

                        if type == "session_meta" {
                            let payload = obj["payload"] as? [String: Any]
                            if sessionId == nil {
                                sessionId = Self.codexSessionId(from: obj, payload: payload)
                            }
                            if forkedFromId == nil {
                                forkedFromId = Self.codexForkParentId(from: payload)
                            }
                            if let forkedFromId {
                                let forkedAt = payload?["timestamp"] as? String
                                    ?? obj["timestamp"] as? String
                                    ?? ""
                                do {
                                    try resolveForkBaseline(parentSessionId: forkedFromId, forkedAt: forkedAt)
                                } catch {
                                    deferredError = error
                                    return
                                }
                            }
                            return
                        }

                        if type == "turn_context" {
                            if let payload = obj["payload"] as? [String: Any] {
                                let context = CodexServiceTier.context(payload)
                                let turn = payload["turn_id"] as? String ?? payload["turnId"] as? String
                                if let model = context.model, !model.isEmpty { currentModel = model }
                                tierState.recordModel(currentModel, turnID: turn)
                                tierState.resume(turnID: turn, tier: context.tier, active: &currentTurnID)
                            }
                            return
                        }

                        guard let payload = obj["payload"] as? [String: Any] else { return }
                        if type == "thread_settings_applied" ||
                            (type == "event_msg" && payload["type"] as? String == "thread_settings_applied") {
                            tierState.applySettings(payload, sessionID: sessionId ?? initialSessionID)
                            return
                        }
                        guard type == "event_msg" else { return }
                        if (payload["type"] as? String) == "task_started" {
                            currentTurnID = Self.codexTurnID(from: payload)
                            tierState.recordModel(currentModel, turnID: currentTurnID, starting: true)
                            tierState.begin(turnID: currentTurnID)
                            return
                        }
                        guard (payload["type"] as? String) == "token_count",
                              let tsText = obj["timestamp"] as? String else { return }

                        let info = payload["info"] as? [String: Any]
                        let modelFromInfo = info?["model"] as? String
                            ?? info?["model_name"] as? String
                            ?? payload["model"] as? String
                            ?? obj["model"] as? String
                        let total = (info?["total_token_usage"] as? [String: Any]).map { Self.codexTotals(from: $0) }
                        let last = (info?["last_token_usage"] as? [String: Any]).map { Self.codexTotals(from: $0) }
                        let record = CodexTokenCountRecord(
                            timestamp: tsText, model: modelFromInfo, turnID: Self.codexTurnID(from: payload),
                            last: last, total: total, serviceTier: CodexServiceTier.request(payload))
                        do { try handleTokenCount(record, line: line) }
                        catch { deferredError = error }
                    }
                })
            if let deferredError {
                throw deferredError
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            self.log.warning(
                "Codex cost usage failed while scanning session file",
                metadata: ["path": fileURL.path, "error": error.localizedDescription])
            throw error
        }

        rawTotalsBaseline?.gaps = gaps.isEmpty ? nil : gaps
        return CodexParseResult(
            days: days,
            parsedBytes: parsedBytes,
            lastModel: currentModel,
            lastTotals: sawDivergentTotals && !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals)
                ? nil
                : previousTotals,
            lastCountedTotals: previousTotals,
            lastRawTotalsBaseline: rawTotalsBaseline,
            hasDivergentTotals: sawDivergentTotals && !Self.codexTotalsEqual(rawTotalsBaseline, previousTotals),
            lastCodexTurnID: currentTurnID,
            sessionId: sessionId,
            forkedFromId: forkedFromId,
            lastTokenEventEndOffset: lastTokenEventEndOffset,
            lastTokenEventFingerprint: lastTokenEventFingerprint,
            lastTokenEventTimestamp: lastTokenEventTimestamp,
            lastTokenEventTotalTokens: lastTokenEventTotalTokens,
            tokenEventWatermarks: tokenEventWatermarks,
            rows: rows, oversizedUsage: oversizedUsage, needsEarlierCacheRows: needsEarlierCacheRows,
            codexTierState: tierState.checkpoint)
    }

    private static func codexSessionId(from object: [String: Any], payload: [String: Any]?) -> String? {
        for container in [payload, object] {
            for key in ["id", "session_id", "sessionId"] {
                if let value = (container?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func codexTurnID(from payload: [String: Any]) -> String? {
        if let turnID = payload["turn_id"] as? String ?? payload["turnId"] as? String ?? payload["id"] as? String {
            return turnID
        }
        if let info = payload["info"] as? [String: Any] {
            return info["turn_id"] as? String ?? info["turnId"] as? String ?? info["id"] as? String
        }
        return nil
    }

    private static func scanCodexFile(
        fileURL: URL,
        context: CodexFileScanContext,
        cache: inout CostUsageCache,
        state: inout CodexScanState) throws
    {
        try context.checkCancellation?()
        let metadata = Self.codexFileMetadata(fileURL: fileURL)
        let cached = cache.files[metadata.path]
        if let cached,
           cached.codexInventoryOnly == true,
           let sessionId = cached.sessionId,
           !sessionId.isEmpty,
           try Self.resolveChangedCodexInventorySentinel(
               fileURL: fileURL,
               metadata: metadata,
               cached: cached,
               sessionId: sessionId,
               context: context,
               cache: &cache
           ) {
            return
        }
        if let fileId = metadata.fileId, state.seenFileIds.contains(fileId) {
            Self.dropCachedCodexFile(path: metadata.path, cached: cache.files[metadata.path], cache: &cache)
            return
        }

        if let cachedSessionId = cached?.sessionId, state.seenSessionIds.contains(cachedSessionId) {
            throw Self.codexAmbiguousDuplicateSessionError(
                sessionId: cachedSessionId,
                path: metadata.path
            )
        }

        let input = CodexFileScanInput(fileURL: fileURL, metadata: metadata, cached: cached)
        if let pending = cache.codexUnfinishedFiles?[metadata.path] {
            // A fixed-size limit will not heal on a timer. Reuse only an
            // unchanged file with a verified prefix, never a retained rewrite.
            if pending.oversized == true, pending.verifiedPrefix,
               context.resources.allowUnfinishedFiles,
               Self.keepCachedCodexFileIfFresh(input: input, context: context, cache: &cache, state: &state) {
                state.unfinished[metadata.path] = metadata
                state.verifiedPrefixes.insert(metadata.path)
                state.oversizedFiles.insert(metadata.path)
                return
            }
            if pending.oversized != true, pending.verifiedPrefix, metadata.size > (cached?.size ?? 0),
               try Self.appendCodexFileIncrementIfPossible(input: input, context: context, cache: &cache, state: &state) {
                return
            }
            // A previously interrupted rewrite has no usable byte frontier.
            try Self.rescanCodexFile(input: input, context: context, cache: &cache, state: &state)
            return
        }
        if Self.keepCachedCodexFileIfFresh(input: input, context: context, cache: &cache, state: &state) {
            return
        }
        if try Self.appendCodexFileIncrementIfPossible(input: input, context: context, cache: &cache, state: &state) {
            return
        }
        try Self.rescanCodexFile(input: input, context: context, cache: &cache, state: &state)
    }

    private static func resolveChangedCodexInventorySentinel(
        fileURL: URL,
        metadata: CodexFileMetadata,
        cached: CostUsageFileUsage,
        sessionId: String,
        context: CodexFileScanContext,
        cache: inout CostUsageCache
    ) throws -> Bool {
        let owner = cache.files
            .filter { path, usage in
                path != metadata.path
                    && usage.codexInventoryOnly != true
                    && usage.sessionId == sessionId
            }
            .sorted(by: { $0.key < $1.key })
            .first

        guard let owner else {
            throw Self.codexAmbiguousDuplicateSessionError(
                sessionId: sessionId,
                path: metadata.path
            )
        }
        let ownerURL = URL(fileURLWithPath: owner.key)
        let ownerMetadata = Self.codexFileMetadata(fileURL: ownerURL)
        guard ownerMetadata.fileId != nil else {
            throw Self.codexAmbiguousDuplicateSessionError(
                sessionId: sessionId,
                path: metadata.path
            )
        }
        let relationship = try Self.codexFilePrefixRelationship(
            lhsURL: fileURL,
            rhsURL: ownerURL,
            checkCancellation: context.checkCancellation
        )
        guard relationship == .identical || relationship == .lhsIsPrefix else {
            // Role changes must happen in the pre-scan duplicate reconciliation
            // pass so the fork resolver cannot retain snapshots from an old owner.
            throw Self.codexAmbiguousDuplicateSessionError(
                sessionId: sessionId,
                path: metadata.path
            )
        }
        cache.files[metadata.path] = Self.makeFileUsage(
            mtimeUnixMs: metadata.mtimeUnixMs,
            size: metadata.size,
            days: [:],
            parsedBytes: metadata.size,
            sessionId: sessionId,
            forkedFromId: cached.forkedFromId,
            sourceGeneration: metadata.fileId
                ?? fileURL.standardizedFileURL.resolvingSymlinksInPath().path,
            sourceStatFingerprint: metadata.statFingerprint,
            sourceChangeTimeNanoseconds: metadata.changeTimeNanoseconds,
            codexInventoryOnly: true
        )
        return true
    }

    private static func makeCodexRefreshPlan(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        now: Date,
        nowMs: Int64,
        options: Options) throws -> CodexRefreshPlan
    {
        let refreshMs = Int64(max(0, options.refreshMinIntervalSeconds) * 1000)
        let roots = self.codexSessionsRoots(options: options)
        let rootsFingerprint = Self.codexRootsFingerprint(roots)
        let rootsChanged = cache.roots != rootsFingerprint
        let directoryFingerprintsChanged = if let cachedFingerprints = cache.codexSessionDirectoryFingerprints {
            try Self.currentCodexDirectoryFingerprints(paths: cachedFingerprints.keys) != cachedFingerprints
        } else {
            true
        }
        let needsSessionInventory = options.forceRescan
            || cache.codexIdentityPolicyVersion != Self.codexIdentityPolicyVersion
            || cache.codexSessionInventoryComplete != true
            || rootsChanged
            || directoryFingerprintsChanged
            || cache.files.contains { path, usage in
                // A changed duplicate must go through the same ownership and
                // no-usage proof policy as a newly discovered copy. Reusing
                // its old role can otherwise fail every incremental scan.
                guard usage.codexInventoryOnly == true || usage.codexNoncontributingDuplicate == true
                else { return false }
                let metadata = Self.codexFileMetadata(fileURL: URL(fileURLWithPath: path))
                return metadata.fileId != usage.sourceGeneration
                    || metadata.statFingerprint != usage.sourceStatFingerprint
                    || metadata.changeTimeNanoseconds != usage.sourceChangeTimeNanoseconds
                    || metadata.size != usage.size
            }
        let windowExpanded = Self.requestedWindowExpandsCache(range: range, cache: cache)
        let needsCostCacheMigration = cache.files.values.contains { Self.needsCodexCostCache($0, range: range) }
        let modelsDevLoad = ModelsDevCache.load(now: now, cacheRoot: options.cacheRoot)
        // Pin both hits and misses to this scan's pricing fingerprint. A nil
        // catalog asks the pricing layer to probe the cache again on every row.
        let modelsDevCatalog = modelsDevLoad.artifact?.catalog ?? ModelsDevCatalog(providers: [:])
        let codexPricingKey = Self.codexPricingKey(modelsDevArtifact: modelsDevLoad.artifact)
        let codexPriorityMetadataKey = Self.codexPriorityMetadataKey(databaseURL: options.codexTraceDatabaseURL)
        let hasPriorityMetadata = codexPriorityMetadataKey.hasPrefix("sqlite:")
        let pricingChanged = cache.codexPricingKey != codexPricingKey
        let priorityMetadataChanged = Self.codexPriorityMetadataChanged(
            old: cache.codexPriorityMetadataKey,
            new: codexPriorityMetadataKey)
        let needsTurnIDCacheMigration = hasPriorityMetadata && cache.files.values.contains {
            $0.codexTurnIDs == nil && $0.touchesCodexScanWindow(
                sinceKey: range.scanSinceKey,
                untilKey: range.scanUntilKey)
        }
        let shouldInspectPriorityTurns = options.forceRescan
            || windowExpanded
            || rootsChanged
            || needsCostCacheMigration
            || needsTurnIDCacheMigration
            || pricingChanged
            || priorityMetadataChanged
            || refreshMs == 0
            || cache.lastScanUnixMs == 0
            || nowMs - cache.lastScanUnixMs > refreshMs
        let priorityTurns = shouldInspectPriorityTurns ? Self.codexPriorityTurns(
            databaseURL: options.codexTraceDatabaseURL,
            sinceDayKey: range.scanSinceKey,
            untilDayKey: range.scanUntilKey) : [:]
        let priorityTurnKeys = Self.codexPriorityTurnKeys(priorityTurns)
        let priorityTurnIDsByDay = Self.codexPriorityTurnIDsByDay(priorityTurns)
        let priorityTurnsChanged = shouldInspectPriorityTurns
            && hasPriorityMetadata
            && Self.codexPriorityTurnKeysChanged(
                old: cache.codexPriorityTurnKeys,
                new: priorityTurnKeys,
                range: range)
        let changedPriorityTurnIDs = shouldInspectPriorityTurns && hasPriorityMetadata
            ? Self.changedPriorityTurnIDs(
                old: cache.codexPriorityTurnIDsByDay,
                new: priorityTurnIDsByDay,
                oldKeys: cache.codexPriorityTurnKeys,
                newKeys: priorityTurnKeys,
                range: range)
            : []
        let shouldRefresh = options.forceRescan
            || cache.codexUnfinishedFiles != nil
            || windowExpanded
            || rootsChanged
            || needsSessionInventory
            || needsCostCacheMigration
            || needsTurnIDCacheMigration
            || pricingChanged
            || priorityMetadataChanged
            || priorityTurnsChanged
            || refreshMs == 0
            || cache.lastScanUnixMs == 0
            || nowMs - cache.lastScanUnixMs > refreshMs

        return CodexRefreshPlan(
            refreshMs: refreshMs,
            roots: roots,
            rootsFingerprint: rootsFingerprint,
            rootsChanged: rootsChanged,
            needsSessionInventory: needsSessionInventory,
            windowExpanded: windowExpanded,
            needsCostCacheMigration: needsCostCacheMigration,
            modelsDevCatalog: modelsDevCatalog,
            codexPricingKey: codexPricingKey,
            codexPriorityMetadataKey: codexPriorityMetadataKey,
            hasPriorityMetadata: hasPriorityMetadata,
            priorityTurns: priorityTurns,
            priorityTurnKeys: priorityTurnKeys,
            priorityTurnIDsByDay: priorityTurnIDsByDay,
            pricingChanged: pricingChanged,
            priorityMetadataChanged: priorityMetadataChanged,
            priorityTurnsChanged: priorityTurnsChanged,
            needsTurnIDCacheMigration: needsTurnIDCacheMigration,
            changedPriorityTurnIDs: changedPriorityTurnIDs,
            shouldRefresh: shouldRefresh)
    }

    private static func codexParentMatches(_ file: CostUsageFileUsage, _ metadata: CodexFileMetadata) -> Bool {
        metadata.fileId != nil && file.sourceGeneration == metadata.fileId
            && file.sourceStatFingerprint == metadata.statFingerprint
            && file.sourceChangeTimeNanoseconds == metadata.changeTimeNanoseconds
            && file.mtimeUnixMs == metadata.mtimeUnixMs && file.size == metadata.size
    }

    /// A byte append may contain delayed pre-fork events. Reuse children
    /// only if replaying the parent preserves every exact inherited counter.
    private static func codexAppendPreservesForks(
        prior: CostUsageFileUsage, metadata: CodexFileMetadata, childPaths: [String],
        cache: CostUsageCache, checkCancellation: CancellationCheck?
    ) throws -> Bool {
        guard let id = prior.sessionId, let generation = metadata.fileId,
              prior.sourceGeneration == generation, prior.size > 0, metadata.size > prior.size,
              prior.parsedBytes == prior.size, let fingerprint = prior.committedPrefixFingerprint,
              cache.codexPaginatedLedgers?[id] == nil, !childPaths.isEmpty else { return false }
        // A failed proof would replay the parent again. Keep the normal path
        // when the parent alone is larger than the direct children combined.
        var remaining = metadata.size
        var proofs: [CostUsageFileUsage.CodexForkProof] = []
        for path in childPaths {
            try checkCancellation?()
            guard let child = cache.files[path], child.size > 0, child.parsedBytes == child.size,
                  child.committedPrefixFingerprint != nil, let proof = child.codexForkProof,
                  Self.codexParentMatches(child, Self.codexFileMetadata(fileURL: URL(fileURLWithPath: path)))
            else { return false }
            remaining = max(0, remaining - child.size)
            proofs.append(proof)
        }
        guard remaining == 0 else { return false }
        let url = URL(fileURLWithPath: metadata.path)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(prior.size - 1))
        guard try handle.read(upToCount: 1)?.first == 10,
              try Self.codexCommittedPrefixFingerprint(
                fileURL: url, throughOffset: prior.size, checkCancellation: checkCancellation) == fingerprint
        else { return false }
        let parsed = try Self.parseCodexTokenSnapshots(fileURL: url, checkCancellation: checkCancellation)
        guard parsed.sessionId == id, parsed.snapshots.allSatisfy({ $0.date != nil }),
              Self.codexFileMetadataIsSameSnapshot(Self.codexFileMetadata(fileURL: url), metadata)
        else { return false }
        var totalsByCutoff: [Date: CostUsageCodexTotals] = [:]
        for proof in proofs {
            try checkCancellation?()
            let old = proof.totals
            guard let exact = totalsByCutoff[proof.cutoff]
                ?? parsed.snapshots.last(where: { ($0.date ?? .distantFuture) <= proof.cutoff })?.totals,
                  old.input == exact.input, old.cached == exact.cached, old.output == exact.output,
                  old.unclassified == exact.unclassified, old.gaps == nil, exact.gaps == nil
            else { return false }
            totalsByCutoff[proof.cutoff] = exact
        }
        return true
    }

    /// An unchanged fork can have a new baseline when its parent is first
    /// discovered, removed, rewritten, or receives a delayed pre-fork event.
    private static func codexForkParentChanges(
        committed: CostUsageCache, current: CostUsageCache, allowAppendReuse: Bool,
        checkCancellation: CancellationCheck?
    ) throws -> (changed: Set<String>, sources: [CodexFileMetadata]) {
        func owner(_ usage: CostUsageFileUsage) -> Bool {
            usage.codexInventoryOnly != true && usage.codexNoncontributingDuplicate != true
                && usage.codexDuplicateQuarantined != true && usage.codexIdentityConflict != true
        }
        var children: [String: [String]] = [:]
        for (path, usage) in committed.files where owner(usage) {
            if let parent = usage.forkedFromId { children[parent, default: []].append(path) }
        }
        let parents = children.keys
        guard !parents.isEmpty else { return ([], []) }
        var priorPaths: [String: String] = [:]
        for (path, usage) in committed.files {
            guard let id = usage.sessionId, parents.contains(id), owner(usage) else { continue }
            priorPaths[id] = path
        }
        var changed: Set<String> = []
        var sources: [CodexFileMetadata] = []
        for (path, usage) in current.files {
            guard let id = usage.sessionId, parents.contains(id), owner(usage) else { continue }
            try checkCancellation?()
            let metadata = Self.codexFileMetadata(fileURL: URL(fileURLWithPath: path))
            sources.append(metadata)
            if priorPaths.removeValue(forKey: id) == path, let prior = committed.files[path] {
                if Self.codexParentMatches(prior, metadata) { continue }
                if allowAppendReuse, try Self.codexAppendPreservesForks(
                    prior: prior, metadata: metadata, childPaths: children[id] ?? [],
                    cache: committed, checkCancellation: checkCancellation) { continue }
            }
            changed.insert(id)
        }
        changed.formUnion(priorPaths.keys)
        return (changed, sources)
    }

    private static func loadCodexDaily(
        range: CostUsageDayRange,
        now: Date,
        options: Options,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        options.codexScanProgress?(.init(phase: .discovering))
        var checkpointGeneration = options.codexScanCheckpoint?.currentGeneration
        let checkpointScopeBeforeRead = options.codexScanCheckpoint.flatMap { _ in
            Self.codexCheckpointScope(options: options)
        }
        let committedCache = CostUsageCacheIO.load(provider: .codex, cacheRoot: options.cacheRoot)
        let checkpointScopeAfterRead = options.codexScanCheckpoint.flatMap { _ in
            Self.codexCheckpointScope(options: options)
        }
        let checkpointScope = checkpointScopeBeforeRead == checkpointScopeAfterRead
            ? checkpointScopeAfterRead : nil
        var cache = committedCache
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        var restoredCheckpoint = false
        if options.forceRescan {
            options.codexScanCheckpoint?.clear()
            checkpointGeneration = options.codexScanCheckpoint?.currentGeneration
        } else if let checkpointScope,
                  let candidate = options.codexScanCheckpoint?.load(scope: checkpointScope, throughUnixMs: nowMs) {
            if try Self.codexCheckpointPrefixesRemainValid(cache: candidate, checkCancellation: checkCancellation) {
                cache = candidate
                // The inventory is always rebuilt. Matching root identities
                // permit progress despite new directory entries, not a rescan
                // of every already-proven historical source.
                cache.roots = Self.codexRootsFingerprint(options: options)
                restoredCheckpoint = true
            } else {
                options.codexScanCheckpoint?.clear()
                checkpointGeneration = options.codexScanCheckpoint?.currentGeneration
            }
        }
        let plan = try Self.makeCodexRefreshPlan(
            cache: cache,
            range: range,
            now: now,
            nowMs: nowMs,
            options: options
        )

        if plan.shouldRefresh {
            try checkCancellation?()
            if options.forceRescan {
                cache = CostUsageCache()
            }

            let previousForkContext = restoredCheckpoint ? cache : committedCache
            let hadCompletedSessionInventory = cache.codexSessionInventoryComplete == true
            let sessionInventory = plan.needsSessionInventory
                ? try Self.inventoryCodexSessionFiles(
                    roots: plan.roots,
                    afterMetadataHook: options.codexInventoryAfterMetadataHook,
                    checkCancellation: checkCancellation
                )
                : nil
            let inventoryPaths = Set(sessionInventory?.files.map(\.metadata.path) ?? [])
            var newlyDiscoveredInventoryPaths = Set<String>()
            var promotedInventoryOwnerPaths = Set<String>()
            var transferredInventoryOwnerPaths = Set<String>()
            var inventoryQuarantinedPaths = Set<String>()
            var inventoryIdentityConflicts: [CostUsageScanWarning] = []
            var inventoryNoncontributingProofs: [String: String] = [:]
            var changedParentIdentityIDs = Set<String>()

            if let sessionInventory {
                let cachedOwnersBeforeInventory = cache.files.filter {
                    $0.value.codexInventoryOnly != true
                        && $0.value.sessionId?.isEmpty == false
                }
                var previousOwnerUsageBySessionId: [String: CostUsageFileUsage] = [:]
                let authorityOwners = restoredCheckpoint
                    ? committedCache.files.filter { $0.value.codexInventoryOnly != true }
                    : cachedOwnersBeforeInventory
                for (_, usage) in authorityOwners {
                    if let sessionId = usage.sessionId, !sessionId.isEmpty {
                        previousOwnerUsageBySessionId[sessionId] = usage
                    }
                }
                var cachedEntriesByGeneration: [String: [(path: String, usage: CostUsageFileUsage)]] = [:]
                for (path, usage) in cache.files {
                    guard let generation = usage.sourceGeneration else { continue }
                    cachedEntriesByGeneration[generation, default: []].append((path, usage))
                }
                var relocatedCachePathByOriginalPath: [String: String] = [:]
                var prunedInventoryOwnerPaths = Set<String>()
                // Preserve aggregates and exact frontiers across the normal
                // sessions -> archived_sessions rename. A destination path can
                // already have a stale cache entry when an atomic replacement
                // reuses that name, so generation identity (not key presence)
                // decides whether the owner ledger still needs relocating.
                for entry in sessionInventory.files.sorted(by: { $0.metadata.path < $1.metadata.path }) {
                    guard let generation = entry.metadata.fileId else { continue }
                    if let existing = cache.files[entry.metadata.path],
                       existing.sourceGeneration == generation,
                       existing.codexInventoryOnly != true {
                        continue
                    }
                    let relocationCandidates = (cachedEntriesByGeneration[generation] ?? [])
                        .filter {
                            !inventoryPaths.contains($0.path)
                                && $0.usage.codexInventoryOnly != true
                        }
                        .sorted { $0.path < $1.path }
                    guard let oldPath = relocationCandidates
                        .first(where: { cache.files[$0.path] != nil })?.path,
                          let oldUsage = cache.files.removeValue(forKey: oldPath)
                    else { continue }
                    if let displaced = cache.files.removeValue(forKey: entry.metadata.path) {
                        Self.applyFileDays(cache: &cache, fileDays: displaced.days, sign: -1)
                        if displaced.codexInventoryOnly != true {
                            prunedInventoryOwnerPaths.insert(entry.metadata.path)
                        }
                    }
                    cache.files[entry.metadata.path] = oldUsage
                    relocatedCachePathByOriginalPath[oldPath] = entry.metadata.path
                }

                // Inventory stubs outside the report window are still real
                // cache entries; remove their tombstones when paths disappear.
                for path in Array(cache.files.keys) where !inventoryPaths.contains(path) {
                    guard let old = cache.files.removeValue(forKey: path) else { continue }
                    Self.applyFileDays(cache: &cache, fileDays: old.days, sign: -1)
                    if old.codexInventoryOnly != true {
                        prunedInventoryOwnerPaths.insert(path)
                    }
                }

                let ownerPathBySessionID = try Self.codexInventoryOwnerPaths(
                    files: sessionInventory.files,
                    cache: restoredCheckpoint ? committedCache : cache,
                    previousOwnerUsageBySessionId: previousOwnerUsageBySessionId,
                    previousNoncontributingSessionIDs: Set(cache.codexNoncontributingSessionIDs ?? [])
                        .union(committedCache.codexNoncontributingSessionIDs ?? []),
                    noncontributingProofs: &inventoryNoncontributingProofs,
                    quarantinedPaths: &inventoryQuarantinedPaths,
                    identityConflicts: &inventoryIdentityConflicts,
                    checkCancellation: checkCancellation
                )
                let identityConflictPaths = Set(inventoryIdentityConflicts.flatMap(\.sourcePaths))
                changedParentIdentityIDs = Set((cache.codexScanWarnings ?? []).map(\.sessionID))
                    .symmetricDifference(inventoryIdentityConflicts.map(\.sessionID))
                cache.codexScanWarnings = inventoryIdentityConflicts.sorted { $0.sessionID < $1.sessionID }
                cache.codexNoncontributingSessionIDs = Array(Set(sessionInventory.files.compactMap {
                    inventoryNoncontributingProofs[$0.metadata.path] == nil ? nil : $0.sessionId
                })).sorted()

                var transferredUsageByReplacementPath: [String: CostUsageFileUsage] = [:]
                var transferredOriginalOwnerPaths = Set<String>()
                for (oldPath, oldOwner) in cachedOwnersBeforeInventory {
                    guard let oldSessionID = oldOwner.sessionId, !oldSessionID.isEmpty else { continue }
                    let relocatedEntry = relocatedCachePathByOriginalPath[oldPath].flatMap { relocatedPath in
                        sessionInventory.files.first(where: { $0.metadata.path == relocatedPath })
                    }
                    let sameGenerationEntry = relocatedEntry ?? oldOwner.sourceGeneration.flatMap { generation in
                        let matches = sessionInventory.files.filter { $0.metadata.fileId == generation }
                        return matches.first(where: {
                            $0.metadata.path == ownerPathBySessionID[oldSessionID]
                        }) ?? matches.sorted(by: { $0.metadata.path < $1.metadata.path }).first
                    }
                    let currentEntry = sameGenerationEntry
                        ?? sessionInventory.files.first(where: { $0.metadata.path == oldPath })
                    let retainedOwnerPath = currentEntry.flatMap { entry -> String? in
                        guard entry.sessionId == oldSessionID,
                              ownerPathBySessionID[oldSessionID] == entry.metadata.path,
                              let cachedAtCurrentPath = cache.files[entry.metadata.path],
                              cachedAtCurrentPath.codexInventoryOnly != true,
                              cachedAtCurrentPath.sessionId == oldSessionID,
                              cachedAtCurrentPath.sourceGeneration == oldOwner.sourceGeneration
                        else { return nil }
                        return entry.metadata.path
                    }
                    if retainedOwnerPath != nil { continue }

                    if let replacementPath = ownerPathBySessionID[oldSessionID],
                       let replacement = sessionInventory.files.first(where: {
                           $0.metadata.path == replacementPath
                        }) {
                        let isUncommittedEmptyOwnerStub = oldOwner.days.isEmpty
                            && oldOwner.committedPrefixFingerprint == nil
                        var isProvenEmptyOwner = false
                        if let currentEntry,
                           inventoryNoncontributingProofs[currentEntry.metadata.path] != nil,
                           oldOwner.days.isEmpty, oldOwner.lastTotals == nil,
                           oldOwner.lastCountedTotals == nil,
                           oldOwner.codexRows?.isEmpty != false,
                           oldOwner.lastTokenEventTotalTokens == nil,
                           oldOwner.tokenEventWatermarks?.allSatisfy({ $0.totalTokens == nil }) != false {
                            // The normal parser also records cursors for
                            // info:null events. Those carry no numeric ledger;
                            // the full no-usage proof plus old prefix verifies it.
                            isProvenEmptyOwner = try Self.codexFileMatchesCommittedFrontier(
                                fileURL: currentEntry.url, cached: oldOwner, checkCancellation: checkCancellation
                            )
                        }
                        let canStartNewOwnerLedger = isUncommittedEmptyOwnerStub || isProvenEmptyOwner
                        if !canStartNewOwnerLedger {
                            guard try Self.codexFileMatchesCommittedFrontier(
                                fileURL: replacement.url,
                                cached: oldOwner,
                                checkCancellation: checkCancellation
                            ) else {
                                throw Self.codexAmbiguousDuplicateSessionError(
                                    sessionId: oldSessionID,
                                    path: replacementPath
                                )
                            }
                        }
                        let replacementGeneration = replacement.metadata.fileId
                            ?? replacement.url.standardizedFileURL.resolvingSymlinksInPath().path
                        let transferred: CostUsageFileUsage
                        if canStartNewOwnerLedger {
                            // Both states may be warning-free, but a formerly
                            // empty parent now supplies a real inherited baseline.
                            changedParentIdentityIDs.insert(oldSessionID)
                            // A cold/forced inventory deliberately records
                            // dormant owner stubs. An already committed but
                            // proven no-usage owner likewise has no token ledger
                            // to transfer. Start the chosen owner from byte zero.
                            transferred = Self.makeFileUsage(
                                mtimeUnixMs: replacement.metadata.mtimeUnixMs,
                                size: replacement.metadata.size,
                                days: [:],
                                parsedBytes: 0,
                                sessionId: oldSessionID,
                                forkedFromId: replacement.forkedFromId,
                                sourceGeneration: replacementGeneration,
                                sourceStatFingerprint: replacement.metadata.statFingerprint,
                                sourceChangeTimeNanoseconds: replacement.metadata.changeTimeNanoseconds,
                                codexInventoryOnly: false
                            )
                        } else {
                            var value = oldOwner
                            value.sessionId = oldSessionID
                            value.forkedFromId = replacement.forkedFromId
                            value.sourceGeneration = replacementGeneration
                            value.sourceStatFingerprint = replacement.metadata.statFingerprint
                            value.sourceChangeTimeNanoseconds = replacement.metadata.changeTimeNanoseconds
                            value.codexInventoryOnly = false
                            value.codexDuplicateQuarantined = nil
                            transferred = value
                        }
                        transferredUsageByReplacementPath[replacementPath] = transferred
                        let aggregateOwnerCachePath = relocatedCachePathByOriginalPath[oldPath] ?? oldPath
                        if prunedInventoryOwnerPaths.contains(aggregateOwnerCachePath) {
                            Self.applyFileDays(cache: &cache, fileDays: oldOwner.days, sign: 1)
                        } else {
                            transferredOriginalOwnerPaths.insert(aggregateOwnerCachePath)
                        }
                    } else if let currentEntry, currentEntry.sessionId == nil {
                        throw Self.codexMissingSessionMetadataError(
                            previousSessionId: oldSessionID,
                            path: currentEntry.metadata.path
                        )
                    }
                }

                // Persist every path/generation. Session identity chooses one
                // aggregate owner; duplicate paths and malformed/no-meta files
                // remain metadata-only sentinels so later appends cannot vanish.
                for entry in sessionInventory.files.sorted(by: { $0.metadata.path < $1.metadata.path }) {
                    let path = entry.metadata.path
                    let sessionID = entry.sessionId.flatMap { $0.isEmpty ? nil : $0 }
                    let isOwner = sessionID.map { ownerPathBySessionID[$0] == path } ?? false
                    let shouldBeInventoryOnly = !isOwner
                    if let old = cache.files[path] {
                        if old.codexInventoryOnly != true,
                           let previousSessionID = old.sessionId,
                           !previousSessionID.isEmpty,
                           sessionID == nil,
                           ownerPathBySessionID[previousSessionID] == nil {
                            throw Self.codexMissingSessionMetadataError(
                                previousSessionId: previousSessionID,
                                path: path
                            )
                        }
                        let sameIdentity = old.sessionId == sessionID
                            && old.sourceGeneration == entry.metadata.fileId
                            && old.sourceStatFingerprint == entry.metadata.statFingerprint
                            && old.sourceChangeTimeNanoseconds == entry.metadata.changeTimeNanoseconds
                        let sameRole = (old.codexInventoryOnly == true) == shouldBeInventoryOnly
                            && (old.codexIdentityConflict == true) == identityConflictPaths.contains(path)
                            && (old.codexNoncontributingDuplicate == true)
                                == (inventoryNoncontributingProofs[path] != nil)
                        let preservesOwnerLedgerAcrossGeneration = old.codexInventoryOnly != true
                            && !shouldBeInventoryOnly
                            && old.sessionId == sessionID
                        if (sameIdentity && sameRole || preservesOwnerLedgerAcrossGeneration),
                           transferredUsageByReplacementPath[path] == nil,
                           !inventoryQuarantinedPaths.contains(path) {
                            continue
                        }
                        if old.codexInventoryOnly != true,
                           !transferredOriginalOwnerPaths.contains(path) {
                            Self.applyFileDays(cache: &cache, fileDays: old.days, sign: -1)
                        }
                        if isOwner { promotedInventoryOwnerPaths.insert(path) }
                    } else {
                        newlyDiscoveredInventoryPaths.insert(path)
                    }

                    if var transferred = transferredUsageByReplacementPath[path] {
                        transferred.sessionId = sessionID
                        transferred.forkedFromId = entry.forkedFromId
                        transferred.codexInventoryOnly = false
                        transferred.codexDuplicateQuarantined = nil
                        cache.files[path] = transferred
                        promotedInventoryOwnerPaths.insert(path)
                        transferredInventoryOwnerPaths.insert(path)
                        continue
                    }

                    cache.files[path] = Self.makeFileUsage(
                        mtimeUnixMs: entry.metadata.mtimeUnixMs,
                        size: entry.metadata.size,
                        days: [:],
                        // No-meta sentinels deliberately remain deferred so a
                        // repaired header is probed on a later refresh.
                        parsedBytes: inventoryNoncontributingProofs[path] != nil ? entry.metadata.size
                            : sessionID == nil || promotedInventoryOwnerPaths.contains(path)
                            ? 0
                            : entry.metadata.size,
                        sessionId: sessionID,
                        forkedFromId: entry.forkedFromId,
                        sourceGeneration: entry.metadata.fileId,
                        sourceStatFingerprint: entry.metadata.statFingerprint,
                        sourceChangeTimeNanoseconds: entry.metadata.changeTimeNanoseconds,
                        committedPrefixFingerprint: inventoryNoncontributingProofs[path],
                        codexInventoryOnly: shouldBeInventoryOnly,
                        codexDuplicateQuarantined: inventoryQuarantinedPaths.contains(path)
                            ? true
                            : nil,
                        codexIdentityConflict: identityConflictPaths.contains(path) ? true : nil,
                        codexNoncontributingDuplicate: inventoryNoncontributingProofs[path] != nil ? true : nil
                    )
                }
            }

            let cachedSinceKey = cache.scanSinceKey
            let cachedUntilKey = cache.scanUntilKey
            let shouldRunColdCacheLookback = cache.files.isEmpty || plan.rootsChanged
            let coldCacheLookbackStart = Self.parseDayKey(range.scanSinceKey)
                .map { Calendar.current.startOfDay(for: $0) }
            var seenPaths: Set<String> = []
            var files: [URL] = []
            for root in plan.roots {
                let rootFiles = try Self.listCodexSessionFiles(
                    root: root,
                    scanSinceKey: range.scanSinceKey,
                    scanUntilKey: range.scanUntilKey,
                    includeRecursive: options.forceRescan)
                for fileURL in rootFiles.sorted(by: { $0.path < $1.path }) where !seenPaths.contains(fileURL.path) {
                    if let sentinel = cache.files[fileURL.path], sentinel.codexInventoryOnly == true {
                        let metadata = Self.codexFileMetadata(fileURL: fileURL)
                        let currentGeneration = metadata.fileId
                            ?? fileURL.standardizedFileURL.resolvingSymlinksInPath().path
                        let parsedBytes = sentinel.parsedBytes ?? sentinel.size
                        let changedOrDeferred = sentinel.sourceGeneration != currentGeneration
                            || sentinel.sourceStatFingerprint != metadata.statFingerprint
                            || sentinel.sourceChangeTimeNanoseconds != metadata.changeTimeNanoseconds
                            || sentinel.mtimeUnixMs != metadata.mtimeUnixMs
                            || sentinel.size != metadata.size
                            || parsedBytes < metadata.size
                        guard changedOrDeferred else { continue }
                    }
                    if newlyDiscoveredInventoryPaths.contains(fileURL.path),
                       cache.files[fileURL.path]?.codexInventoryOnly != true {
                        // The inventory stub only captured metadata. A file
                        // selected by the active window must still be parsed.
                        cache.files[fileURL.path]?.parsedBytes = 0
                    }
                    seenPaths.insert(fileURL.path)
                    files.append(fileURL)
                }

            }

            if let sessionInventory {
                for entry in sessionInventory.files.sorted(by: { $0.metadata.path < $1.metadata.path }) {
                    if cache.files[entry.metadata.path]?.codexInventoryOnly == true,
                       entry.sessionId != nil {
                        // A stable duplicate is represented by its sentinel;
                        // only a later metadata change should make it enter the
                        // scan path and trigger ambiguity handling.
                        continue
                    }
                    let isNewPath = newlyDiscoveredInventoryPaths.contains(entry.metadata.path)
                    let wasModifiedInLookback = coldCacheLookbackStart.map {
                        Date(timeIntervalSince1970: Double(entry.metadata.mtimeUnixMs) / 1000) >= $0
                    } ?? false
                    let shouldScan = promotedInventoryOwnerPaths.contains(entry.metadata.path)
                        || (shouldRunColdCacheLookback && wasModifiedInLookback)
                        || (hadCompletedSessionInventory && isNewPath)
                    guard shouldScan, seenPaths.insert(entry.metadata.path).inserted else { continue }
                    if cache.files[entry.metadata.path]?.codexInventoryOnly != true,
                       !transferredInventoryOwnerPaths.contains(entry.metadata.path) {
                        cache.files[entry.metadata.path]?.parsedBytes = 0
                    }
                    files.append(entry.url)
                }
            }

            for fileURL in Self.cachedCodexSessionFiles(
                cache: cache,
                range: range,
                roots: plan.roots,
                excludingPaths: seenPaths)
                .sorted(by: { $0.path < $1.path })
            {
                seenPaths.insert(fileURL.path)
                files.append(fileURL)
            }

            // Unowned conflict groups are intentionally omitted, not normal
            // duplicate sentinels awaiting promotion beside a trusted owner.
            files.removeAll {
                cache.files[$0.path]?.codexIdentityConflict == true
                    || cache.files[$0.path]?.codexNoncontributingDuplicate == true
            }
            let duplicateReconciliation = try Self.reconcileCodexDuplicateRolesBeforeScan(
                cache: &cache,
                checkCancellation: checkCancellation
            )
            if !duplicateReconciliation.quarantinedPaths.isEmpty {
                files.removeAll { duplicateReconciliation.quarantinedPaths.contains($0.path) }
                seenPaths.subtract(duplicateReconciliation.quarantinedPaths)
            }
            for fileURL in duplicateReconciliation.scanURLs where seenPaths.insert(fileURL.path).inserted {
                files.append(fileURL)
            }
            // The parent's effective owner and its contents both affect
            // inheritance, even if the child's own bytes have not changed.
            let forkParents = try Self.codexForkParentChanges(
                committed: previousForkContext, current: cache,
                allowAppendReuse: sessionInventory == nil && !plan.windowExpanded && !plan.pricingChanged
                    && !plan.priorityMetadataChanged && changedParentIdentityIDs.isEmpty
                    && previousForkContext.codexUnfinishedFiles == nil
                    && previousForkContext.codexScanWarnings?.isEmpty != false,
                checkCancellation: checkCancellation)
            changedParentIdentityIDs.formUnion(forkParents.changed)
            var inheritedContextChangedPaths = Set<String>()
            var childrenByParent: [String: [String]] = [:]
            if !changedParentIdentityIDs.isEmpty {
                // Index dependents once so large fork trees take linear work.
                for (path, usage) in cache.files where usage.codexInventoryOnly != true {
                    if let parent = usage.forkedFromId { childrenByParent[parent, default: []].append(path) }
                }
            }
            var pendingParentIDs = Array(changedParentIdentityIDs)
            while let parentID = pendingParentIDs.popLast() {
                try checkCancellation?()
                for path in childrenByParent[parentID] ?? [] {
                    guard let usage = cache.files[path] else { continue }
                    inheritedContextChangedPaths.insert(path)
                    if let sessionID = usage.sessionId, changedParentIdentityIDs.insert(sessionID).inserted {
                        pendingParentIDs.append(sessionID)
                    }
                    let url = URL(fileURLWithPath: path)
                    if Self.isWithinCodexRoots(fileURL: url, roots: plan.roots),
                       FileManager.default.fileExists(atPath: path), seenPaths.insert(path).inserted {
                        files.append(url)
                    }
                }
            }
            files.sort(by: { $0.path < $1.path })

            let filePathsInScan = Set(files.map(\.path))
            var scanState = CodexScanState()
            let fileIndex = CodexSessionFileIndex(
                files: files,
                roots: plan.roots,
                cachedSessionFiles: Self.cachedCodexSessionIndex(
                    cache: cache,
                    roots: plan.roots,
                    knownExistingPaths: filePathsInScan),
                excludedSessionIDs: Set((cache.codexScanWarnings ?? []).map(\.sessionID)),
                excludedSourcePaths: Set(cache.files.compactMap {
                    $0.value.codexNoncontributingDuplicate == true ? $0.key : nil
                }),
                checkCancellation: checkCancellation)
            let inheritedResolver = CodexInheritedTotalsResolver(
                fileIndex: fileIndex,
                checkCancellation: checkCancellation)
            let resources = CodexScanResources(
                fileIndex: fileIndex,
                inheritedResolver: inheritedResolver,
                committedFiles: committedCache.files,
                modelsDevCatalog: plan.modelsDevCatalog,
                modelsDevCacheRoot: options.cacheRoot,
                priorityTurns: plan.priorityTurns,
                beforeSnapshotValidation: options.codexFileBeforeSnapshotValidationHook,
                allowUnfinishedFiles: options.allowUnfinishedCodexFiles)
            options.codexScanProgress?(.init(phase: .scanning, totalFiles: files.count))
            for (fileNumber, fileURL) in files.enumerated() {
                try Self.scanCodexFile(
                    fileURL: fileURL,
                    context: CodexFileScanContext(
                        range: range,
                        through: now,
                        forceFullScan: options
                            .forceRescan || plan.windowExpanded || plan.pricingChanged || plan.priorityMetadataChanged
                            || inheritedContextChangedPaths.contains(fileURL.path),
                        dropDeferredCodexRows: options.forceRescan || plan.pricingChanged || plan
                            .priorityMetadataChanged
                            || plan.needsTurnIDCacheMigration || inheritedContextChangedPaths.contains(fileURL.path),
                        requiresTurnIDCache: plan.needsTurnIDCacheMigration,
                        changedPriorityTurnIDs: plan.changedPriorityTurnIDs,
                        resources: resources,
                        checkCancellation: checkCancellation),
                    cache: &cache,
                    state: &scanState)
                options.codexScanProgress?(.init(phase: .scanning, completedFiles: fileNumber + 1, totalFiles: files.count))
            }
            options.codexScanProgress?(.init(phase: .validating, completedFiles: files.count, totalFiles: files.count))
            try checkCancellation?()

            try Self.recoverCodexPaginatedHistory(
                cache: &cache, range: range, through: now,
                rebuild: plan.windowExpanded || plan.pricingChanged || plan.priorityMetadataChanged
                    || plan.priorityTurnsChanged || plan.needsTurnIDCacheMigration,
                resources: resources, checkCancellation: checkCancellation)

            Self.pruneForceRescanFilesOutsideWindow(
                cache: &cache,
                range: range,
                isForceRescan: options.forceRescan,
                preservingPaths: inventoryPaths)

            let shouldDropAllUnscannedFiles = options.forceRescan || plan.rootsChanged || cache.files.isEmpty
            for key in cache.files.keys where !filePathsInScan.contains(key) {
                // A validated inventory entry is intentionally retained even
                // when it is outside the active report window. Its metadata is
                // what makes a future append discoverable.
                if inventoryPaths.contains(key) { continue }
                guard let old = cache.files[key] else { continue }
                let shouldDrop = shouldDropAllUnscannedFiles ||
                    old.touchesCodexScanWindow(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
                guard shouldDrop else { continue }
                Self.applyFileDays(cache: &cache, fileDays: old.days, sign: -1)
                cache.files.removeValue(forKey: key)
            }

            if !shouldDropAllUnscannedFiles {
                for key in cache.files.keys {
                    guard let old = cache.files[key] else { continue }
                    guard old.touchesCodexScanWindow(sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
                    else { continue }
                    guard FileManager.default.fileExists(atPath: key) else {
                        Self.applyFileDays(cache: &cache, fileDays: old.days, sign: -1)
                        cache.files.removeValue(forKey: key)
                        continue
                    }
                }
            }

            let shouldRetainWiderWindow = !options.forceRescan && !plan.pricingChanged && !plan
                .priorityMetadataChanged && !plan.needsTurnIDCacheMigration
            let retainedSinceKey = shouldRetainWiderWindow
                ? [cachedSinceKey, range.scanSinceKey].compactMap(\.self).min() ?? range.scanSinceKey
                : range.scanSinceKey
            let retainedUntilKey = shouldRetainWiderWindow
                ? [cachedUntilKey, range.scanUntilKey].compactMap(\.self).max() ?? range.scanUntilKey
                : range.scanUntilKey
            Self.pruneDays(cache: &cache, sinceKey: retainedSinceKey, untilKey: retainedUntilKey)
            cache.roots = plan.rootsFingerprint
            cache.scanSinceKey = retainedSinceKey
            cache.scanUntilKey = retainedUntilKey
            cache.codexPricingKey = plan.codexPricingKey
            cache.codexPriorityMetadataKey = plan.codexPriorityMetadataKey
            if plan.hasPriorityMetadata {
                cache.codexPriorityTurnKeys = Self.mergePriorityTurnKeys(
                    existing: shouldRetainWiderWindow ? cache.codexPriorityTurnKeys : nil,
                    new: plan.priorityTurnKeys,
                    range: range,
                    retainedSinceKey: retainedSinceKey,
                    retainedUntilKey: retainedUntilKey)
                cache.codexPriorityTurnIDsByDay = Self.mergePriorityTurnIDsByDay(
                    existing: shouldRetainWiderWindow ? cache.codexPriorityTurnIDsByDay : nil,
                    new: plan.priorityTurnIDsByDay,
                    range: range,
                    retainedSinceKey: retainedSinceKey,
                    retainedUntilKey: retainedUntilKey)
            }
            cache.lastScanUnixMs = nowMs
            try checkCancellation?()
            // Check before the directory retry checkpoint can capture mixed
            // generations. A retry must not reuse a child with a stale baseline.
            for metadata in forkParents.sources {
                try checkCancellation?()
                guard let file = cache.files[metadata.path], Self.codexParentMatches(file, metadata) else {
                    if scanState.oversizedFiles.contains(metadata.path) { throw CocoaError(.fileReadTooLarge) }
                    throw Self.codexChangedDuringScanError(path: metadata.path)
                }
            }
            if let sessionInventory {
                options.codexInventoryBeforeCommitHook?()
                guard try Self.currentCodexDirectoryFingerprints(
                    paths: sessionInventory.directoryFingerprints.keys
                ) == sessionInventory.directoryFingerprints else {
                    if let checkpointScope, let checkpointGeneration,
                       Self.codexCheckpointScope(options: options) == checkpointScope {
                        options.codexScanCheckpoint?.store(cache, scope: checkpointScope, generation: checkpointGeneration)
                    }
                    // Keep the formal cache byte-for-byte unchanged. Candidate
                    // rows are retry work, never evidence of a complete scan.
                    throw CodexInventoryError.changedDuringEnumeration
                }
                cache.codexSessionInventoryComplete = true
                cache.codexSessionDirectoryFingerprints = sessionInventory.directoryFingerprints
            }
            // A same-path append does not change directory metadata. Recheck
            // every revocable no-usage proof after the final test hook and scans.
            for (path, usage) in cache.files where usage.codexNoncontributingDuplicate == true {
                try checkCancellation?()
                let url = URL(fileURLWithPath: path)
                let metadata = Self.codexFileMetadata(fileURL: url)
                guard metadata.fileId == usage.sourceGeneration,
                      metadata.statFingerprint == usage.sourceStatFingerprint,
                      metadata.changeTimeNanoseconds == usage.sourceChangeTimeNanoseconds,
                      metadata.size == usage.size,
                      usage.parsedBytes == usage.size,
                      try Self.codexFileMatchesCommittedFrontier(
                        fileURL: url, cached: usage, checkCancellation: checkCancellation
                      ),
                      Self.codexFileMetadataIsSameSnapshot(Self.codexFileMetadata(fileURL: url), metadata)
                else { throw CodexInventoryError.changedDuringEnumeration }
            }
            cache.codexIdentityPolicyVersion = Self.codexIdentityPolicyVersion
            try Self.validateCodexPaginatedSnapshots(cache: cache, checkCancellation: checkCancellation)
            // Revalidate after all files have been scanned. A duplicate or
            // dependent fork discovered later cannot use a retained parent.
            var unfinished: [String: CostUsageCache.UnfinishedCodexFile] = [:]
            for (path, captured) in scanState.unfinished {
                try checkCancellation?()
                let latest = Self.codexFileMetadata(fileURL: URL(fileURLWithPath: path))
                guard Self.codexFileMetadataIsSameSnapshot(latest, captured),
                      latest.changeTimeNanoseconds == captured.changeTimeNanoseconds,
                      let session = cache.files[path]?.sessionId, !session.isEmpty,
                      cache.codexPaginatedLedgers?[session] == nil
                else { throw Self.codexChangedDuringScanError(path: path) }
                unfinished[path] = .init(sessionID: session,
                    verifiedPrefix: scanState.verifiedPrefixes.contains(path),
                    oversized: scanState.oversizedFiles.contains(path) ? true : nil)
            }
            if !unfinished.isEmpty {
                let ids = Set(unfinished.values.map(\.sessionID))
                guard ids.count == unfinished.count else { throw CodexInventoryError.changedDuringEnumeration }
                for (path, entry) in cache.files {
                    if let parent = entry.forkedFromId, ids.contains(parent) {
                        if unfinished.values.contains(where: { $0.sessionID == parent && $0.oversized == true }) {
                            throw CocoaError(.fileReadTooLarge)
                        }
                        throw Self.codexChangedDuringScanError(path: path)
                    }
                    if let id = entry.sessionId, ids.contains(id), unfinished[path] == nil {
                        throw Self.codexChangedDuringScanError(path: path)
                    }
                }
            }
            cache.codexUnfinishedFiles = unfinished.isEmpty ? nil : unfinished
            if restoredCheckpoint,
               Self.codexCheckpointScope(options: options) != checkpointScope {
                options.codexScanCheckpoint?.clear()
                throw NSError(
                    domain: "AgentSignalCostUsage.CodexCheckpoint", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "The committed Codex cache changed while retrying a scan"]
                )
            }
            try checkCancellation?()
            try CostUsageCacheIO.save(provider: .codex, cache: cache, cacheRoot: options.cacheRoot)
            options.codexScanCheckpoint?.clear()
        }

        return Self.buildCodexReportFromCache(
            cache: cache,
            range: range,
            modelsDevCatalog: plan.modelsDevCatalog,
            modelsDevCacheRoot: options.cacheRoot,
            priorityTurns: plan.priorityTurns)
    }
}

// swiftlint:enable type_body_length
