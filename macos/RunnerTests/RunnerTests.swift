import Cocoa
import FlutterMacOS
import XCTest

@testable import Hermes_Screens

class RunnerTests: XCTestCase {
  @MainActor
  func testRemoteCursorImageAndHotspot() throws {
    func shape(_ w: Int, _ h: Int, _ x: Int, _ y: Int) -> [String: Any] {
      let data = Data(Array(repeating: [UInt8(15), 95, 47, 128], count: w * h).joined())
      return ["width": w, "height": h, "x": x, "y": y,
              "rgba": FlutterStandardTypedData(bytes: data)]
    }
    let pointer = try XCTUnwrap(RemotePointer.cursor(shape(19, 23, 5, 7)))
    XCTAssertEqual(pointer.hotSpot, NSPoint(x: 5, y: 7))
    XCTAssertEqual(pointer.image.size, NSSize(width: 19, height: 23))
    let bitmap = try XCTUnwrap(pointer.image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
    let color = try XCTUnwrap(bitmap.colorAt(x: 5, y: 7)?.usingColorSpace(.deviceRGB))
    XCTAssertEqual(color.alphaComponent, 0.5, accuracy: 0.02)
    XCTAssertGreaterThan(color.greenComponent, color.blueComponent)
    XCTAssertGreaterThan(color.blueComponent, color.redComponent)
    let large = try XCTUnwrap(RemotePointer.cursor(shape(256, 96, 100, 50)))
    XCTAssertEqual(large.hotSpot, NSPoint(x: 50, y: 25))
    XCTAssertEqual(large.image.size, NSSize(width: 128, height: 48))
    XCTAssertNotNil(RemotePointer.cursor(shape(0, 0, 0, 0)))
    XCTAssertNil(RemotePointer.cursor(shape(8, 8, 8, 0)))
    XCTAssertNil(RemotePointer.cursor([:]))
  }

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
        "serverKey": "account-a", "connectionId": "a",
        "title": "Window A", "label": "A", "name": "one", "display": "One", "start": false,
        "watch": false,
      ], id: "a")
    let second = MainFlutterWindow.openScreen(
      config: [
        "url": "https://127.0.0.1:1", "pin": "test", "cookies": ["test": "fixture"],
        "serverKey": "account-b", "connectionId": "b",
        "title": "Window B", "label": "B", "name": "one", "display": "Two", "start": false,
        "watch": true,
      ], id: "b")
    XCTAssertTrue(MainFlutterWindow.isUsing("account-a"))
    XCTAssertTrue(MainFlutterWindow.isUsing("account-b"))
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
    let alreadyReady = second.viewerReady
    XCTAssertTrue(second === MainFlutterWindow.openScreen(config: ["watch": true], id: "b"))
    XCTAssertFalse(second.pendingConnect)
    XCTAssertTrue(second === MainFlutterWindow.openScreen(config: ["watch": false], id: "b"))
    if !alreadyReady && !second.viewerReady { XCTAssertTrue(second.pendingConnect) }
    for _ in 0..<90 {
      if first.viewerReady && second.viewerReady { break }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    XCTAssertTrue(first.viewerReady && second.viewerReady)
    XCTAssertFalse(second.pendingConnect)
    XCTAssertTrue(second === MainFlutterWindow.openScreen(config: ["watch": false], id: "b"))
    XCTAssertFalse(second.pendingConnect)
    for window in [first, second] {
      window.performClose(nil)
      for _ in 0..<40 {
        if !window.isVisible { break }
        try await Task.sleep(nanoseconds: 100_000_000)
      }
      XCTAssertFalse(window.isVisible)
      let remaining = try XCTUnwrap(MainFlutterWindow.stripState()["items"] as? [[String: Any]])
      XCTAssertEqual(remaining.count, window === first ? 1 : 0)
      XCTAssertFalse(MainFlutterWindow.isUsing("account-a"))
      XCTAssertEqual(MainFlutterWindow.isUsing("account-b"), window === first)
      if window === first { XCTAssertTrue(second.isVisible) }
    }
  }
}
