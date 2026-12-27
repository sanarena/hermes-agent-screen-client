import Cocoa
import FlutterMacOS
import XCTest

@testable import Hermes_Screens

class RunnerTests: XCTestCase {
  func testBalancedZoomCursorAcrossWindows() {
    var count = 0
    var a: ZoomCursor? = ZoomCursor(hide: { count += 1 }, show: { count -= 1 })
    let b = ZoomCursor(hide: { count += 1 }, show: { count -= 1 })
    a?.update(overSurface: true, active: true)
    a?.update(overSurface: true, active: true)
    b.update(overSurface: true, active: false)
    XCTAssertEqual(count, 1)
    a?.restore()
    b.update(overSurface: true, active: true)
    a?.update(overSurface: false, active: false)
    XCTAssertEqual(count, 1)
    b.update(overSurface: false, active: true)
    b.restore()
    XCTAssertEqual(count, 0)
    a?.update(overSurface: true, active: true)
    a = nil
    XCTAssertEqual(count, 0)
  }

  @MainActor
  func testTwoIndependentWindows() async throws {
    let first = MainFlutterWindow.openScreen(
      config: [
        "url": "https://127.0.0.1:1", "pin": "test", "cookies": ["test": "fixture"],
        "title": "Window A", "label": "A", "name": "one", "display": "One", "start": false,
        "watch": false,
      ], id: "a")
    let second = MainFlutterWindow.openScreen(
      config: [
        "url": "https://127.0.0.1:2", "pin": "test", "cookies": ["test": "fixture"],
        "title": "Window B", "label": "B", "name": "two", "display": "Two", "start": false,
        "watch": true,
      ], id: "b")
    let items = try XCTUnwrap(MainFlutterWindow.stripState()["items"] as? [[String: Any]])
    XCTAssertEqual(items.compactMap { $0["id"] as? String }, ["a","b"])
    XCTAssertEqual(items.compactMap { $0["title"] as? String }, ["One","Two"])
    XCTAssertTrue(items.allSatisfy { $0["cookies"] == nil && $0["pin"] == nil })
    MainFlutterWindow.focusScreen("a")
    XCTAssertTrue(first.isKeyWindow || first.orderedIndex < second.orderedIndex)
    XCTAssertTrue(first !== second)
    XCTAssertTrue(first.contentViewController !== second.contentViewController)
    XCTAssertTrue(first.isVisible && second.isVisible)
    XCTAssertTrue(first === MainFlutterWindow.openScreen(config: [:], id: "a"))
    for _ in 0..<90 {
      if first.viewerReady && second.viewerReady { break }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    XCTAssertTrue(first.viewerReady && second.viewerReady)
    for window in [first, second] {
      window.performClose(nil)
      for _ in 0..<40 {
        if !window.isVisible { break }
        try await Task.sleep(nanoseconds: 100_000_000)
      }
      XCTAssertFalse(window.isVisible)
      let remaining = try XCTUnwrap(MainFlutterWindow.stripState()["items"] as? [[String: Any]])
      XCTAssertEqual(remaining.count, window === first ? 1 : 0)
      if window === first { XCTAssertTrue(second.isVisible) }
    }
  }
}
