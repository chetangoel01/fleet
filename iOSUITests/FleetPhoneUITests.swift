// End to end, against the real helpers on the tailnet: add Macs in the editor, read the overview,
// open a Mac's page, and keep m5-macbook awake and let it go again, from its card and from its page,
// which leaves it as it was. Run from a Mac on the tailnet (the simulator uses the Mac's network), in Fleet's own
// simulator, never a shared one:
//
//   TEST_RUNNER_FLEET_TAILNET=tail1234.ts.net xcodebuild test -project Fleet.xcodeproj -scheme FleetPhone -destination 'platform=iOS Simulator,name=Fleet iPhone 17' -resultBundlePath build/phone-e2e.xcresult
//
// With FLEET_TAILNET (your tailnet's MagicDNS suffix) m1-server is added by its full name, as on a phone
// whose DNS goes through Tailscale; without it, by its bare name.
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
        let server = ProcessInfo.processInfo.environment["FLEET_TAILNET"].map { "m1-server.\($0)" } ?? "m1-server"
        for name in [server, "m5-macbook", "mini", "fleet-test-nowhere"] { add(name) }
        for name in [server, "fleet-test-nowhere"] {
            // A tap on the row's name does nothing; the switch is at its right end.
            let always = app.switches[name]
            always.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            XCTAssertEqual(always.value as? String, "1")
        }
        keep("editor")
        app.navigationBars.buttons["Done"].tap()        // the keyboard has a Done key too

        // Both awake Macs answer with a CPU figure; mini, offline, says so once its 6-second wait is up.
        // Cards by their identifier: a row for a stopped container names its Mac too, and comes first.
        let m1 = app.buttons["m1-server"]
        XCTAssertTrue(m1.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'CPU'")).firstMatch.waitForExistence(timeout: 10))
        // Said once, on its own card.
        let nowhere = app.buttons["fleet-test-nowhere"]
        XCTAssertTrue(nowhere.staticTexts["Not answering"].waitForExistence(timeout: 10))
        _ = app.staticTexts["Not answering"].waitForExistence(timeout: 10)
        keep("overview")

        // A long press on a card offers its actions.
        m1.press(forDuration: 1)
        let copy = app.buttons["Copy Address"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        keep("card menu")
        copy.tap()

        m1.tap()
        XCTAssertTrue(app.staticTexts["Battery"].waitForExistence(timeout: 5))
        keep("m1-server")
        let syncthing = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Syncthing'")).firstMatch
        for _ in 0..<6 where !syncthing.isHittable { app.swipeUp() }
        XCTAssertTrue(syncthing.isHittable, "m1-server must run Syncthing and a helper that reports it")
        keep("m1-server, further down")
        // A running container opens in Safari at its address on the tailnet.
        let service = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'audiobookshelf'")).firstMatch
        for _ in 0..<8 where !service.isHittable { app.swipeUp() }
        XCTAssertTrue(service.isHittable, "m1-server's audiobookshelf container must be running to be opened")
        service.tap()
        XCTAssertTrue(XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").wait(for: .runningForeground, timeout: 10))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        // Back to the first screen: a tap while the app is still coming forward is lost, so it is made again.
        for _ in 0..<3 where !m1.waitForExistence(timeout: 3) { app.navigationBars.buttons.firstMatch.tap() }
        XCTAssertTrue(m1.waitForExistence(timeout: 5))

        // A Mac that does not answer opens to why, with Try Again.
        for _ in 0..<4 where !nowhere.isHittable { app.swipeUp() }
        nowhere.tap()
        XCTAssertTrue(app.buttons["Try Again"].waitForExistence(timeout: 5))
        keep("not answering")
        app.navigationBars.buttons.firstMatch.tap()
        app.swipeDown()

        // One tap on the card's cup holds the Mac, and one more lets it go; neither opens its page.
        let cup = app.buttons["awake m5-macbook"]
        XCTAssertTrue(cup.waitForExistence(timeout: 5))
        XCTAssertEqual(cup.label, "Keep awake", "m5-macbook must not be held awake by Fleet when the test starts")
        // Whatever happens next, m5-macbook is let go at the end, as the window's Stop would.
        addTeardownBlock {
            var request = URLRequest(url: URL(string: "http://m5-macbook:4791/awake/off")!)
            request.httpMethod = "POST"
            request.setValue("1", forHTTPHeaderField: "X-Fleet")
            _ = try? await URLSession.shared.data(for: request)
        }
        cup.tap()
        XCTAssertTrue(cup.wait(for: \.label, toEqual: "Kept awake", timeout: 10))
        XCTAssertTrue(cup.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        keep("m5-macbook held from its card")
        cup.tap()
        XCTAssertTrue(cup.wait(for: \.label, toEqual: "Keep awake", timeout: 10))
        XCTAssertTrue(cup.wait(for: \.isEnabled, toEqual: true, timeout: 10))

        app.buttons["m5-macbook"].tap()
        let keepAwake = app.buttons["Keep awake"]
        XCTAssertTrue(keepAwake.waitForExistence(timeout: 5))
        keepAwake.tap()
        app.buttons["Keep Awake for 2 Hours"].tap()
        let kept = app.buttons["Kept awake"]
        XCTAssertTrue(kept.waitForExistence(timeout: 10))
        // It turns at once, and can be pressed again once the helper has answered.
        XCTAssertTrue(kept.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        kept.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Until'")).firstMatch.waitForExistence(timeout: 5))
        keep("m5-macbook held")
        app.buttons["Stop Keeping Awake"].tap()
        XCTAssertTrue(keepAwake.waitForExistence(timeout: 10))
        XCTAssertTrue(keepAwake.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        keep("m5-macbook let go")

    }

    /// The Raspberry Pi's card and page, against the watcher at TEST_RUNNER_FLEET_PI (its address, answering on port
    /// 4791), with m1-server, m5-macbook and mini above it. Changes nothing anywhere. Skipped without the address:
    ///
    ///   TEST_RUNNER_FLEET_PI=100.x.y.z xcodebuild test -project Fleet.xcodeproj -scheme FleetPhone -destination 'platform=iOS Simulator,name=Fleet iPhone 17' -only-testing:FleetPhoneUITests/FleetPhoneUITests/testRaspberryPi -resultBundlePath build/pi.xcresult
    func testRaspberryPi() throws {
        guard let pi = ProcessInfo.processInfo.environment["FLEET_PI"], !pi.isEmpty else { throw XCTSkip("FLEET_PI is not set") }
        continueAfterFailure = false
        let server = ProcessInfo.processInfo.environment["FLEET_TAILNET"].map { "m1-server.\($0)" } ?? "m1-server"
        let macs: [[String: Any]] = [["name": server, "alwaysOn": true], ["name": "mini", "alwaysOn": false],
                                     ["name": "m5-macbook", "alwaysOn": false],
                                     ["name": pi, "alwaysOn": false, "watcher": true, "title": "Raspberry Pi"]]
        // The Macs for this run only, in the argument domain, which is never saved.
        let data = try JSONSerialization.data(withJSONObject: macs)
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launch()

        let card = app.buttons["Raspberry Pi"]
        XCTAssertTrue(card.waitForExistence(timeout: 15), "the watcher at \(pi) must answer")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'CPU'")).firstMatch.waitForExistence(timeout: 10))
        sleep(2)        // the Macs' pictures
        keep("overview")
        // Up until the whole card shows: one cut off at the bottom already counts as hittable.
        for _ in 0..<4 where card.frame.maxY > app.windows.firstMatch.frame.maxY - 40 { app.swipeUp() }
        keep("pi card")
        card.press(forDuration: 1)
        let copy = app.buttons["Copy Address"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        keep("pi card menu")
        copy.tap()

        card.tap()
        XCTAssertTrue(app.staticTexts["Storage"].waitForExistence(timeout: 5))
        keep("pi page")
        for step in 1...3 {
            app.swipeUp()
            keep("pi page \(step + 1)")
        }
    }

    private func add(_ name: String) {
        let field = app.textFields["Tailscale address or name"]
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
