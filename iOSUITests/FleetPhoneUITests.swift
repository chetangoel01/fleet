// End to end, against the real helpers on the tailnet: add Macs in the editor, read the overview,
// open a Mac's page, and keep m5-macbook awake for two hours and let it go again, which leaves it as
// it was. Run from a Mac on the tailnet (the simulator uses the Mac's network):
//
//   xcodebuild test -project Fleet.xcodeproj -scheme FleetPhone -destination 'platform=iOS Simulator,name=iPhone 17' -resultBundlePath build/phone-e2e.xcresult
//
// Each step keeps a screenshot in the result bundle; `xcrun xcresulttool export attachments --path
// build/phone-e2e.xcresult --output-path DIR` writes them out.

import XCTest

@MainActor
final class FleetPhoneUITests: XCTestCase {
    let app = XCUIApplication()

    func testAddMacsReadThemAndKeepOneAwake() throws {
        continueAfterFailure = false
        // An empty list of Macs for this run only (the argument domain is never saved), so it starts on the empty screen.
        app.launchArguments = ["-macs", "<5b5d>"]
        app.launch()
        XCTAssertTrue(app.staticTexts["No Macs"].waitForExistence(timeout: 5))
        keep("empty")

        app.buttons["Add a Mac"].tap()
        // fleet-test-nowhere is no Mac at all: marked always on, it has to be reported as not answering.
        for name in ["m1-server", "m5-macbook", "mini", "fleet-test-nowhere"] { add(name) }
        for name in ["m1-server", "fleet-test-nowhere"] {
            // A tap on the row's name does nothing; the switch is at its right end.
            let always = app.switches[name]
            always.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            XCTAssertEqual(always.value as? String, "1")
        }
        keep("editor")
        app.navigationBars.buttons["Done"].tap()        // the keyboard has a Done key too

        // Both awake Macs answer with a CPU ring; mini, offline, says so once its 6-second wait is up.
        let m1 = app.buttons.containing(.staticText, identifier: "m1-server").firstMatch
        XCTAssertTrue(m1.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'CPU'")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["fleet-test-nowhere"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["not answering"].waitForExistence(timeout: 10))      // its row under Needs attention
        _ = app.staticTexts["Not answering"].waitForExistence(timeout: 10)
        keep("overview")

        // A running container opens in Safari at its address on the tailnet.
        let service = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'audiobookshelf'")).firstMatch
        for _ in 0..<8 where !service.isHittable { app.swipeUp() }
        XCTAssertTrue(service.isHittable, "m1-server's audiobookshelf container must be running to be opened")
        service.tap()
        XCTAssertTrue(XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").wait(for: .runningForeground, timeout: 10))
        app.activate()
        app.swipeDown(); app.swipeDown()

        m1.tap()
        XCTAssertTrue(app.staticTexts["Battery"].waitForExistence(timeout: 5))
        keep("m1-server")
        app.swipeUp()
        keep("m1-server, further down")
        app.navigationBars.buttons.firstMatch.tap()

        app.buttons.containing(.staticText, identifier: "m5-macbook").firstMatch.tap()
        let keepAwake = app.buttons["Keep awake"]
        XCTAssertTrue(keepAwake.waitForExistence(timeout: 5), "m5-macbook must not be held awake by Fleet when the test starts")
        // Whatever happens next, m5-macbook is let go at the end, as the window's Stop would.
        addTeardownBlock {
            var request = URLRequest(url: URL(string: "http://m5-macbook:4791/awake/off")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Fleet")
            _ = try? await URLSession.shared.data(for: request)
        }
        keepAwake.tap()
        app.buttons["Keep Awake for 2 Hours"].tap()
        let stop = app.buttons["Stop keeping awake"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        keep("m5-macbook held")
        stop.tap()
        XCTAssertTrue(keepAwake.waitForExistence(timeout: 10))
        keep("m5-macbook let go")
    }

    private func add(_ name: String) {
        let field = app.textFields["m1-server"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        app.buttons["Add"].tap()
        XCTAssertTrue(app.switches[name].waitForExistence(timeout: 5))
    }

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
