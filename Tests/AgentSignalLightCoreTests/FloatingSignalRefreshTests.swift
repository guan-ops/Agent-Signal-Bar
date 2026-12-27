import AppKit
import SwiftUI
import XCTest
import AgentSignalLightCore
import AgentSignalLightUI
@testable import AgentSignalLight

@MainActor
final class FloatingSignalRefreshTests: XCTestCase {
    func testStatusCacheDistinguishesUnlitFillsAndReusesEquivalentFrames() throws {
        _ = NSApplication.shared
        func frame(_ signal: AgentSignal, tick: Int) throws -> (key: StatusBarController.StatusVisualFrame, alpha: CGFloat) {
            let snapshot = SignalSnapshot(aggregate: signal, sessions: [], stateFileURL: FileManager.default.temporaryDirectory)
            let key = StatusBarController.visualFrameSignature(
                snapshot: snapshot, tick: tick, style: .macOS, macOSBreathingStrength: .pronounced,
                allLightsOn: false, effectCustomization: .default)
            let icon = AgentSignalLightUI.StatusBarIconRenderer.image(
                snapshot: snapshot, tick: tick, layout: .horizontal, style: .macOS,
                macOSBreathingStrength: .pronounced, allLightsOn: false, outputScale: 3)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(icon.tiffRepresentation)))
            let centre = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
            return (key, centre.alphaComponent)
        }

        let working = try frame(.working, tick: 3)
        let stale = try frame(.stale, tick: 5)
        let paused = try frame(.off, tick: 0)
        XCTAssertLessThan(working.alpha, stale.alpha)
        XCTAssertLessThan(stale.alpha, paused.alpha)
        XCTAssertNotEqual(working.key, stale.key)
        XCTAssertNotEqual(stale.key, paused.key)
        XCTAssertEqual(Set([working.key.cacheKey, stale.key.cacheKey, paused.key.cacheKey]).count, 3)

        let sameDarkFrame = try frame(.working, tick: 4)
        XCTAssertEqual(working.key, sameDarkFrame.key)
        XCTAssertEqual(working.key.cacheKey, sameDarkFrame.key.cacheKey)
        XCTAssertEqual(working.key, try frame(.attention, tick: 3).key)
    }

    func testSingleDebugChangeRepaintsTheAlreadyMountedLamp() async throws {
        let fixture = try FloatingRefreshFixture()
        defer { fixture.close() }
        let model = fixture.model
        try await fixture.expect(.green)
        for (signal, color) in [(AgentSignal.permission, SignalLampColor.red), (.attention, .yellow), (.idle, .green)] {
            model.setDebugLight(signal: signal, targets: [.floatingSignal])
            XCTAssertEqual(model.statusBarLightSnapshot.aggregate, .idle)
            try await fixture.expect(color)
        }
    }

    func testIdleFallbackSwitchRepaintsWithoutAnotherAgentEvent() async throws {
        let fixture = try FloatingRefreshFixture(waitingOnClaude: true)
        defer { fixture.close() }
        let model = fixture.model
        try await fixture.expect(.red)
        model.setSignalLightIdleFallbackEnabled(false)
        try await fixture.expect(.green)
        model.setSignalLightIdleFallbackEnabled(true)
        try await fixture.expect(.red)
        XCTAssertEqual(model.selectedSignalLightProvider, .codex)
    }

    func testOneWatcherDeliveryRepaintsAndClearingRestoresGreen() async throws {
        let fixture = try FloatingRefreshFixture()
        defer { fixture.close() }
        try await fixture.expect(.green)
        _ = try fixture.store.applySessionSignal(.permissionRequest, sessionID: "codex-cli:fixture",
                                                  agent: "codex-cli", lastEvent: "PermissionRequest")
        fixture.model.reloadFromWatcher()
        try await fixture.expect(.red)
        fixture.model.clearSessions()
        try await fixture.expect(.green)
    }
}

/// Use one offscreen window throughout each test. Remounting after a change would
/// hide stale @State. No polling timers, sound controller, accounts or login items.
@MainActor
private final class FloatingRefreshFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("floating-refresh-\(UUID())")
    let suite = "floating-refresh-\(UUID())"
    let store: SignalStateStore
    let model: MenuBarStatusModel
    let host: NSHostingView<FloatingSignalPanelView>
    let window: NSWindow

    init(waitingOnClaude: Bool = false) throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = SignalStateStore(stateFileURL: root.appendingPathComponent("state.json"))
        if waitingOnClaude {
            _ = try store.applySessionSignal(.permissionRequest, sessionID: "claude-code:fixture",
                                             agent: "claude-code", lastEvent: "PermissionRequest")
        }
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: "isFloatingSignalSoundEnabled")
        defaults.set(false, forKey: "isCodexDesktopMonitoringEnabled")
        defaults.set(false, forKey: "isClaudeDesktopMonitoringEnabled")
        let environment = ["HOME": root.path, "CODEX_HOME": root.path]
        model = MenuBarStatusModel(
            store: store, userDefaults: defaults, startsMonitoring: false,
            codexDesktopActivityMonitor: .init(environment: environment, homeDirectory: root, sessionRootURLs: []),
            codexAccountManager: FloatingRefreshNoAccounts(),
            codexUsageSnapshotStore: .init(fileURL: root.appendingPathComponent("usage.json")),
            codexRateLimitFetcher: .init(environment: environment),
            codexTokenActivityScanner: CodexTokenActivityScanner(
                sessionRootURLs: [], cacheURL: root.appendingPathComponent("tokens.json"),
                costUsageCacheRootURL: root.appendingPathComponent("cost"), environment: environment),
            performsAccountSwitchBackgroundRefreshes: false,
            claudeSupport: ClaudeSupportModel(defaults: defaults, historyLoader: { _ in .init(data: [], summary: nil) })
        )
        model.setSignalLightAgentScopes([.codexCLI])
        model.setSignalLightIdleFallbackEnabled(true)
        model.setPermissionSignalEffect(.steady)
        model.setNeedsReviewSignalEffect(.steady)
        model.setFloatingSignalLayout(.vertical)
        model.setFloatingSignalInfoBadgeEnabled(false)
        model.setFloatingSignalTokenBadgeEnabled(false)
        model.setFloatingSignalQuotaBadgeEnabled(false)
        host = NSHostingView(rootView: FloatingSignalPanelView(
            model: model, animationClock: model.animationClock, hide: {}, smaller: {}, larger: {},
            toggleLayout: {}, toggleSound: {}, previewCompletionSound: {}, previewWaitingSound: {},
            resizeFromHandle: { _, _ in }, openSettings: {}
        ))
        host.setFrameSize(host.fittingSize)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .aqua)
        window.setFrameOrigin(NSPoint(x: -3500, y: -3500))
        window.orderFront(nil)
    }

    func close() {
        window.orderOut(nil)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    func expect(_ color: SignalLampColor, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        var visible = Set<SignalLampColor>()
        repeat {
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            visible.removeAll()
            // The vertical centre line crosses all three lamps, independent of screen scale.
            for y in 0..<bitmap.pixelsHigh {
                guard let pixel = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB),
                      pixel.alphaComponent > 0.5 else { continue }
                let r = pixel.redComponent, g = pixel.greenComponent, b = pixel.blueComponent
                if r > 0.60 && g < r * 0.55 && r > b + 0.18 { visible.insert(.red) }
                if r > 0.60 && g >= r * 0.65 && b < 0.44 { visible.insert(.yellow) }
                if g > r + 0.18 && g > b + 0.16 { visible.insert(.green) }
            }
            if visible == [color] { return }
        } while ContinuousClock.now < deadline
        XCTAssertEqual(visible, [color], file: file, line: line)
    }
}

private final class FloatingRefreshNoAccounts: CodexAccountManaging, Sendable {
    func loadState() throws -> CodexAccountState {
        .init(currentAccount: nil, savedAccounts: [], activeSavedAccountID: nil)
    }
    func saveCurrentAccount(label: String?) throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func switchToAccount(id: UUID) throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func authenticateManagedAccount(timeout: TimeInterval) async throws -> CodexAccountProfile { throw CodexAccountManagerError.accountNotFound }
    func removeAccount(id: UUID) throws {}
    func refreshSavedCurrentAccountIfPossible() throws -> CodexAccountProfile? { nil }
}
