import AppKit
import XCTest
@testable import AgentSignalLight

final class FloatingPopoverPlacementTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private let size = NSSize(width: 250, height: 110)

    private func badge(in window: NSRect, left: Bool, bottom: Bool = true) -> NSRect {
        NSRect(x: left ? window.minX : window.maxX - 22, y: bottom ? window.minY : window.maxY - 22, width: 22, height: 22)
    }

    func testPanelOpensBesideTheLightOnTheBadgesSideWithoutCoveringIt() {
        let window = NSRect(x: 900, y: 400, width: 70, height: 170)
        for left in [true, false] {
            let anchor = badge(in: window, left: left)
            let frame = FloatingPopoverPlacement.frame(size: size, anchor: anchor, avoiding: window, visibleFrame: screen)
            XCTAssertFalse(frame.intersects(window), "The panel must not cover the light or its controls")
            if left {
                XCTAssertEqual(frame.maxX, window.minX - FloatingPopoverPlacement.gap)
            } else {
                XCTAssertEqual(frame.minX, window.maxX + FloatingPopoverPlacement.gap)
            }
            XCTAssertEqual(frame.midY, anchor.midY, accuracy: 0.5, "Level with the badge that opened it")
            XCTAssertTrue(screen.contains(frame))
        }
    }

    func testPanelMovesToTheOtherSideNearAScreenEdge() {
        let nearLeftEdge = NSRect(x: 12, y: 400, width: 70, height: 170)
        let leftFrame = FloatingPopoverPlacement.frame(size: size, anchor: badge(in: nearLeftEdge, left: true),
                                                       avoiding: nearLeftEdge, visibleFrame: screen)
        XCTAssertEqual(leftFrame.minX, nearLeftEdge.maxX + FloatingPopoverPlacement.gap)
        XCTAssertFalse(leftFrame.intersects(nearLeftEdge))

        let nearRightEdge = NSRect(x: 1360, y: 400, width: 70, height: 170)
        let rightFrame = FloatingPopoverPlacement.frame(size: size, anchor: badge(in: nearRightEdge, left: false),
                                                        avoiding: nearRightEdge, visibleFrame: screen)
        XCTAssertEqual(rightFrame.maxX, nearRightEdge.minX - FloatingPopoverPlacement.gap)
        XCTAssertFalse(rightFrame.intersects(nearRightEdge))
    }

    func testPanelStaysOnScreenNearTheTopAndBottom() {
        for y in [4.0, 900 - 174.0] {
            let window = NSRect(x: 900, y: y, width: 70, height: 170)
            for bottom in [true, false] {
                let frame = FloatingPopoverPlacement.frame(size: size, anchor: badge(in: window, left: true, bottom: bottom),
                                                           avoiding: window, visibleFrame: screen)
                XCTAssertTrue(screen.insetBy(dx: 7, dy: 7).contains(frame), "\(frame)")
                XCTAssertFalse(frame.intersects(window))
            }
        }
    }

    func testNarrowScreenPlacesPanelAboveOrBelowTheWholeLight() {
        let portrait = NSRect(x: 0, y: -1024, width: 768, height: 1024)
        let detail = NSSize(width: 302, height: 168)
        for y in [-1005.0, -564.0, -123.0] {
            let light = NSRect(x: 299.5, y: y, width: 169, height: 104)
            for bottom in [true, false] {
                let anchor = badge(in: light, left: true, bottom: bottom)
                let frame = FloatingPopoverPlacement.frame(
                    size: detail, anchor: anchor, avoiding: light, visibleFrame: portrait)
                XCTAssertTrue(portrait.insetBy(dx: 8, dy: 8).contains(frame))
                XCTAssertFalse(frame.intersects(light))
                XCTAssertFalse(frame.intersects(anchor))
                if y == -1005 || (y == -564 && !bottom) {
                    XCTAssertEqual(frame.minY, light.maxY + FloatingPopoverPlacement.gap)
                } else {
                    XCTAssertEqual(frame.maxY, light.minY - FloatingPopoverPlacement.gap)
                }
            }
        }
    }
}
