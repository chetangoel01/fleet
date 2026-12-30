import XCTest

/// Scratch, never committed: the App Store pictures of Terminal, Files and Screen, against a made-up Mac, "studio", whose
/// SSH, screen and helper are stand-ins on this Mac's loopback (start.sh). STORE_DIR is their folder, STORE_USER the
/// account the stand-in sshd lets in.
@MainActor
final class StoreShots: XCTestCase {
    let app = XCUIApplication()
    let env = ProcessInfo.processInfo.environment

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func back() {
        let button = app.navigationBars.buttons.firstMatch
        if button.waitForExistence(timeout: 3) { button.tap() }
        sleep(1)
    }

    private func clear(_ field: XCUIElement) {
        field.tap()
        if let value = field.value as? String, !value.isEmpty, value != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count + 2))
        }
    }

    private func row(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }

    /// The sign-in form, filled for `user`, with the stand-ins' ports; the key it shows goes into authorized_keys.
    private func fillSignIn(user: String, dir: URL, saveKey: Bool) throws {
        let name = app.textFields["user"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        clear(name)
        name.typeText(user)
        let password = app.secureTextFields["password"]
        password.tap()
        password.typeText("stand-in")
        for (field, port) in [("ssh-port", "2222"), ("screen-port", "5959")] {
            let input = app.textFields[field]
            for _ in 0..<4 where !input.isHittable { app.swipeUp() }
            input.tap()
            sleep(1)
            input.typeText(port)
        }
        if saveKey {
            let key = app.staticTexts["phone-key"]
            XCTAssertTrue(key.waitForExistence(timeout: 5))
            try (key.label + "\n").write(to: dir.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)
        }
        app.navigationBars.buttons["Save"].tap()
    }

    func testStoreShots() throws {
        continueAfterFailure = true
        XCUIDevice.shared.appearance = .light
        let dir = URL(fileURLWithPath: env["STORE_DIR"]!)
        let user = env["STORE_USER"]!
        let macs = #"[{"name":"127.0.0.1","alwaysOn":true,"title":"studio"}]"#
        let hex = "<" + Data(macs.utf8).map { String(format: "%02x", $0) }.joined() + ">"
        app.launchArguments = ["-macs", hex, "-faceIDLock", "NO", "-helperPort", "4796"]
        app.launch()

        let card = app.buttons["127.0.0.1"]
        XCTAssertTrue(card.waitForExistence(timeout: 20))
        sleep(4)
        keep("overview")
        card.tap()
        let terminal = app.buttons["remote-terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 15))
        sleep(3)

        // Signed in by an earlier run, which the simulator's Keychain keeps: sign out first.
        terminal.tap()
        if !app.textFields["user"].waitForExistence(timeout: 5) {
            back()
            terminal.press(forDuration: 1.2)
            app.buttons["Sign-In Details…"].tap()
            let forget = app.buttons["Forget SSH Identity"], out = app.buttons["Sign Out"]
            for _ in 0..<5 where !(out.exists && out.isHittable) { app.swipeUp() }
            if forget.exists { forget.tap() }
            out.tap()
            XCTAssertTrue(terminal.waitForExistence(timeout: 5))
            terminal.tap()
        }
        try fillSignIn(user: user, dir: dir, saveKey: true)

        let trust = app.alerts.buttons["Trust"]
        XCTAssertTrue(trust.waitForExistence(timeout: 20))
        trust.tap()
        sleep(4)
        for command in ["ls", "cd Projects/photo-site", "git log --oneline", "ls"] {
            app.typeText(command + "\n")
            sleep(2)
        }
        sleep(2)
        keep("terminal")
        // Without the keyboard: the More menu has no Hide; a swipe down on the terminal may close it.
        app.swipeDown()
        sleep(2)
        keep("terminal-2")
        back()

        // Files: home, the site's folder, and a file of code.
        app.buttons["remote-files"].tap()
        XCTAssertTrue(row("Projects").waitForExistence(timeout: 15))
        sleep(2)
        keep("files-home")
        row("Projects").tap()
        XCTAssertTrue(row("photo-site").waitForExistence(timeout: 10))
        row("photo-site").tap()
        XCTAssertTrue(row("gallery.js").waitForExistence(timeout: 10))
        sleep(2)
        keep("files")
        row("gallery.js").tap()
        sleep(4)
        keep("code")
        if app.buttons["Close"].exists { app.buttons["Close"].tap() } else { app.swipeDown() }
        sleep(1)
        row("photos").tap()
        sleep(4)
        keep("photos")
        app.buttons["path-~"].tap()
        sleep(1)
        back()

        // The screen, upright and turned.
        app.buttons["remote-screen"].tap()
        sleep(8)
        keep("screen")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(5)
        keep("screen-wide")
        XCUIDevice.shared.orientation = .portrait
        sleep(3)
        if app.buttons["Done"].exists { app.buttons["Done"].tap() }
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))

        // The page, with the sign-in named for the made-up account (the stand-in lets in only this Mac's own).
        terminal.press(forDuration: 1.2)
        app.buttons["Sign-In Details…"].tap()
        let name = app.textFields["user"]
        if name.waitForExistence(timeout: 5) {
            clear(name)
            name.typeText("alex")
            app.navigationBars.buttons["Save"].tap()
            sleep(2)
            // Save may go on to the Terminal it was asked from.
            if !terminal.exists { back() }
        }
        app.swipeDown()
        sleep(4)
        keep("page")
        app.swipeUp()
        sleep(1)
        keep("page-2")
    }
}
