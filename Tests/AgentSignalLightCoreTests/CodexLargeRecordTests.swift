import Foundation
import XCTest
@testable import AgentSignalLight

final class CodexLargeRecordTests: XCTestCase {
    private static let limit = 8 * 1024 * 1024

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-large-\(UUID())")
        let midnight = Calendar.current.startOfDay(for: Date())
        var sessions: URL { root.appendingPathComponent("sessions") }
        var cache: URL { root.appendingPathComponent("cache") }
        var parent: URL { sessions.appendingPathComponent("rollout-parent.jsonl") }
        var child: URL { sessions.appendingPathComponent("rollout-child.jsonl") }
        var previous: Date { midnight.addingTimeInterval(-30) }
        var current: Date { midnight.addingTimeInterval(30) }

        init() throws { try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true) }
        func remove() { try? FileManager.default.removeItem(at: root) }

        // Measure the JSON object alone. CR and LF are delimiters.
        private func line(_ body: String, bytes: Int, ending: String = "\n") -> Data {
            let count = max(0, bytes - body.utf8.count + 3)
            var data = Data(body.replacingOccurrences(of: "PAD", with: String(repeating: "x", count: count)).utf8)
            if bytes > 0 { XCTAssertEqual(data.count, bytes) }
            data.append(contentsOf: ending.utf8)
            return data
        }

        func meta(child: Bool = false, bytes: Int = 0) -> Data {
            let date = child ? midnight : previous.addingTimeInterval(-30)
            let time = ISO8601DateFormatter().string(from: date)
            let identity = child ? #""id":"child","forked_from_id":"parent""# : #""id":"parent""#
            return line(
                #"{"timestamp":"\#(time)","payload":{"note":"PAD",\#(identity),"timestamp":"\#(time)"},"type":"session_meta"}"#,
                bytes: bytes, ending: "\r\n")
        }

        func event(_ tokens: Int, at date: Date, bytes: Int = 0, ending: String = "\n") -> Data {
            let time = ISO8601DateFormatter().string(from: date)
            // No last_token_usage. Only the actual parent baseline can prove the child's delta.
            return line(
                #"{"timestamp":"\#(time)","payload":{"note":"PAD","type":"token_count","info":{"model":"gpt-5.4","total_token_usage":{"input_tokens":\#(tokens),"cached_input_tokens":0,"output_tokens":0,"total_tokens":\#(tokens)}}},"type":"event_msg"}"#,
                bytes: bytes, ending: ending)
        }

        func tool(bytes: Int) -> Data {
            // The nested event is tool content. The real discriminator follows the large string.
            line(
                #"{"payload":{"type":"function_call_output","debug":{"type":"token_count","info":{"total_token_usage":{"input_tokens":9999}}},"output":"PAD"},"type":"response_item"}"#,
                bytes: bytes)
        }

        func scan(through: Date? = nil, ui: Bool = true) throws
            -> (report: CostUsageDailyReport, details: CodexUsageDetails, partial: Bool) {
            let now = through ?? current.addingTimeInterval(30)
            var options = CostUsageScanner.Options(codexSessionsRoots: [sessions], cacheRoot: cache,
                codexTraceDatabaseURL: root.appendingPathComponent("absent.sqlite"))
            options.refreshMinIntervalSeconds = 0
            options.allowUnfinishedCodexFiles = ui
            let report = try CostUsageScanner.loadDailyReportCancellable(provider: .codex,
                since: previous, until: now, now: now, options: options, checkCancellation: nil)
            let stored = try CostUsageCacheIO.loadRequired(provider: .codex, cacheRoot: cache)
            let details = CodexUsageDetails.build(cache: stored, now: now,
                modelsDevCatalog: ModelsDevCatalog(providers: [:]), projectPath: { _, _ in nil })
            return (report, details, !report.warnings.isEmpty || stored.codexUnfinishedFiles?.isEmpty == false)
        }

        func verify(_ label: String, fork: Bool, ui: Bool = true) throws {
            let result = try scan(ui: ui)
            XCTAssertFalse(result.partial, label)
            XCTAssertEqual(result.report.data.map(\.date), [CostUsageLocalDay.key(from: previous),
                                                            CostUsageLocalDay.key(from: current)], label)
            XCTAssertEqual(result.report.data.compactMap(\.totalTokens), [110, 50], label)
            XCTAssertEqual(result.report.summary?.totalTokens, 160, label)
            let sessions = result.details.sessions
            XCTAssertEqual(sessions.count, fork ? 2 : 1, label)
            XCTAssertEqual(sessions.first { $0.id == "parent" }?.totalTokens, fork ? 110 : 160, label)
            if fork { XCTAssertEqual(sessions.first { $0.id == "child" }?.totalTokens, 50, label) }
        }

        func verifyTooLarge() throws {
            XCTAssertThrowsError(try scan(ui: false)) { error in
                XCTAssertEqual((error as? CocoaError)?.code, .fileReadTooLarge)
            }
        }
    }

    func testLargeCodexParentAndChildRecordsShareOneForkBaseline() throws {
        for bytes in [600 * 1024, 2049 * 1024, Self.limit] {
            for field in ["parent usage", "parent metadata", "child usage", "child metadata"] {
                let f = try Fixture()
                defer { f.remove() }
                let parent = f.meta(bytes: field == "parent metadata" ? bytes : 0)
                    + f.event(110, at: f.previous, bytes: field == "parent usage" ? bytes : 0, ending: "\r\n")
                let child = f.meta(child: true, bytes: field == "child metadata" ? bytes : 0)
                    + f.event(110, at: f.midnight)
                    + f.event(160, at: f.current, bytes: field == "child usage" ? bytes : 0, ending: "")
                try parent.write(to: f.parent)
                try child.write(to: f.child)
                try f.verify("cold \(field) \(bytes)", fork: true)
                try f.verify("warm \(field) \(bytes)", fork: true)
            }
        }
    }

    func testLargeCodexAppendKeepsEachEventOnItsOwnDayAndRespectsCutoff() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(10, at: f.previous.addingTimeInterval(-1))).write(to: f.parent)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 10)
        let writer = try FileHandle(forWritingTo: f.parent)
        try writer.seekToEnd()
        try writer.write(contentsOf: f.event(110, at: f.previous, bytes: 2049 * 1024))
        try writer.write(contentsOf: f.event(160, at: f.current, bytes: Self.limit, ending: "\r\n"))
        try writer.close()
        let before = try f.scan(through: f.midnight)
        XCTAssertFalse(before.partial)
        XCTAssertEqual(before.report.data.compactMap(\.totalTokens), [110])
        try f.verify("remaining append", fork: false)
        try f.verify("cached append", fork: false)
    }

    func testOversizedResponseItemCannotHideUsageOrForgeNestedCounters() throws {
        let f = try Fixture()
        defer { f.remove() }
        let records = f.meta() + f.event(110, at: f.previous)
            + f.tool(bytes: Self.limit + 1) + f.event(160, at: f.current)
        try records.write(to: f.parent)
        try f.verify("ordinary tool output", fork: false, ui: false)
        try f.verify("ordinary tool output from cache", fork: false)
    }

    func testOversizedEventDoesNotChargeTheGapOnTheNextDayOrHideLaterTurns() throws {
        let f = try Fixture()
        defer { f.remove() }
        let paid = f.meta() + f.event(110, at: f.previous)
        let big = f.event(140, at: f.previous, bytes: Self.limit + 1, ending: "\r\n")
        let checkpoint = f.event(160, at: f.current)
        let last = f.event(190, at: f.current.addingTimeInterval(1))
        try paid.write(to: f.parent)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 110)
        let writer = try FileHandle(forWritingTo: f.parent)
        try writer.seekToEnd()
        try writer.write(contentsOf: big + checkpoint)
        try writer.close()
        for _ in 0..<2 {
            let held = try f.scan()
            XCTAssertTrue(held.partial)
            XCTAssertEqual(held.report.data.compactMap(\.totalTokens), [110])
        }
        let append = try FileHandle(forWritingTo: f.parent)
        try append.seekToEnd()
        try append.write(contentsOf: last)
        try append.close()
        let later = try f.scan()
        XCTAssertTrue(later.partial)
        XCTAssertEqual(later.report.data.compactMap(\.totalTokens), [110, 30])
        try f.verifyTooLarge()
        try (paid + f.event(140, at: f.previous) + checkpoint + last).write(to: f.parent)
        let recovered = try f.scan()
        XCTAssertFalse(recovered.partial)
        XCTAssertEqual(recovered.report.data.compactMap(\.totalTokens), [140, 50])
    }

    func testLongToolOutputCannotForgeUsageOrOverrideTheContextAfterIt() throws {
        let f = try Fixture()
        defer { f.remove() }
        let padding = String(repeating: "x", count: Self.limit + 1)
        let tool = #"{"payload":{"info":{"type":"token_count"},"output":"\#(padding)","type":"exec_command_end"},"type":"event_msg"}"#
        let context = #"{"payload":{"tool":{"model":"decoy"},"text":"\#(padding)","info":{"model":"gpt-6-astra"},"service_tier":"priority"},"type":"turn_context"}"#
        let time = ISO8601DateFormatter().string(from: f.current)
        let usage = #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100000,"output_tokens":10000}}}}"#
        try (f.meta() + Data((tool + "\n" + context + "\n" + usage).utf8)).write(to: f.parent)
        let read = try f.scan(ui: false)
        XCTAssertFalse(read.partial)
        XCTAssertEqual(read.report.summary?.totalTokens, 110_000)
        // Priority prices per million are 20 input, 2 cached input, 100 output.
        XCTAssertEqual(try XCTUnwrap(read.report.summary?.totalCostUSD), 3.00, accuracy: 1e-9)
        XCTAssertEqual(read.details.sessions.first?.models, ["gpt-6-astra"])
        let withCache = usage.replacingOccurrences(of: #""input_tokens":100000"#,
            with: #""input_tokens":100000,"cached_input_tokens":20000"#)
        try (f.meta() + Data((tool + "\n" + context + "\n" + withCache).utf8)).write(to: f.parent)
        let repriced = try f.scan(ui: false)
        XCTAssertEqual(repriced.report.summary?.totalTokens, 110_000)
        XCTAssertEqual(try XCTUnwrap(repriced.report.summary?.totalCostUSD), 2.64, accuracy: 1e-9)
    }

    func testPartialCheckpointAfterALargeGapCannotBillAnEarlierOutput() throws {
        let f = try Fixture()
        defer { f.remove() }
        let paid = f.meta() + f.event(110, at: f.previous)
        let giant = f.event(140, at: f.previous, bytes: Self.limit + 1)
        let time = ISO8601DateFormatter().string(from: f.current)
        func row(_ fields: String) -> String {
            #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"token_count","info":{"model":"gpt-5.4","total_token_usage":{\#(fields)}}}}"# + "\n"
        }
        let anchor = row(#""input_tokens":145,"total_tokens":160"#)
        let next = row(#""input_tokens":170,"output_tokens":20,"total_tokens":190"#)
        try (paid + giant + Data((anchor + next).utf8)).write(to: f.parent)
        let snapshot = try f.scan()
        XCTAssertTrue(snapshot.partial)
        XCTAssertEqual(snapshot.report.data.compactMap(\.totalTokens), [110, 30])
    }

    func testOversizedMeteringOrMetadataNeverSilentlyCommitsAndCanRecover() throws {
        for metadata in [false, true] {
            let f = try Fixture()
            defer { f.remove() }
            let first = f.meta() + f.event(110, at: f.previous)
            try first.write(to: f.parent)
            XCTAssertEqual(try f.scan().report.summary?.totalTokens, 110)
            let bad = metadata
                ? f.meta(bytes: Self.limit + 1) + f.event(110, at: f.previous) + f.event(160, at: f.current)
                : first + f.event(160, at: f.current, bytes: Self.limit + 1)
            try bad.write(to: f.parent)
            try f.verifyTooLarge()
            do {
                let result = try f.scan()
                XCTAssertTrue(result.partial, "An over-limit metering record must never look complete")
                if !metadata { XCTAssertEqual(result.report.summary?.totalTokens, 110) }
            } catch let error as CocoaError where error.code == .fileReadTooLarge {
                // Explicit rejection also prevents the caller from publishing a false zero.
            }
            try (first + f.event(160, at: f.current)).write(to: f.parent)
            try f.verify("repaired metadata=\(metadata)", fork: false)
        }
    }

    func testOversizedParentUsageCannotBecomeAnEmptyForkBaseline() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(110, at: f.previous, bytes: Self.limit + 1)).write(to: f.parent)
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        try f.verifyTooLarge()
        do {
            let result = try f.scan()
            XCTAssertTrue(result.partial)
            XCTAssertFalse(result.details.sessions.contains { $0.id == "child" && $0.totalTokens > 50 })
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            // An unavailable parent cannot establish a zero baseline.
        }
        try (f.meta() + f.event(110, at: f.previous)).write(to: f.parent)
        try f.verify("repaired parent", fork: true)
    }

    func testUnchangedForkReconcilesLateAndRewrittenParentUsage() throws {
        for scenario in ["appears", "metadata only", "rewrite", "append", "replace"] {
            let f = try Fixture()
            defer { f.remove() }
            let old = f.meta() + f.event(100, at: f.previous.addingTimeInterval(-1))
            let child = f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)
            try child.write(to: f.child)
            if scenario != "appears" {
                try (scenario == "metadata only" ? f.meta() : old).write(to: f.parent)
            }
            _ = try f.scan()
            if scenario == "append" {
                let handle = try FileHandle(forWritingTo: f.parent)
                try handle.seekToEnd()
                try handle.write(contentsOf: f.event(110, at: f.previous))
                try handle.close()
            } else {
                try (f.meta() + f.event(110, at: f.previous)).write(to: f.parent,
                    options: scenario == "replace" ? .atomic : [])
            }
            try f.verify(scenario, fork: true)
            try f.verify("warm \(scenario)", fork: true)
        }
    }

    func testAbsentParentAndConfirmedEmptyParentHaveDifferentBaselines() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(110, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        try f.verify("before removal", fork: true)
        try FileManager.default.removeItem(at: f.parent)
        for _ in 0..<2 {
            // Without a known baseline, totals-only events cannot prove the child's own usage.
            let missing = try f.scan()
            XCTAssertTrue(missing.details.sessions.isEmpty)
            XCTAssertEqual(missing.report.summary?.totalTokens ?? 0, 0)
        }
        try f.meta().write(to: f.parent)
        let knownEmpty = try f.scan()
        XCTAssertEqual(knownEmpty.details.sessions.map(\.id), ["child"])
        XCTAssertEqual(knownEmpty.details.sessions.map(\.totalTokens), [160])
        XCTAssertEqual(knownEmpty.report.summary?.totalTokens, 160)
        try (f.meta() + f.event(110, at: f.previous)).write(to: f.parent)
        try f.verify("parent restored", fork: true)
    }

    func testParentUpdatesRespectEachForkTimeAndNestedChildren() throws {
        let f = try Fixture()
        defer { f.remove() }
        let grandchild = f.sessions.appendingPathComponent("rollout-grandchild.jsonl")
        let peer = f.sessions.appendingPathComponent("rollout-peer.jsonl")
        let grandchildTime = f.current.addingTimeInterval(10)
        func metadata(_ id: String, parent: String, at date: Date) -> Data {
            let time = ISO8601DateFormatter().string(from: date)
            return Data("""
            {"timestamp":"\(time)","type":"session_meta","payload":{"id":"\(id)","forked_from_id":"\(parent)","timestamp":"\(time)"}}

            """.utf8)
        }
        try (f.meta() + f.event(100, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        try (metadata("grandchild", parent: "child", at: grandchildTime)
            + f.event(200, at: grandchildTime.addingTimeInterval(1))).write(to: grandchild)
        try (metadata("peer", parent: "parent", at: f.current)
            + f.event(170, at: f.current.addingTimeInterval(1))).write(to: peer)
        func amounts() throws -> [String: Int] {
            let result = try f.scan()
            let amounts = Dictionary(grouping: result.details.sessions, by: \.id)
                .mapValues { $0.map(\.totalTokens).reduce(0, +) }
            XCTAssertEqual(result.report.summary?.totalTokens, amounts.values.reduce(0, +))
            return amounts
        }
        XCTAssertEqual(try amounts(), ["parent": 100, "child": 60, "grandchild": 40, "peer": 70])
        let writer = try FileHandle(forWritingTo: f.parent)
        try writer.seekToEnd()
        // After the child's fork but before the peer's. Only the peer inherits the extra 20.
        try writer.write(contentsOf: f.event(120, at: f.midnight.addingTimeInterval(5)))
        try writer.close()
        XCTAssertEqual(try amounts(), ["parent": 120, "child": 60, "grandchild": 40, "peer": 50])
        // A later event belongs only to the parent.
        let tail = try FileHandle(forWritingTo: f.parent)
        try tail.seekToEnd()
        try tail.write(contentsOf: f.event(130, at: f.current.addingTimeInterval(5)))
        try tail.close()
        XCTAssertEqual(try amounts(), ["parent": 130, "child": 60, "grandchild": 40, "peer": 50])
        // Now the middle session changes while its own child remains untouched.
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(180, at: f.current)).write(to: f.child)
        XCTAssertEqual(try amounts(), ["parent": 130, "child": 80, "grandchild": 20, "peer": 50])
    }

    func testParentChangingAfterForkPlanningDoesNotCommitMixedUsage() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(100, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 160)
        let file = f.parent
        let rewritten = f.meta() + f.event(110, at: f.previous)
        var options = CostUsageScanner.Options(codexSessionsRoots: [f.sessions], cacheRoot: f.cache,
            codexTraceDatabaseURL: f.root.appendingPathComponent("absent.sqlite"))
        options.refreshMinIntervalSeconds = 0
        options.codexScanProgress = { progress in
            if progress.phase == .scanning, progress.completedFiles == 0 {
                do { try rewritten.write(to: file) }
                catch { XCTFail("Could not change parent: \(error)") }
            }
        }
        let now = f.current.addingTimeInterval(30)
        do {
            let result = try CostUsageScanner.loadDailyReportCancellable(
                provider: .codex, since: f.previous, until: now, now: now, options: options, checkCancellation: nil)
            XCTAssertEqual(result.summary?.totalTokens, 160, "No mixed parent/child snapshot")
        } catch {
            XCTAssertEqual((error as NSError).domain, "AgentSignalCostUsage.CodexConsistency")
            XCTAssertEqual((error as NSError).code, 3)
        }
        try f.verify("stable retry", fork: true)
    }

    func testProvenNoncontributingDuplicateIsNotAForkOwner() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(110, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        let copy = f.sessions.appendingPathComponent("a-empty-copy.jsonl")
        for bytes in [300, 400] {
            try (f.meta() + f.tool(bytes: bytes)).write(to: copy)
            try f.verify("noncontributing duplicate", fork: true)
        }
        try FileManager.default.removeItem(at: copy)
        try f.verify("removed noncontributing duplicate", fork: true)
    }

    func testInterruptedForkPlanningDoesNotLeaveInconsistentCheckpoint() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(100, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        XCTAssertEqual(try f.scan().report.summary?.totalTokens, 160)
        let file = f.parent
        let rewritten = f.meta() + f.event(110, at: f.previous)
        let checkpoint = CostUsageScanner.CodexScanCheckpoint()
        var options = CostUsageScanner.Options(codexSessionsRoots: [f.sessions], cacheRoot: f.cache,
            codexTraceDatabaseURL: f.root.appendingPathComponent("absent.sqlite"))
        options.refreshMinIntervalSeconds = 0
        options.codexScanCheckpoint = checkpoint
        let touched = f.sessions.appendingPathComponent("new.txt")
        try Data().write(to: f.sessions.appendingPathComponent("inventory.txt"))
        options.codexInventoryBeforeCommitHook = {
            do { try Data().write(to: touched) }
            catch { XCTFail("Could not touch directory: \(error)") }
        }
        options.codexScanProgress = { progress in
            if progress.phase == .scanning, progress.completedFiles == 0 {
                do { try rewritten.write(to: file) }
                catch { XCTFail("Could not change parent: \(error)") }
            }
        }
        let now = f.current.addingTimeInterval(30)
        func run() throws -> Int {
            try CostUsageScanner.loadDailyReportCancellable(
                provider: .codex, since: f.previous, until: now, now: now, options: options, checkCancellation: nil)
                .summary?.totalTokens ?? 0
        }
        XCTAssertThrowsError(try run())
        options.codexInventoryBeforeCommitHook = nil
        options.codexScanProgress = nil
        XCTAssertEqual(try run(), 160)
        try f.verify("stable retry", fork: true)
    }

    private func append(_ data: Data, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func resnapshottedFiles(_ f: Fixture, expected: Int) throws -> Set<String> {
        var scanned: Set<String> = []
        var options = CostUsageScanner.Options(codexSessionsRoots: [f.sessions], cacheRoot: f.cache,
            codexTraceDatabaseURL: f.root.appendingPathComponent("absent.sqlite"))
        options.refreshMinIntervalSeconds = 0
        options.codexFileBeforeSnapshotValidationHook = { scanned.insert($0.lastPathComponent) }
        let now = f.current.addingTimeInterval(30)
        let result = try CostUsageScanner.loadDailyReportCancellable(provider: .codex,
            since: f.previous, until: now, now: now, options: options, checkCancellation: nil)
        XCTAssertEqual(result.summary?.totalTokens, expected)
        return scanned
    }

    func testVerifiedPostForkAppendReusesChildButLateEventAtCutoffRechecksIt() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(110, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.tool(bytes: 2048) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        try f.verify("initial", fork: true)
        try append(f.event(130, at: f.current), to: f.parent)
        XCTAssertEqual(try resnapshottedFiles(f, expected: 180), [f.parent.lastPathComponent])
        XCTAssertEqual(try f.scan().details.sessions.first { $0.id == "child" }?.totalTokens, 50)
        try append(f.event(135, at: f.midnight), to: f.parent)
        XCTAssertTrue(try resnapshottedFiles(f, expected: 160).contains(f.child.lastPathComponent))
        XCTAssertEqual(try f.scan().details.sessions.first { $0.id == "child" }?.totalTokens, 25)
    }

    func testForkReuseRequiresOriginalLineBoundaryProvenPrefixAndRecordedBaseline() throws {
        for reason in ["no newline", "old cache", "rewrite"] {
            let f = try Fixture()
            defer { f.remove() }
            try (f.meta() + f.event(110, at: f.previous, ending: reason == "no newline" ? "" : "\n")).write(to: f.parent)
            try (f.meta(child: true) + f.tool(bytes: 2048) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
            try f.verify("initial", fork: true)
            if reason == "old cache" {
                var old = try CostUsageCacheIO.loadRequired(provider: .codex, cacheRoot: f.cache)
                // FileManager can spell the temp directory as /var or /private/var.
                // Look up the actual committed child, then prove the legacy shape.
                let key = try XCTUnwrap(old.files.first { $0.value.sessionId == "child" }?.key)
                var child = try XCTUnwrap(old.files[key])
                XCTAssertNotNil(child.codexForkProof)
                child.codexForkProof = nil
                old.files[key] = child
                try CostUsageCacheIO.save(provider: .codex, cache: old, cacheRoot: f.cache)
                let stored = try CostUsageCacheIO.loadRequired(provider: .codex, cacheRoot: f.cache)
                XCTAssertNil(try XCTUnwrap(stored.files[key]).codexForkProof)
            }
            if reason == "rewrite" {
                let handle = try FileHandle(forWritingTo: f.parent)
                try handle.write(contentsOf: f.meta() + f.event(100, at: f.previous))
                try handle.close()
            }
            let separator = reason == "no newline" ? Data([10]) : Data()
            try append(separator + f.event(130, at: f.current), to: f.parent)
            let scanned = try resnapshottedFiles(f, expected: reason == "rewrite" ? 190 : 180)
            XCTAssertTrue(scanned.contains(f.child.lastPathComponent), reason)
        }
    }

    func testLateForkCacheCorrectionWithSameTotalRecomputesChild() throws {
        let f = try Fixture()
        defer { f.remove() }
        func usage(_ input: Int, _ cached: Int, at date: Date) -> Data {
            Data(String(decoding: f.event(input, at: date), as: UTF8.self)
                .replacingOccurrences(of: "\"cached_input_tokens\":0", with: "\"cached_input_tokens\":\(cached)").utf8)
        }
        try (f.meta() + usage(100, 10, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.tool(bytes: 2048) + usage(160, 60, at: f.current)).write(to: f.child)
        XCTAssertEqual(try f.scan().details.sessions.first { $0.id == "child" }?.cachedTokens, 50)
        try append(usage(100, 40, at: f.midnight), to: f.parent)
        XCTAssertTrue(try resnapshottedFiles(f, expected: 160).contains(f.child.lastPathComponent))
        XCTAssertEqual(try f.scan().details.sessions.first { $0.id == "child" }?.cachedTokens, 20)
    }

    func testParentRewriteAfterAppendProofCannotCommitMixedUsage() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.event(110, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.tool(bytes: 2048) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        try f.verify("initial", fork: true)
        try append(f.event(130, at: f.current), to: f.parent)
        let file = f.parent
        let rewritten = f.meta() + f.event(120, at: f.previous) + f.event(130, at: f.current)
        var options = CostUsageScanner.Options(codexSessionsRoots: [f.sessions], cacheRoot: f.cache,
            codexTraceDatabaseURL: f.root.appendingPathComponent("absent.sqlite"))
        options.refreshMinIntervalSeconds = 0
        options.codexScanProgress = { progress in
            if progress.phase == .scanning, progress.completedFiles == 0 {
                do { try rewritten.write(to: file) }
                catch { XCTFail("Could not change parent: \(error)") }
            }
        }
        let now = f.current.addingTimeInterval(30)
        XCTAssertThrowsError(try CostUsageScanner.loadDailyReportCancellable(provider: .codex,
            since: f.previous, until: now, now: now, options: options, checkCancellation: nil)) { error in
            XCTAssertEqual((error as NSError).domain, "AgentSignalCostUsage.CodexConsistency")
            XCTAssertEqual((error as NSError).code, 3)
        }
        let retry = try f.scan()
        XCTAssertEqual(retry.report.summary?.totalTokens, 170)
        XCTAssertEqual(retry.details.sessions.first { $0.id == "child" }?.totalTokens, 40)
    }

    func testLargeParentWithShortChildUsesOrdinaryReconciliation() throws {
        let f = try Fixture()
        defer { f.remove() }
        try (f.meta() + f.tool(bytes: 16 * 1024) + f.event(110, at: f.previous)).write(to: f.parent)
        try (f.meta(child: true) + f.event(110, at: f.midnight) + f.event(160, at: f.current)).write(to: f.child)
        try f.verify("initial", fork: true)
        try append(f.event(130, at: f.current), to: f.parent)
        XCTAssertTrue(try resnapshottedFiles(f, expected: 180).contains(f.child.lastPathComponent))
        try append(f.event(135, at: f.midnight), to: f.parent)
        XCTAssertTrue(try resnapshottedFiles(f, expected: 160).contains(f.child.lastPathComponent))
        XCTAssertEqual(try f.scan().details.sessions.first { $0.id == "child" }?.totalTokens, 25)
    }
}
