import XCTest

/// The touch paths of `TouchCanvas`, with real touches in a simulator. The result is read from the saved
/// document (`Harness.describe`): number of strokes, and what one undo leaves.
@MainActor final class GestureTests: XCTestCase {
    private let app = XCUIApplication()

    private struct Status {
        var strokes: Int, undo: Bool, down: Bool, midStroke: Bool, zoom, x, y, width: Double
    }

    private func launch(_ arguments: [String] = []) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["--harness"] + arguments
        app.launch()
        XCTAssert(app.staticTexts["status"].waitForExistence(timeout: 20))
        sleep(2)
    }

    private func status() throws -> Status {
        sleep(2)
        let text = app.staticTexts["status"].label
        let parts = Dictionary(
            uniqueKeysWithValues: text.split(separator: " ").map { part in
                let pair = part.split(separator: "=")
                return (String(pair[0]), String(pair[1]))
            })
        print("status: \(text)")
        return Status(
            strokes: Int(parts["strokes"]!)!, undo: parts["undo"] == "true", down: parts["down"] == "true",
            midStroke: parts["midStroke"] == "true", zoom: Double(parts["zoom"]!)!, x: Double(parts["x"]!)!,
            y: Double(parts["y"]!)!, width: Double(parts["width"]!)!)
    }

    /// Exactly one stroke, one undo step: after it nothing is left.
    private func assertOneStrokeOneStep() throws {
        var now = try status()
        XCTAssertEqual(now.strokes, 1)
        XCTAssertFalse(now.down)
        XCTAssert(now.undo)
        app.buttons["Undo"].tap()
        now = try status()
        XCTAssertEqual(now.strokes, 0)
        XCTAssertFalse(now.undo)
    }

    private func assertNothing() throws {
        let now = try status()
        XCTAssertEqual(now.strokes, 0)
        XCTAssertFalse(now.undo)
        XCTAssertFalse(now.down)
    }

    /// A finger from `from`, `dx`/`dy` over `duration` seconds, landing at `start`.
    private func finger(
        _ from: CGPoint, _ dx: Double, _ dy: Double, start: Double = 0, duration: Double
    ) -> [[NSNumber]] {
        let steps = max(2, Int(duration * 30))
        return (0...steps).map { i in
            let u = Double(i) / Double(steps)
            return [from.x + dx * u, from.y + dy * u, start + duration * u].map { NSNumber(value: $0) }
        }
    }

    private func touch(_ fingers: [[[NSNumber]]], whileDown: (() -> Void)? = nil) {
        let done = expectation(description: "touches")
        // Called off the main thread.
        Touches.perform(fingers) { @Sendable error in
            XCTAssertNil(error)
            done.fulfill()
        }
        whileDown?()
        wait(for: [done], timeout: 30)
    }

    private let a = CGPoint(x: 200, y: 400)
    private let b = CGPoint(x: 500, y: 600)

    func testFingerDrag() throws {
        launch()
        touch([finger(a, 250, 100, duration: 0.6)])
        try assertOneStrokeOneStep()
    }

    func testTwoFingerPan() throws {
        launch()
        let before = try status()
        touch([finger(a, 0, -200, duration: 0.5), finger(b, 0, -200, duration: 0.5)])
        try assertNothing()
        XCTAssertGreaterThan(try status().y, before.y + 50)
    }

    func testPinch() throws {
        launch()
        let before = try status()
        touch([finger(a, -100, -80, duration: 0.6), finger(b, 150, 100, duration: 0.6)])
        try assertNothing()
        XCTAssertGreaterThan(try status().zoom, before.zoom * 1.2)
    }

    func testTwoFingerTap() throws {
        launch()
        touch([finger(a, 0, 0, duration: 0.1), finger(b, 0, 0, duration: 0.1)])
        try assertNothing()
    }

    /// The first finger of a two finger tap drew a little already: discarded.
    func testSecondFingerEarlyInAStroke() throws {
        launch()
        touch([finger(a, 20, 10, duration: 0.3), finger(b, 0, 0, start: 0.15, duration: 0.1)])
        try assertNothing()
    }

    /// A long stroke is ink, a second finger ends it and it stays.
    func testSecondFingerLateInAStroke() throws {
        launch()
        let before = try status()
        touch([finger(a, 300, 50, duration: 1.5), finger(b, 0, 0, start: 1.2, duration: 0.1)])
        // The view must not jump by the length of the stroke: what follows the second finger is 60 points
        // of the first one, and the glide after it.
        XCTAssertLessThan(abs(try status().x - before.x), 200)
        try assertOneStrokeOneStep()
    }

    /// Another app comes to the front, as with the Home button or a notification: XCUITest cannot press
    /// Home while it holds a finger down.
    func testBackgroundDuringAStroke() throws {
        launch()
        touch([finger(a, 300, 100, duration: 4)]) {
            sleep(2)
            XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        }
        sleep(1)
        app.activate()
        XCTAssert(try status().midStroke)
        try assertOneStrokeOneStep()
    }

    func testRotationDuringAStroke() throws {
        launch()
        let before = try status()
        touch([finger(a, 300, 100, duration: 4)]) {
            sleep(1)
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        let after = try status()
        XCTAssertNotEqual(after.width, before.width)
        XCTAssert(after.midStroke)
        try assertOneStrokeOneStep()
        XCUIDevice.shared.orientation = .portrait
    }

    func testCanvasNarrowedDuringAStroke() throws {
        launch(["--shrink-after", "1"])
        let before = try status()
        touch([finger(a, 300, 100, duration: 3)])
        let after = try status()
        XCTAssert(after.midStroke)
        XCTAssertLessThan(after.width, before.width)
        try assertOneStrokeOneStep()
    }

    func testSheetDuringAStroke() throws {
        launch(["--sheet-after", "1"])
        touch([finger(a, 300, 100, duration: 3)])
        XCTAssert(app.buttons["close"].waitForExistence(timeout: 5))
        app.buttons["close"].tap()
        XCTAssert(try status().midStroke)
        try assertOneStrokeOneStep()
    }

    /// The system takes the finger for its home gesture: a swipe up from the bottom edge. Short of the
    /// rule's 50 points it would be discarded, this far it is reported.
    func testSystemGestureFromTheBottomEdge() throws {
        launch()
        let screen = app.windows.firstMatch.frame.size
        touch([finger(CGPoint(x: screen.width / 2, y: screen.height - 2), 0, -500, duration: 0.3)])
        sleep(1)
        app.activate()
        let now = try status()
        XCTAssertFalse(now.down)
        XCTAssertLessThanOrEqual(now.strokes, 1)
        XCTAssertEqual(now.undo, now.strokes == 1)
    }
}
