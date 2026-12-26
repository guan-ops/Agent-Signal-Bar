import Foundation
import Security
import LocalAuthentication
import XCTest
@testable import AgentSignalLight

final class ClaudeSilentCredentialTests: XCTestCase {
    func testLegacyInteractionFlagIsDisabledAndRestoredIncludingNestedCalls() throws {
        var before: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&before), errSecSuccess)
        let result = KeychainInteractionPolicy.perform(allowInteraction: false) {
            var inside: DarwinBoolean = true
            XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&inside), errSecSuccess)
            XCTAssertFalse(inside.boolValue)
            return KeychainInteractionPolicy.perform(allowInteraction: false) {
                var nested: DarwinBoolean = true
                XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&nested), errSecSuccess)
                XCTAssertFalse(nested.boolValue)
                return errSecAuthFailed
            }
        }
        XCTAssertEqual(result, errSecAuthFailed)
        var after: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&after), errSecSuccess)
        XCTAssertEqual(after.boolValue, before.boolValue, "Never leave a process-wide setting changed")
    }

    func testSilentReadFailsClosedInsteadOfUsingAnAmbientCredentialFile() throws {
        let root = URL(fileURLWithPath: "/private/tmp/claude-silent-reader-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent(".claude/.credentials.json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(#"{"claudeAiOauth":{"accessToken":"synthetic-file-owner"}}"#.utf8)
        try data.write(to: path)
        for status in [errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled] {
            XCTAssertThrowsError(try ClaudeCredentialReader.read(allowPrompt: false, environment: [:], home: root, keychainRead: { query in
                XCTAssertEqual(query[kSecAttrService as String] as? String, "Claude Code-credentials")
                XCTAssertEqual((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed, true)
                var allowed: DarwinBoolean = true
                XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
                XCTAssertFalse(allowed.boolValue)
                return (status, nil)
            })) { XCTAssertEqual($0 as? ClaudeSupportError, .keychainDenied) }
        }
        let missing = try ClaudeCredentialReader.read(allowPrompt: false, environment: [:], home: root, keychainRead: { _ in (errSecItemNotFound, nil) })
        XCTAssertEqual(missing.accessToken, "synthetic-file-owner", "File fallback is only for a missing keychain item")
        let profile = try ClaudeCredentialReader.read(allowPrompt: false, environment: ["CLAUDE_CONFIG_DIR": path.deletingLastPathComponent().path], home: root, keychainRead: { _ in
            XCTFail("A custom profile must never query an ambient keychain"); return (errSecAuthFailed, nil)
        })
        XCTAssertEqual(profile.identity, missing.identity)
    }

    @MainActor
    func testDeniedReadsStopRepeatingAndOnlyExplicitAuthorizationCanPrompt() async throws {
        let suite = "claude-silent-model-\(UUID())", trace = SilentReadTrace()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "claude.credentialConsent")
        let model = ClaudeSupportModel(defaults: defaults, readCredentials: { allow in
            trace.append(allow); throw ClaudeSupportError.keychainDenied
        }, historyLoader: { _ in .init(data: [], summary: nil) })
        for _ in 0..<3 { model.refresh(force: true); try await wait(model) }
        XCTAssertEqual(trace.values, [false])
        XCTAssertTrue(model.credentialReadBlocked)
        XCTAssertNotNil(model.historyUpdatedAt)
        model.allowCredentialRead(); try await wait(model)
        XCTAssertEqual(trace.values, [false, false], "Read existing login is a silent retry")
        model.authorizeCredentialRead(); try await wait(model)
        XCTAssertEqual(trace.values, [false, false, true])
        model.refresh(force: true); try await wait(model)
        XCTAssertEqual(trace.values.count, 3)
        model.resetIdentity()
    }

    @MainActor
    func testCLIOptionNeverReadsClaudeCredentialsAndKeepsLocalHistory() async throws {
        let suite = "claude-no-keychain-cli-\(UUID())", trace = SilentReadTrace()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "claude.credentialConsent")
        defaults.set("/bin/echo", forKey: "claude.executablePath")
        let model = ClaudeSupportModel(defaults: defaults, readCredentials: { allow in
            trace.append(allow); throw ClaudeSupportError.keychainDenied
        }, historyLoader: { _ in .init(data: [], summary: nil) }, cliProbe: { _, owner in
            try ClaudeCLIUsageProbe.parse("Current session\n20% used\nResets in 2h", owner: owner)
        })
        model.useCLIWithoutCredentialRead(); try await wait(model)
        XCTAssertTrue(trace.values.isEmpty)
        XCTAssertFalse(model.credentialConsent)
        XCTAssertEqual(model.usageSource, .cli)
        XCTAssertEqual(model.snapshot?.source, "Claude CLI")
        XCTAssertEqual(model.snapshot?.windows.first?.usedPercent, 20)
        XCTAssertTrue(model.quotaSamples(windowID: "five_hour").isEmpty, "No account history for an unverified owner")
        XCTAssertEqual(model.historySummary().today.tokens, 0)
        XCTAssertFalse(model.cliBackgroundEnabled, "Choosing a source does not silently enable background subprocesses")
        model.resetIdentity()
    }

    @MainActor
    func testChangingCLIPathInvalidatesTheCachedQuotaAndRespectsBackgroundPolicy() async throws {
        for background in [false, true] {
            let suite = "claude-cli-path-\(UUID())", calls = SilentReadTrace()
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("cli", forKey: "claude.providerSource")
            defaults.set("/bin/echo", forKey: "claude.executablePath")
            defaults.set(background, forKey: "claude.cliBackground")
            let model = ClaudeSupportModel(defaults: defaults, readCredentials: { _ in
                XCTFail("No credential consent"); throw ClaudeSupportError.loginRequired
            }, historyLoader: { _ in .init(data: [], summary: nil) }, cliProbe: { binary, owner in
                let replacement = binary.path == "/usr/bin/true"
                calls.append(replacement)
                return try ClaudeCLIUsageProbe.parse("Current session\n\(replacement ? 80 : 20)% used", owner: owner)
            })
            defer { model.resetIdentity() }
            model.refresh(force: true)
            try await wait(model)
            XCTAssertEqual(model.snapshot?.windows.first?.usedPercent, 20)
            model.claudePath = "/usr/bin/true"
            try await wait(model)
            if !background {
                XCTAssertNil(model.snapshot)
                XCTAssertEqual(calls.values, [false])
                model.refresh(force: true)
                try await wait(model)
            }
            XCTAssertEqual(calls.values, [false, true])
            XCTAssertEqual(model.snapshot?.windows.first?.usedPercent, 80)
            model.isMonitoringPaused = true
            model.claudePath = "/bin/echo"
            XCTAssertNil(model.snapshot)
            XCTAssertFalse(model.isRefreshing)
            XCTAssertEqual(calls.values, [false, true])
            model.isMonitoringPaused = false
            model.refresh()
            try await wait(model)
            XCTAssertEqual(calls.values, background ? [false, true, false] : [false, true])
            XCTAssertEqual(model.snapshot?.windows.first?.usedPercent, background ? 20 : nil)
        }
    }

    @MainActor
    func testDisablingAutomaticCLIFallbackDiscardsAnInFlightResult() async throws {
        let suite = "claude-cli-fallback-\(UUID())", calls = SilentReadTrace()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("automatic", forKey: "claude.providerSource")
        defaults.set("/bin/echo", forKey: "claude.executablePath")
        defaults.set(true, forKey: "claude.cliFallback")
        defaults.set(true, forKey: "claude.cliBackground")
        let started = expectation(description: "First fallback started")
        let returned = expectation(description: "Old probe returned even if cancelled")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let model = ClaudeSupportModel(defaults: defaults, readCredentials: { _ in
            XCTFail("No credential consent"); throw ClaudeSupportError.loginRequired
        }, historyLoader: { _ in .init(data: [], summary: nil) }, cliProbe: { _, owner in
            calls.append(true)
            started.fulfill()
            for await _ in gate.stream { break }
            returned.fulfill()
            return try ClaudeCLIUsageProbe.parse("Current session\n80% used", owner: owner)
        })
        defer { model.resetIdentity() }
        model.refresh()
        await fulfillment(of: [started], timeout: 2)
        model.cliFallbackEnabled = false
        gate.continuation.finish()
        await fulfillment(of: [returned], timeout: 2)
        try await wait(model)
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(model.quotaIssue, ClaudeSupportModel.message(ClaudeSupportError.sourceDisabled))
        XCTAssertEqual(calls.values.count, 1)
        XCTAssertNotNil(model.historyUpdatedAt)
    }

    @MainActor
    func testPausingDuringFailureCredentialCheckPreservesLastQuota() async throws {
        let suite = "claude-pause-quota-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "claude.credentialConsent")
        let reads = SilentReadTrace()
        let usageRequests = SilentReadTrace()
        let rechecking = expectation(description: "failed refresh rechecks credentials")
        let readReturned = expectation(description: "cancelled credential read returns")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let service = ClaudeUsageService { request in
            let isUsage = request.url!.lastPathComponent == "usage"
            if isUsage { usageRequests.append(true) }
            let status = isUsage && usageRequests.values.count > 1 ? 500 : 200
            let body = isUsage ? #"{"five_hour":{"utilization":20}}"# : "{}"
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status,
                                                     httpVersion: nil, headerFields: nil)!)
        }
        let model = ClaudeSupportModel(defaults: defaults, service: service, readCredentials: { allow in
            reads.append(allow)
            if reads.values.count == 5 {
                rechecking.fulfill()
                _ = release.wait(timeout: .now() + 3)
                readReturned.fulfill()
            }
            return .init(accessToken: "fixture-pause", expiresAt: nil, plan: nil)
        }, historyLoader: { _ in .init(data: [], summary: nil) })

        model.refresh(force: true)
        try await wait(model)
        XCTAssertEqual(model.snapshot?.windows.first?.usedPercent, 20)
        model.refresh(force: true)
        await fulfillment(of: [rechecking], timeout: 2)
        model.isMonitoringPaused = true
        release.signal()
        await fulfillment(of: [readReturned], timeout: 2)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(model.snapshot?.windows.first?.usedPercent, 20)
        XCTAssertNil(model.quotaIssue)
    }

    @MainActor
    func testLoginCompletionDoesNotOpenASecondKeychainDialog() async throws {
        for source in [ClaudeUsageSource.oauth, .cli] {
            let suite = "claude-silent-login-\(UUID())", trace = SilentReadTrace()
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("/bin/echo", forKey: "claude.executablePath")
            defaults.set(source.rawValue, forKey: "claude.providerSource")
            let model = ClaudeSupportModel(defaults: defaults, readCredentials: { allow in
                trace.append(allow); throw ClaudeSupportError.keychainDenied
            }, loginRunner: { _ in }, historyLoader: { _ in .init(data: [], summary: nil) }, cliProbe: { _, owner in
                try ClaudeCLIUsageProbe.parse("Current session\n20% used", owner: owner)
            })
            model.login()
            for _ in 0..<300 where model.isLoggingIn || model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(trace.values.contains(true))
            if source == .cli { XCTAssertTrue(trace.values.isEmpty); XCTAssertFalse(model.credentialConsent) }
            else { XCTAssertEqual(trace.values, [false]); XCTAssertTrue(model.credentialReadBlocked) }
            model.resetIdentity()
        }
    }

    @MainActor private func wait(_ model: ClaudeSupportModel) async throws {
        for _ in 0..<300 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isRefreshing)
    }
}

private final class SilentReadTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Bool] = []
    var values: [Bool] { lock.lock(); defer { lock.unlock() }; return stored }
    func append(_ value: Bool) { lock.lock(); stored.append(value); lock.unlock() }
}
