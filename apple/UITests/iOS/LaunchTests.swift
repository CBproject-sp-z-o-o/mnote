import XCTest

/// The parts only a real tap can show: the launch experience and the editor's controls.
/// The data safety gates are in `UITests/scripts/gate.sh`.
final class LaunchTests: XCTestCase {
    /// Settings and drafts of their own, emptied at the start, whatever other runs left.
    private static let isolated = [
        "-mnoteTesting", "-mnoteRecover", "no", "-mnoteIsolated", "-mnoteReset",
    ]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testCreateDocumentFromLaunchView() {
        let app = XCUIApplication()
        app.launchArguments = Self.isolated
        app.launch()
        let create = app.buttons["Create Document"]
        XCTAssertTrue(create.waitForExistence(timeout: 20))
        attach(app, "launch")
        create.tap()
        XCTAssertTrue(app.buttons["Test Stroke"].waitForExistence(timeout: 30))
        // Not "Untitled" and an identifier.
        let title = NSPredicate(format: "identifier MATCHES %@", "Untitled( [0-9]+)?")
        XCTAssertTrue(app.navigationBars.matching(title).firstMatch.waitForExistence(timeout: 10))
        attach(app, "new document")

        // And again, with that name taken.
        app.terminate()
        app.launchArguments.removeAll { $0 == "-mnoteReset" }
        app.launch()
        XCTAssertTrue(create.waitForExistence(timeout: 20))
        create.tap()
        XCTAssertTrue(app.buttons["Test Stroke"].waitForExistence(timeout: 30))
    }

    @MainActor
    func testDrawUndoRedo() {
        let app = XCUIApplication()
        let name = "ui-\(UUID().uuidString).rnote"
        app.launchArguments = Self.isolated + ["-mnoteOpen", name]
        app.launch()
        let status = app.staticTexts["status"]
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        app.buttons["Test Stroke"].tap()
        expect(status, contains: "strokes=1 ")
        app.buttons["Undo"].firstMatch.tap()
        expect(status, contains: "strokes=0 ")
        app.buttons["Redo"].firstMatch.tap()
        expect(status, contains: "strokes=1 ")
        attach(app, "drawn")

        // Leaving the app and killing it keeps the stroke.
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launchArguments.removeAll { $0 == "-mnoteReset" }
        app.launch()
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        expect(status, contains: "strokes=1 ")
    }

    @MainActor
    private func expect(_ element: XCUIElement, contains text: String) {
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: 15), .completed,
            "status: \(element.label)")
    }
}
