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

        // Back closes the document and shows the launch view; opening it again has the stroke.
        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(app.buttons["Create Document"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Test Stroke"].exists)
        app.terminate()
        app.launchArguments.removeAll { $0 == "-mnoteReset" }
        app.launch()
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        expect(status, contains: "strokes=1 ")

        // Leaving the app and killing it keeps the stroke.
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launchArguments.removeAll { $0 == "-mnoteReset" }
        app.launch()
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        expect(status, contains: "strokes=1 ")
    }

    /// The system's own back button must not take away the only copy of ink.
    @MainActor
    func testBackWithNowhereToKeepTheInk() {
        let app = XCUIApplication()
        app.launchArguments =
            Self.isolated + [
                "-mnoteShowQuestions", "-mnoteScript",
                "remove g; mkdir g; new; draw 7; saveAs g/b.rnote; close; new; draw 1; "
                    + "saveAs g/a.rnote; draw 3; external g/a.rnote g/b.rnote write; sleep 3; "
                    + "lockDrafts 1; draw 1; sleep 90; lockDrafts 0",
            ]
        app.launch()
        let conflict = app.alerts.element(
            matching: NSPredicate(format: "label CONTAINS 'changed by another'"))
        XCTAssertTrue(conflict.waitForExistence(timeout: 40))
        conflict.buttons["Cancel"].tap()
        sleep(3)
        let status = app.staticTexts["status"]
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        attach(app, "before back")
        back.tap()
        let unsecured = app.alerts.element(
            matching: NSPredicate(format: "label CONTAINS 'could not be saved'"))
        XCTAssertTrue(unsecured.waitForExistence(timeout: 20), app.debugDescription)
        attach(app, "refused")
        unsecured.buttons["Keep Open"].firstMatch.tap()
        sleep(2)
        attach(app, "kept open")
        // Still on screen, not behind the launch view.
        XCTAssertTrue(app.buttons["Test Stroke"].isHittable)
        XCTAssertFalse(app.buttons["Create Document"].isHittable)
        expect(status, contains: "strokes=5 ")
    }

    @MainActor
    func testTitleMenuHasDuplicateAndRevert() {
        let app = XCUIApplication()
        let name = "menu-\(UUID().uuidString)"
        app.launchArguments = Self.isolated + ["-mnoteOpen", name + ".rnote"]
        app.launch()
        XCTAssertTrue(app.buttons["Test Stroke"].waitForExistence(timeout: 30))
        app.navigationBars.buttons[name + ", Actions Menu"].tap()
        XCTAssertTrue(app.buttons["Duplicate"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["Revert"].exists)
        attach(app, "title menu")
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
