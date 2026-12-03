import XCTest

final class PatientConnectedUITests: XCTestCase {
  @MainActor
  func testRealScheduleEarlyCompletion() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    // The connected runner supplies only real emulator connection/auth inputs.
    // No plan, dose event, response, or fake notification is injected here.
    let environment = ProcessInfo.processInfo.environment
    guard let arguments = environment["MEDINAG_PATIENT_LAUNCH_ARGUMENTS"],
      let data = arguments.data(using: .utf8),
      let decoded = try JSONSerialization.jsonObject(with: data) as? [String] else {
      throw XCTSkip("Run through the real Firebase/web connected story runner.")
    }
    app.launchArguments = decoded
    app.launch()
    XCTAssertTrue(app.buttons["google-sign-in"].waitForExistence(timeout: 2))
    app.buttons["google-sign-in"].tap()
    let follow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "follow-plan-")).firstMatch
    try capturePreparationIfVisible(app, next: follow, name: "Sign-in schedule discovery")
    XCTAssertTrue(follow.waitForExistence(timeout: 2))
    follow.tap()
    try capturePreparationIfVisible(app, next: app.buttons["enable-alarms"], name: "Server schedule preparation")
    XCTAssertTrue(app.buttons["enable-alarms"].waitForExistence(timeout: 2))
    app.buttons["enable-alarms"].tap()
    let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
    XCTAssertTrue(allow.waitForExistence(timeout: 2))
    allow.tap()
    XCTAssertTrue(app.buttons["response-yes-i-did"].waitForExistence(timeout: 2))
    XCTAssertFalse(app.buttons["response-yes-i-will"].exists, "An early dose can only be completed, not snoozed.")
    app.buttons["response-yes-i-did"].tap()
    XCTAssertTrue(app.otherElements["next-dose-screen"].waitForExistence(timeout: 2))
    XCTAssertFalse(app.buttons["response-yes-i-did"].exists)
    app.terminate()
    app.launch()
    XCTAssertTrue(app.otherElements["next-dose-screen"].waitForExistence(timeout: 2))
  }

  @MainActor
  private func capturePreparationIfVisible(_ app: XCUIApplication, next: XCUIElement, name: String) throws {
    // A real operation may expose progress before its result (E2E_GUIDE §6).
    // Verify that immediate feedback, capture it if still visible, then let
    // the caller give the NEXT state its own unchanged two-second deadline.
    // Never retry a timed-out result assertion or insert a settling delay.
    let progress = app.activityIndicators["Preparing your schedule…"]
    let feedback = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
      progress.exists || next.exists
    }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [feedback], timeout: 2), .completed)
    if progress.exists {
      let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
      attachment.name = name
      attachment.lifetime = .keepAlways
      add(attachment)
    }
  }
}
