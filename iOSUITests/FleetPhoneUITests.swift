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
        XCTAssertTrue(app.descendants(matching: .any)["first-run"].waitForExistence(timeout: 5))
        keep("empty")

        app.buttons["Add by Tailscale Address"].tap()
        // fleet-test-nowhere is no Mac at all: marked always on, it has to be reported as not answering.
        let server = ProcessInfo.processInfo.environment["FLEET_TAILNET"].map { "m1-server.\($0)" } ?? "m1-server"
        for name in [server, "m5-macbook", "mini", "fleet-test-nowhere"] { add(name) }
        for name in [server, "fleet-test-nowhere"] {
            // The bell at the row's end. Fleet may have turned it on already, from the computer's first answer.
            let always = app.switches[name]
            for _ in 0..<4 where !always.isHittable { app.swipeDown() }
            if always.value as? String != "1" { always.tap() }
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

    /// Terminal, Files and Screen Sharing on a Mac's page, against the stand-ins that remote-test-servers.sh starts in the
    /// folder TEST_RUNNER_FLEET_REMOTE, on this Mac's loopback, which the simulator shares: its own sshd on 127.0.0.1:2222,
    /// taking keys only, and a screen on 5959. Neither the Mac's Remote Login nor its Screen Sharing is used. The Mac is
    /// added as 127.0.0.1, where no helper answers, so its page is the silent one, which has the tiles too. The test puts
    /// the simulator's key in the stand-in's authorized_keys, runs a command in the terminal, makes, opens and deletes
    /// files, and taps the screen. Skipped without the folder:
    ///
    ///   iOSUITests/remote-test-servers.sh start /tmp/fleet-remote-test
    ///   TEST_RUNNER_FLEET_REMOTE=/tmp/fleet-remote-test TEST_RUNNER_FLEET_USER=$USER xcodebuild test -project Fleet.xcodeproj -scheme FleetPhone -destination 'platform=iOS Simulator,name=Fleet iPhone 17' -only-testing:FleetPhoneUITests/FleetPhoneUITests/testRemoteAccess -resultBundlePath build/remote.xcresult
    ///   iOSUITests/remote-test-servers.sh stop /tmp/fleet-remote-test
    func testRemoteAccess() throws {
        try remoteAccess(at: "127.0.0.1")
    }

    /// testRemoteAccess across the tailnet, through Fleet's own Tailscale connection (iOS/Tailnet), against the same
    /// stand-ins started at this Mac's Tailscale address, TEST_RUNNER_FLEET_TAILNET_ADDRESS (`FLEET_LISTEN=… start`).
    /// The simulator's Fleet must have been signed in to Tailscale once, from its Macs sheet; it keeps the sign-in, under
    /// the device name it had then (a simulator's is best given with `-tailnetHost`, so it is not taken for the phone).
    /// The connections then come from that device's own Tailscale address, which the stand-in sshd's log shows, and not
    /// through this Mac's Tailscale app.
    func testTailnetRemoteAccess() throws {
        guard let address = ProcessInfo.processInfo.environment["FLEET_TAILNET_ADDRESS"] else {
            throw XCTSkip("FLEET_TAILNET_ADDRESS is not set")
        }
        // The helper is asked on a port where none answers, so the page is the silent one, as on the loopback, and no
        // helper vouches for the Mac's own SSH identity in place of the stand-in's.
        try remoteAccess(at: address, arguments: ["-helperPort", "4796"], viaTailnet: true)
    }

    private func remoteAccess(at address: String, arguments: [String] = [], viaTailnet: Bool = false) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let stand = environment["FLEET_REMOTE"], let user = environment["FLEET_USER"] else { throw XCTSkip("FLEET_REMOTE is not set") }
        let dir = URL(fileURLWithPath: stand)
        continueAfterFailure = false
        let data = try JSONSerialization.data(withJSONObject: [["name": address, "alwaysOn": false]])
        // Face ID before them is testRemoteLock's: off here, for this run only.
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-faceIDLock", "NO"] + arguments
        app.launch()
        if viaTailnet {
            // Signed in, or the connections would go this Mac's way and the test would prove nothing.
            app.buttons["Settings"].tap()
            openAccount()
            XCTAssertTrue(scrolledTo(app.descendants(matching: .any)["tailnet-name"], within: 20),
                          "the simulator's Fleet must be signed in to its own Tailscale")
            app.navigationBars.buttons["BackButton"].tap()
            app.navigationBars["Settings"].buttons["Done"].tap()
        }

        // The page of a Mac whose helper does not answer still has Terminal, Files and Screen.
        app.buttons[address].tap()
        let terminal = app.buttons["remote-terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["remote-reach"].waitForExistence(timeout: 10), "the page must say whether Remote Login answers")
        keep("silent page")

        // No login yet: the first tap asks for one. This iPhone's key goes into the stand-in's authorized_keys.
        terminal.tap()
        let name = app.textFields["user"]
        if !name.waitForExistence(timeout: 5) {
            // Signed in by an earlier run, which the simulator's Keychain keeps: forget the stand-in's identity and sign
            // out, from the tile's menu, and start again.
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(terminal.waitForExistence(timeout: 5))
            terminal.press(forDuration: 1.2)
            app.buttons["Sign-In Details…"].tap()
            XCTAssertTrue(app.navigationBars["Sign In to \(address)"].waitForExistence(timeout: 5))
            // At the form's end, which a list makes only once it is scrolled to.
            let forget = app.buttons["Forget SSH Identity"], out = app.buttons["Sign Out"]
            openAdvanced()
            for _ in 0..<5 where !(out.exists && out.isHittable) { app.swipeUp() }
            if forget.exists { forget.tap() }
            out.tap()
            XCTAssertTrue(terminal.waitForExistence(timeout: 5))
            terminal.tap()
            XCTAssertTrue(name.waitForExistence(timeout: 5))
        }
        name.tap()
        name.clearText()
        name.typeText(user)
        app.secureTextFields["password"].tap()
        app.secureTextFields["password"].typeText("stand-in")       // the screen's stand-in takes no password, but one is needed
        openAdvanced()
        for (field, port) in [("ssh-port", "2222"), ("screen-port", "5959")] {
            let input = app.textFields[field]
            for _ in 0..<4 where !input.isHittable { app.swipeUp() }
            input.tap()
            sleep(1)
            input.typeText(port)          // over the number, which the tap selects
            XCTAssertEqual(input.value as? String, port)
        }
        // The key's line rides on its Copy button, for VoiceOver.
        let key = app.buttons["copy-key"]
        for _ in 0..<4 where !key.exists { app.swipeDown() }
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        let line = try XCTUnwrap(key.value as? String)
        XCTAssertTrue(line.hasPrefix("ecdsa-sha2-nistp256 "), "the Copy button carries the key: \(line)")
        try (line + "\n").write(to: dir.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)
        keep("sign in")
        app.navigationBars.buttons["Save"].tap()

        // The first connection asks whether to trust the Mac's identity.
        let trust = app.alerts.buttons["Trust"]
        XCTAssertTrue(trust.waitForExistence(timeout: 20), "the stand-in sshd must answer on \(address):2222")
        keep("trust")
        trust.tap()
        let typed = dir.appendingPathComponent("typed.txt")
        try? FileManager.default.removeItem(at: typed)
        sleep(3)
        app.typeText("echo fleet-$((6*7)) > \(typed.path)\n")
        XCTAssertTrue(wait(for: typed) { (try? String(contentsOf: $0, encoding: .utf8)) == "fleet-42\n" }, "the command typed must have run")
        keep("terminal")
        app.navigationBars.buttons.firstMatch.tap()

        // Files: the stand-in's home, a folder in it, a text file opened in Fleet's sheet and a swipe to the next one,
        // Markdown, a folder made and deleted.
        app.buttons["remote-files"].tap()
        let hello = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'hello.txt'")).firstMatch
        XCTAssertTrue(hello.waitForExistence(timeout: 15))
        keep("files")
        hello.tap()
        let text = app.staticTexts["A file to read on the iPhone."]
        XCTAssertTrue(text.waitForExistence(timeout: 10), "the file's text must show")
        XCTAssertTrue(app.navigationBars["hello.txt"].exists)
        keep("text file")
        app.buttons["next-file"].tap()
        XCTAssertTrue(app.navigationBars["notes.md"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Notes"].waitForExistence(timeout: 10), "Markdown must show formatted")
        keep("markdown")
        app.buttons["Source"].tap()
        XCTAssertTrue(app.staticTexts["# Notes"].waitForExistence(timeout: 5))
        app.swipeRight()
        XCTAssertTrue(app.navigationBars["hello.txt"].waitForExistence(timeout: 5), "a swipe must go back to the last file")
        app.buttons["Find"].tap()
        app.textFields["find-field"].typeText("read")
        XCTAssertEqual(app.staticTexts["find-count"].label, "1 of 1")
        keep("find")
        app.buttons["Close"].tap()
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Folder'")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'inside.txt'")).firstMatch.waitForExistence(timeout: 10))
        keep("folder")
        // Back home through the path bar, not the back button.
        app.buttons["path-~"].tap()
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        app.buttons["Add"].tap()
        app.buttons["New Folder…"].tap()
        app.alerts.textFields.firstMatch.typeText("Made on iPhone")
        app.alerts.buttons["Save"].tap()
        let made = dir.appendingPathComponent("home/Made on iPhone")
        XCTAssertTrue(wait(for: made) { FileManager.default.fileExists(atPath: $0.path) }, "the new folder must be on the Mac")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Made on iPhone'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        keep("folder made")
        row.press(forDuration: 1)
        app.buttons["Delete…"].tap()
        app.buttons["Delete Folder and Everything in It"].tap()
        XCTAssertTrue(wait(for: made) { !FileManager.default.fileExists(atPath: $0.path) }, "the folder must be gone from the Mac")
        app.navigationBars.buttons.firstMatch.tap()

        // The screen: the stand-in's picture, and a tap that reaches it.
        let log = dir.appendingPathComponent("screen.log")
        app.buttons["remote-screen"].tap()
        XCTAssertTrue(wait(for: log) { ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").contains("update whole") }, "the screen must be asked for")
        sleep(4)
        keep("screen")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: log) { ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").contains("pointer ") }, "a tap must reach the screen")
        keep("screen tapped")
        app.buttons["Done"].tap()
        XCTAssertTrue(terminal.waitForExistence(timeout: 5), "Done must close the screen")
    }

    /// Face ID before Terminal, Files and Screen, against the stand-ins of testRemoteAccess, signed in by it. The
    /// simulator has no face to look at: `face-id-driver.sh` enrolls one and shows it, or another, when the test writes
    /// "match" or "nomatch" to FLEET_REMOTE's `face-id`. After testRemoteAccess, with the simulator booted:
    ///
    ///   iOSUITests/remote-test-servers.sh start /tmp/fleet-remote-test
    ///   iOSUITests/face-id-driver.sh start /tmp/fleet-remote-test UDID
    ///   TEST_RUNNER_FLEET_REMOTE=/tmp/fleet-remote-test TEST_RUNNER_FLEET_FACE_ID=1 xcodebuild test … -only-testing:FleetPhoneUITests/FleetPhoneUITests/testRemoteLock
    ///   iOSUITests/face-id-driver.sh stop /tmp/fleet-remote-test
    ///   iOSUITests/remote-test-servers.sh stop /tmp/fleet-remote-test
    ///
    /// The minute away before it asks again is 3 seconds here (`-lockGrace`).
    func testRemoteLock() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let stand = environment["FLEET_REMOTE"], environment["FLEET_FACE_ID"] != nil else { throw XCTSkip("FLEET_FACE_ID is not set") }
        let dir = URL(fileURLWithPath: stand)
        continueAfterFailure = false
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": false]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-lockGrace", "3"]
        app.launch()

        // On from the update, in Settings.
        app.buttons["Settings"].tap()
        let toggle = app.switches["face-id-lock"]
        for _ in 0..<4 where !toggle.exists { app.swipeUp() }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        if toggle.value as? String != "1" { toggle.switches.firstMatch.tap() }
        XCTAssertEqual(toggle.value as? String, "1", "Face ID must be on")
        keep("switch")
        app.navigationBars["Settings"].buttons["Done"].tap()

        // Files asks first; once unlocked, it opens without asking again.
        app.buttons["127.0.0.1"].tap()
        let files = app.buttons["remote-files"]
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        keep("locked")
        files.tap()
        face("match", in: dir)
        let hello = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'hello.txt'")).firstMatch
        if app.alerts.buttons["Trust"].waitForExistence(timeout: 3) { app.alerts.buttons["Trust"].tap() }
        if !hello.waitForExistence(timeout: 20) {
            keep("no files", screen: true)
            XCTFail("Files must open once Face ID matches")
            return
        }
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        files.tap()
        XCTAssertTrue(hello.waitForExistence(timeout: 15), "unlocked, Files must open without asking")

        // Away for less than the time: back as it was.
        XCUIDevice.shared.press(.home)
        sleep(1)
        app.activate()
        XCTAssertTrue(hello.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["unlock"].exists, "a short time away must not lock")

        // Away for longer: the cover, which asks by itself.
        XCUIDevice.shared.press(.home)
        sleep(5)
        app.activate()
        face("match", in: dir, keep: "cover")
        XCTAssertTrue(hittable(hello), "Face ID must take the cover away, and the files must be as they were")

        // Away again, and Face ID fails: the cover stays, and closes Files.
        XCUIDevice.shared.press(.home)
        sleep(5)
        app.activate()
        face("nomatch", in: dir)
        sleep(2)
        // Then the system offers Try Face ID Again and Cancel, and Cancel it is.
        keep("wrong face", screen: true)
        let cancels = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons.matching(NSPredicate(format: "label == 'Cancel'"))
        XCTAssertTrue(cancels.firstMatch.waitForExistence(timeout: 5), "a wrong face must offer Cancel")
        guard let cancel = cancels.allElementsBoundByIndex.first(where: { $0.isHittable }) else { return XCTFail("no Cancel to tap") }
        cancel.tap()
        let close = app.buttons["close-remote"]
        if !close.waitForExistence(timeout: 10) {
            keep("no close", screen: true)
            return XCTFail("the cover must offer Close once Face ID is cancelled")
        }
        keep("cover in front", screen: true)
        close.tap()
        XCTAssertTrue(files.waitForExistence(timeout: 10), "Close must go back to the Mac's page")
        XCTAssertFalse(hello.exists)
    }

    /// Once the system's Face ID shows, has `iOSUITests/face-id-driver.sh` show it the enrolled face ("match") or
    /// another ("nomatch").
    private func face(_ answer: String, in dir: URL, keep shot: String? = nil) {
        XCTAssertTrue(XCUIApplication(bundleIdentifier: "com.apple.springboard").staticTexts["Face ID"].waitForExistence(timeout: 10),
                      "Face ID must ask")
        if let shot { keep(shot, screen: true) }
        let file = dir.appendingPathComponent("face-id")
        try? answer.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(wait(for: file) { !FileManager.default.fileExists(atPath: $0.path) }, "the driver must answer Face ID")
        sleep(1)
    }

    /// Setting up with the Mac's helper, against a scratch helper on 127.0.0.1:4796 that names the stand-in sshd's host key
    /// and its authorized_keys and answers "Allow this iPhone?" itself (`--allow-answer yes`), with a scratch key:
    /// no password typed for Terminal, no question about the Mac's identity, and the password asked by Screen alone.
    /// Pairing over the home network, with the scratch helper of `iOSUITests/remote-test-servers.sh start DIR FLEETD`
    /// (TEST_RUNNER_FLEET_REMOTE=DIR) answering as on the home network at 127.0.0.1:4798, which the app is given in place of
    /// Bonjour: the first screen lists it; the six digits shown are the ones the helper asked with; once it says Allow, its
    /// card takes commands with the key this iPhone made for it; deleted here, the helper forgets this iPhone.
    func testWiFiPairing() throws {
        guard let stand = ProcessInfo.processInfo.environment["FLEET_REMOTE"] else { throw XCTSkip("FLEET_REMOTE is not set") }
        let dir = URL(fileURLWithPath: stand)
        let phones = { ((try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("phones.json")))) as? [Any])?.count ?? 0 }
        continueAfterFailure = false
        // No login kept from another test: testRemoteSetup saves one for 127.0.0.1, which this computer is too.
        app.launchArguments = ["-macs", "<5b5d>", "-nearbyHelper", "127.0.0.1:4798", "-faceIDLock", "NO", "-nearbyAsked", "NO", "-forgetLogins", "YES"]
        app.launch()

        // The first screen looks only once asked to, so iOS's question about the local network follows the tap.
        let find = app.buttons["find-computers"]
        XCTAssertTrue(find.waitForExistence(timeout: 10), "the first screen must wait for Find Computers")
        XCTAssertFalse(app.buttons["nearby scratch-mac"].exists, "nothing may be looked for before the tap")
        keep("first run, before looking")
        find.tap()
        let row = app.buttons["nearby scratch-mac"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the first screen must list the computer on this Wi‑Fi")
        XCTAssertTrue(app.buttons["send-fleet"].exists, "the first screen must offer to send Fleet to a computer")
        keep("first run")
        row.tap()
        let digits = app.staticTexts["pair-digits"]
        XCTAssertTrue(digits.waitForExistence(timeout: 10), "the pairing must reach the scratch helper on 127.0.0.1:4798")
        keep("six digits")
        let shown = digits.label
        let log = try String(contentsOf: dir.appendingPathComponent("helper.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("(\(shown.prefix(3)) \(shown.suffix(3)))"), "the helper must ask with the digits this iPhone shows, \(shown)")
        XCTAssertTrue(app.staticTexts["pair-added"].waitForExistence(timeout: 15))
        keep("added")

        // Its card, with the power button that only a helper taking this iPhone's key gives.
        let power = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'power '")).firstMatch
        XCTAssertTrue(power.waitForExistence(timeout: 20), "the paired helper must answer with the key made for it")
        let name = String(power.identifier.dropFirst("power ".count))
        keep("card")
        XCTAssertEqual(phones(), 1)

        // What is left to set up on it, above its card: Terminal & Files opens the setting up with its helper.
        let setup = app.descendants(matching: .any)["setup-remote"]
        XCTAssertTrue(setup.waitForExistence(timeout: 10), "a computer just paired must have its Finish setting up card")
        XCTAssertTrue(app.descendants(matching: .any)["setup-away"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["setup-screen"].exists, "a Mac's card must offer its Screen")
        keep("setup card")
        app.buttons["Terminal & Files Turn On"].tap()
        XCTAssertTrue(app.navigationBars["Set Up \(name)"].waitForExistence(timeout: 5), "Turn On must open the setting up with the helper")
        keep("setup sheet")
        app.navigationBars["Set Up \(name)"].buttons["Cancel"].tap()
        // Away from Home: this iPhone's half, then the computer's.
        app.buttons["Away from home Set Up"].tap()
        XCTAssertTrue(app.navigationBars["Away from Home"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["away-phone"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["away-computer"].exists)
        keep("away sheet")
        app.buttons["away-done"].tap()
        // Hidden from its menu, it goes.
        app.buttons["setup-more"].tap()
        app.buttons["Hide"].tap()
        XCTAssertTrue(setup.waitForNonExistence(timeout: 5), "Hide must take the card away")

        // Deleted in the sheet, it is told to forget this iPhone.
        app.buttons["Settings"].tap()
        let entry = app.descendants(matching: .any)["computer \(name)"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.swipeLeft()
        app.buttons["Delete"].tap()
        for _ in 0..<10 where phones() > 0 { sleep(1) }
        XCTAssertEqual(phones(), 0, "the helper must forget an iPhone that deleted it")
        keep("deleted")
    }

    /// A Mac whose Fleet has not opened pairing (0.4.12 on): the iPhone says where to open it, keeps trying, and gives up
    /// when told to, with nothing asked on the Mac. The scratch helper on 127.0.0.1:4803 (remote-test-servers.sh) has no
    /// pairing-open beside its key and nothing to answer its question.
    func testMacPairingClosed() throws {
        guard let stand = ProcessInfo.processInfo.environment["FLEET_REMOTE"] else { throw XCTSkip("FLEET_REMOTE is not set") }
        let dir = URL(fileURLWithPath: stand).appendingPathComponent("closed")
        continueAfterFailure = false
        app.launchArguments = ["-macs", "<5b5d>", "-nearbyHelper", "127.0.0.1:4803", "-faceIDLock", "NO", "-nearbyAsked", "YES"]
        app.launch()

        let row = app.buttons["nearby scratch-mac"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the first screen must list the computer on this Wi‑Fi")
        row.tap()
        let open = app.staticTexts["pair-open"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), "the iPhone must say where to open pairing")
        XCTAssertEqual(open.label, "Then click Pair iPhone at the top of its window.")
        XCTAssertTrue(app.staticTexts["Open Fleet on scratch-mac"].exists)
        XCTAssertFalse(app.staticTexts["pair-digits"].exists)
        sleep(5)    // it keeps asking, every 2 seconds
        keep("pairing closed")
        XCTAssertFalse(app.staticTexts["pair-digits"].exists, "no pairing may begin while it is closed")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(open.waitForNonExistence(timeout: 5))
        let log = (try? String(contentsOf: dir.appendingPathComponent("helper.log"), encoding: .utf8)) ?? ""
        XCTAssertFalse(log.contains("asking whether"), "nothing may be asked on the Mac")
    }

    func testRemoteSetup() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let stand = environment["FLEET_REMOTE"], let helperKey = environment["FLEET_HELPER_KEY"] else { throw XCTSkip("FLEET_REMOTE is not set") }
        let dir = URL(fileURLWithPath: stand)
        let allowed = dir.appendingPathComponent("authorized_keys")
        try "".write(to: allowed, atomically: true, encoding: .utf8)       // this iPhone not let in yet
        continueAfterFailure = false
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": false]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", "4796", "-faceIDLock", "NO"]
        app.launch()

        // The scratch helper's key, in place of any kept from an earlier run.
        putKey(helperKey)
        // The card takes the name the helper gives, this Mac's.
        let power = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'power '")).firstMatch
        XCTAssertTrue(power.waitForExistence(timeout: 20), "the scratch helper must answer on 127.0.0.1:4796 and take the key")
        let name = String(power.identifier.dropFirst("power ".count))

        app.buttons[name].tap()
        let terminal = app.buttons["remote-terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 15))
        sleep(2)        // the page's own ask of the helper
        terminal.tap()
        let setUp = app.navigationBars["Set Up \(name)"]
        if !setUp.waitForExistence(timeout: 5) {
            // Signed in by an earlier run, which the simulator's Keychain keeps: forget the stand-in's identity, so that
            // it is the helper's word that is taken for it, and sign out.
            if app.navigationBars["Sign In to \(name)"].exists { app.navigationBars.buttons["Cancel"].tap() } else { app.navigationBars.buttons.firstMatch.tap() }
            XCTAssertTrue(terminal.waitForExistence(timeout: 5))
            terminal.press(forDuration: 1.2)
            app.buttons["Sign-In Details…"].tap()
            XCTAssertTrue(app.navigationBars["Sign In to \(name)"].waitForExistence(timeout: 5))
            let forget = app.buttons["Forget SSH Identity"], out = app.buttons["Sign Out"]
            openAdvanced()
            for _ in 0..<5 where !(out.exists && out.isHittable) { app.swipeUp() }
            if forget.exists { forget.tap() }
            out.tap()
            XCTAssertTrue(terminal.waitForExistence(timeout: 5))
            sleep(1)
            terminal.tap()
            XCTAssertTrue(setUp.waitForExistence(timeout: 5), "a Mac whose helper answers sets up with it")
        }
        XCTAssertTrue(app.staticTexts["Account"].exists, "the sheet must name the account")
        openAdvanced()
        for (field, port) in [("ssh-port", "2222"), ("screen-port", "5959")] {
            let input = app.textFields[field]
            for _ in 0..<4 where !input.isHittable { app.swipeUp() }
            input.tap()
            sleep(1)
            input.typeText(port)          // over the number, which the tap selects
            XCTAssertEqual(input.value as? String, port)
        }
        app.buttons["keyboard-done"].tap()     // the number pad away
        // Back to the top, which the fields scrolled away: a short drag on a list not at its top scrolls it, and does
        // not close the sheet.
        let list = app.collectionViews.firstMatch
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.1, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
        XCTAssertTrue(setUp.waitForExistence(timeout: 2), "the drag must not close the sheet")
        sleep(2)            // the rows follow the ports
        XCTAssertTrue(app.buttons["setup-allow"].isHittable)
        keep("set up")
        app.buttons["setup-allow"].tap()
        let done = app.buttons["setup-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 20), "the helper must let this iPhone in")
        let lines = (try? String(contentsOf: allowed, encoding: .utf8)) ?? ""
        XCTAssertTrue(lines.contains(" Fleet on iPhone, allowed "), "the key must be in the stand-in's authorized_keys: \(lines)")
        sleep(1)
        keep("set up allowed")
        done.tap()

        // Terminal opens at once: the key signs in, and the identity the helper named is taken without a question.
        let typed = dir.appendingPathComponent("typed.txt")
        try? FileManager.default.removeItem(at: typed)
        sleep(3)
        XCTAssertFalse(app.alerts.firstMatch.exists, "no question about the Mac's identity")
        app.typeText("echo fleet-$((6*7)) > \(typed.path)\n")
        XCTAssertTrue(wait(for: typed) { (try? String(contentsOf: $0, encoding: .utf8)) == "fleet-42\n" }, "the command typed must have run")
        keep("set up terminal")
        app.navigationBars.buttons.firstMatch.tap()

        // Screen asks for the Mac's password, once.
        let log = dir.appendingPathComponent("screen.log")
        try? FileManager.default.removeItem(at: log)
        app.buttons["remote-screen"].tap()
        let password = app.secureTextFields["screen-password"]
        XCTAssertTrue(password.waitForExistence(timeout: 10), "Screen must ask for the password the setting up did not")
        sleep(1)
        keep("screen password")
        password.typeText("stand-in\n")
        XCTAssertTrue(wait(for: log) { ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").contains("update whole") }, "the screen must be asked for")
        sleep(3)
        keep("set up screen")
        app.buttons["Done"].tap()
        XCTAssertTrue(terminal.waitForExistence(timeout: 5), "Done must close the screen")
    }

    /// A computer with a second way to it, against the same scratch helper: added by a name nothing answers at (the
    /// helpers' port here is one nothing listens on), with the home address and certificate its answers over Tailscale
    /// teach Fleet. It answers the home way, once the key is there, as that way takes the key and checks the certificate
    /// first; its page says so, and the sheet behind that line lists both ways and takes one more. A second computer, whose
    /// certificate is not the helper's, gets no answer that way. Then, with both ways answering, the home network's answer is
    /// the one taken; and one added by Tailscale alone learns its home address from its first answer.
    func testBackupAddress() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["FLEET_REMOTE"] != nil, let helperKey = environment["FLEET_HELPER_KEY"] else { throw XCTSkip("FLEET_REMOTE is not set") }
        continueAfterFailure = false
        // FLEET_HELPER_PORT and FLEET_LAN_PORT where the scratch helper is on other ports than remote-test-servers.sh's.
        let port = environment["FLEET_HELPER_PORT"] ?? "4796", lanPort = environment["FLEET_LAN_PORT"] ?? "4798"
        let answer = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(string: "http://127.0.0.1:\(port)/status")!)) as? [String: Any]
        let fingerprint = try XCTUnwrap((answer?["lan"] as? [String: Any])?["fingerprint"] as? String, "the scratch helper must answer on the home network's port")
        let home: [String: Any] = ["name": "localhost", "alwaysOn": false, "home": "127.0.0.1:\(lanPort)", "cert": fingerprint]
        func launch(_ macs: [[String: Any]], helperPort: String) throws {
            let data = try JSONSerialization.data(withJSONObject: macs)
            app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", helperPort, "-faceIDLock", "NO"]
            app.launch()
        }
        try launch([home, ["name": "127.0.0.1", "alwaysOn": false, "home": "localhost:\(lanPort)", "cert": String(repeating: "0", count: fingerprint.count)]],
                   helperPort: "4797")

        putKey(helperKey)

        let power = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'power '"))
        XCTAssertTrue(power.firstMatch.waitForExistence(timeout: 20), "the first must answer on its home network's port")
        let name = String(power.firstMatch.identifier.dropFirst("power ".count))
        sleep(5)        // the second's ask, which must come to nothing
        XCTAssertEqual(power.count, 1, "a certificate that is not the helper's must get no answer")
        keep("backup address")

        // Its page says how it was reached; the line opens every way to it.
        app.buttons[name].tap()
        let line = app.buttons["ways-in"]
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(line.label.hasPrefix("At home, over Wi\u{2011}Fi"), "reached on its home network: \(line.label)")
        keep("ways line")
        line.tap()
        XCTAssertTrue(app.navigationBars["Ways in to \(name)"].waitForExistence(timeout: 5))
        let homeRow = app.descendants(matching: .any)["way 127.0.0.1"], tailnetRow = app.descendants(matching: .any)["way localhost"]
        XCTAssertTrue(homeRow.waitForExistence(timeout: 5) && tailnetRow.exists, "both ways listed")
        XCTAssertEqual(homeRow.value as? String, "in use")
        XCTAssertTrue(wait { homeRow.label.contains(" ms") }, "the home way answers, with how long it took: \(homeRow.label)")
        XCTAssertTrue(wait { tailnetRow.label.contains("no answer") }, "the other does not: \(tailnetRow.label)")
        keep("ways in")

        // One more, typed in: a home address, checked against the same certificate.
        app.buttons["add-address"].tap()
        let typed = app.alerts.textFields.firstMatch
        XCTAssertTrue(typed.waitForExistence(timeout: 5))
        typed.typeText("10.0.0.99")
        app.alerts.buttons["Add"].tap()
        let added = app.descendants(matching: .any)["way 10.0.0.99"]
        XCTAssertTrue(added.waitForExistence(timeout: 5), "the address typed is a way")
        sleep(1)
        keep("ways in, added")
        added.swipeLeft()
        app.buttons["Delete"].tap()
        XCTAssertTrue(wait { !added.exists }, "a swipe takes it away")
        app.navigationBars["Ways in to \(name)"].buttons["Done"].tap()

        // Both ways answering: the home network's is the one taken.
        app.terminate()
        try launch([home], helperPort: port)
        XCTAssertTrue(power.firstMatch.waitForExistence(timeout: 20))
        app.buttons[name].tap()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(line.label.hasPrefix("At home"), "the home network's answer is taken first: \(line.label)")
        line.tap()
        XCTAssertTrue(wait { homeRow.label.contains(" ms") && tailnetRow.label.contains(" ms") }, "both answer: \(homeRow.label) / \(tailnetRow.label)")
        XCTAssertEqual(homeRow.value as? String, "in use")
        keep("ways in, both answer")
        app.navigationBars["Ways in to \(name)"].buttons["Done"].tap()

        // Added by Tailscale alone: its first answer gives its home address and certificate, which are then a way.
        app.terminate()
        try launch([["name": "localhost", "alwaysOn": false]], helperPort: port)
        XCTAssertTrue(power.firstMatch.waitForExistence(timeout: 20))
        app.buttons[name].tap()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(line.label.hasPrefix("Over Tailscale"), "reached by the name it was added by: \(line.label)")
        line.tap()
        let learned = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'way ' AND label BEGINSWITH 'Home'")).firstMatch
        XCTAssertTrue(learned.waitForExistence(timeout: 5), "the home way, learned from its answer")
    }

    /// Waits up to 10 seconds for `test` to hold.
    private func wait(_ test: () -> Bool) -> Bool {
        for _ in 0..<20 {
            if test() { return true }
            usleep(500_000)
        }
        return test()
    }

    /// Adding a Mac from the tailnet's list, against the same scratch helper, whose Tailscale is a stand-in listing a
    /// made-up tailnet: studio (a Mac, online), Air (a Mac, offline), raspberrypi (Linux) and an iPhone, which is left out.
    func testTailnetList() throws {
        guard ProcessInfo.processInfo.environment["FLEET_HELPER_KEY"] != nil else { throw XCTSkip("FLEET_HELPER_KEY is not set") }
        continueAfterFailure = false
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": false]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", "4796"]
        app.launch()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'awake '")).firstMatch.waitForExistence(timeout: 20),
                      "the scratch helper must answer on 127.0.0.1:4796")
        app.buttons["Settings"].tap()
        app.buttons["add-computer"].tap()
        let studio = app.buttons["tailnet studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 5), "the tailnet's Macs not added yet are offered")
        XCTAssertTrue(app.buttons["tailnet Air"].exists, "an offline Mac too")
        XCTAssertTrue(app.buttons["tailnet raspberrypi"].exists, "and Linux machines")
        XCTAssertTrue(app.buttons["tailnet desk"].exists, "and Windows PCs")
        XCTAssertFalse(app.buttons["tailnet iPhone"].exists, "but not phones")
        sleep(1)
        keep("tailnet list")
        studio.tap()
        XCTAssertTrue(app.switches["100.64.0.11"].waitForExistence(timeout: 5), "added by its Tailscale address, back in Settings")
        app.buttons["add-computer"].tap()
        XCTAssertTrue(app.buttons["tailnet Air"].waitForExistence(timeout: 5))
        XCTAssertFalse(studio.exists, "and no longer offered")
        sleep(1)
        keep("tailnet added")
    }

    // MARK: Fleet's own Tailscale (iOS/Tailnet)

    /// Two Macs where nothing answers, so the overview is the out-of-reach one, and Fleet's Tailscale state in a folder of
    /// the test's own, so a simulator signed in for testTailnetRemoteAccess stays signed in.
    private func tailnetLaunch(folder: String, _ more: [String]) throws {
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": false], ["name": "127.0.0.2", "alwaysOn": false]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", "4796",
                               "-faceIDLock", "NO", "-tailnetFolder", folder, "-tailnetHost", "fleet-ui-test"] + more
        app.launch()
    }

    /// Design A's sign-in, as far as Tailscale's own page: while nothing answers and Fleet is not signed in, one card asks;
    /// Not Now puts it off until tomorrow, across launches; Sign In opens iOS's sign-in sheet on Tailscale's page. The
    /// sheet is then closed without signing in, which leaves nothing behind and the card as it was: no device is added to
    /// any tailnet. Needs the internet (Tailscale's servers give the page), so it runs with TEST_RUNNER_FLEET_TAILNET_SIGNIN=1.
    func testTailnetSignIn() throws {
        guard ProcessInfo.processInfo.environment["FLEET_TAILNET_SIGNIN"] != nil else { throw XCTSkip("FLEET_TAILNET_SIGNIN is not set") }
        continueAfterFailure = false
        try tailnetLaunch(folder: "tailnet-ui-test", ["-tailnetAskAfter", "0"])
        let ask = app.descendants(matching: .any)["tailnet-ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 20), "nothing answers and Fleet is not signed in: the card asks")
        sleep(1)        // the card fades in as the Macs' cards move down: a tap before that lands on a card
        XCTAssertTrue(app.staticTexts["Reach your Macs from anywhere"].exists)
        XCTAssertFalse(app.staticTexts["Can’t reach your Macs"].exists, "one card, in place of the out-of-reach one")
        keep("tailnet ask")
        app.buttons["tailnet-not-now"].tap()
        XCTAssertTrue(app.staticTexts["Can’t reach your Macs"].waitForExistence(timeout: 5), "Not Now: the out-of-reach card")
        XCTAssertFalse(ask.exists)

        app.terminate()
        try tailnetLaunch(folder: "tailnet-ui-test", [])
        XCTAssertTrue(app.staticTexts["Can’t reach your Macs"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.descendants(matching: .any)["tailnet-ask"].exists, "put off until tomorrow, across a launch")

        app.terminate()
        try tailnetLaunch(folder: "tailnet-ui-test", ["-tailnetAskAfter", "0"])
        let signIn = app.buttons["tailnet-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 20))
        sleep(1)
        signIn.tap()
        // iOS's own question first, in the app or from SpringBoard depending on the version.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let question = NSPredicate(format: "label CONTAINS 'tailscale.com'")
        var prompt = app.alerts.matching(question).firstMatch
        for _ in 0..<60 where !prompt.exists {
            if springboard.alerts.matching(question).firstMatch.exists { prompt = springboard.alerts.matching(question).firstMatch; break }
            usleep(500_000)
        }
        XCTAssertTrue(prompt.exists, "iOS asks to sign in with tailscale.com")
        keep("tailnet prompt", screen: true)
        prompt.buttons["Continue"].tap()
        // Tailscale's page, in iOS's sign-in sheet.
        let page = NSPredicate(format: "label CONTAINS[c] 'tailscale'")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
        var shown = false
        for _ in 0..<60 {
            if app.webViews.descendants(matching: .any).matching(page).firstMatch.exists
                || safari.webViews.descendants(matching: .any).matching(page).firstMatch.exists { shown = true; break }
            usleep(500_000)
        }
        XCTAssertTrue(shown, "Tailscale's sign-in page opens in the sheet")
        sleep(2)
        keep("tailnet page", screen: true)
        let cancel = app.buttons["Cancel"].exists ? app.buttons["Cancel"] : safari.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        // Closed without a sign-in: Fleet asks Tailscale once more, then forgets the attempt.
        let again = app.buttons["tailnet-sign-in"]
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        expectation(for: ready, evaluatedWith: again)
        waitForExpectations(timeout: 30)
        XCTAssertTrue(app.staticTexts["Reach your Macs from anywhere"].exists, "the card as it was")
        keep("tailnet ask after cancel")
    }

    /// A second account, as far as Tailscale's own page: with Fleet in one (here one Tailscale has signed out, which needs
    /// no account), the Macs sheet offers Add Another Account…, which starts a second connection beside the first and opens
    /// Tailscale's page in iOS's sign-in sheet, without Safari's sign-in (so iOS does not ask first). Closed without signing
    /// in, it leaves nothing behind and the first as it was. Needs the internet, so it runs with
    /// TEST_RUNNER_FLEET_TAILNET_SIGNIN=1. Nothing answers on its helpers' port (4797), so the store's scratch helper does
    /// not matter.
    func testTailnetSecondAccount() throws {
        guard ProcessInfo.processInfo.environment["FLEET_TAILNET_SIGNIN"] != nil else { throw XCTSkip("FLEET_TAILNET_SIGNIN is not set") }
        continueAfterFailure = false
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": false]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", "4797", "-faceIDLock", "NO",
                               "-tailnetFolder", "tailnet-ui-second", "-tailnetHost", "fleet-ui-test", "-tailnetPretendSignedOut", "YES",
                               "-tailnetAskAfter", "0"]
        app.launch()
        app.buttons["Settings"].tap()
        let add = app.buttons["tailnet-add-account"]
        XCTAssertTrue(scrolledTo(add, within: 15), "with Fleet in one account, the sheet offers another")
        keep("second account offered")
        add.tap()
        // Tailscale's page, in iOS's sign-in sheet, with no question first: the session keeps nothing of Safari's.
        let page = NSPredicate(format: "label CONTAINS[c] 'tailscale'")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        var shown = false, asked = false
        for _ in 0..<60 {
            if app.webViews.descendants(matching: .any).matching(page).firstMatch.exists
                || safari.webViews.descendants(matching: .any).matching(page).firstMatch.exists { shown = true; break }
            let question = NSPredicate(format: "label CONTAINS 'tailscale.com'")
            for prompt in [app.alerts.matching(question).firstMatch, springboard.alerts.matching(question).firstMatch] where prompt.exists {
                asked = true
                prompt.buttons["Continue"].tap()
            }
            usleep(500_000)
        }
        XCTAssertTrue(shown, "Tailscale's sign-in page opens in the sheet")
        XCTAssertFalse(asked, "no question about Safari's sign-ins")
        sleep(2)
        keep("second account page", screen: true)
        let cancel = app.buttons["Cancel"].exists ? app.buttons["Cancel"] : safari.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        expectation(for: ready, evaluatedWith: add)
        waitForExpectations(timeout: 30)
        let state = app.descendants(matching: .any)["tailnet-state"]
        XCTAssertTrue(scrolledTo(state, within: 5))
        XCTAssertTrue(state.label.contains("Signed out by Tailscale") || app.staticTexts["Signed out by Tailscale"].exists,
                      "the first account as it was: \(state.label)")
        XCTAssertFalse(app.descendants(matching: .any)["tailnet-state-2"].exists, "nothing left of the second")
        keep("second account given up")
    }

    /// Fleet in two Tailscale accounts at once, against two tailnets of the test's own: two headscale servers on this Mac,
    /// each with a stand-in Mac that answers as the scratch helper under a name of its own, and a relay for both
    /// (iOSUITests/two-tailnets.sh, which gives TEST_RUNNER_FLEET_TAILNET_CONTROL, _KEY, _CONTROL2 and _KEY2, and a fresh
    /// _FOLDER). Nobody signs in:
    /// each account joins with its key. From an empty list, Sign In to List Them must bring the first account's Mac into
    /// Add Computer; Add Account must bring the second's, with its account's name; Settings must show both accounts on; and
    /// each Mac, added there, must answer through its own account, as its page says.
    func testTailnetTwoAccounts() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let control = environment["FLEET_TAILNET_CONTROL"], let key = environment["FLEET_TAILNET_KEY"],
              let control2 = environment["FLEET_TAILNET_CONTROL2"], let key2 = environment["FLEET_TAILNET_KEY2"] else {
            throw XCTSkip("FLEET_TAILNET_CONTROL is not set")
        }
        continueAfterFailure = false
        app.launchArguments = ["-macs", "<5b5d>", "-faceIDLock", "NO", "-tailnetFolder", environment["FLEET_TAILNET_FOLDER"] ?? "tailnet-two",
                               "-tailnetHost", "fleet-ui-two", "-tailnetControl", control, "-tailnetAuthKey", key,
                               "-tailnetControl2", control2, "-tailnetAuthKey2", key2]
        app.launchEnvironment["TS_NO_LOGS_NO_SUPPORT"] = "true"     // test devices: no logs to Tailscale
        app.launch()
        let open = app.buttons["Add by Tailscale Address"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        XCTAssertTrue(app.navigationBars["Add Computer"].waitForExistence(timeout: 5))
        let signIn = app.buttons["add-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 5), "nothing listed yet: Add Computer offers Fleet's own sign-in")
        signIn.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tailnet ' AND label CONTAINS 'Mac, online'"))
        let first = rows.matching(NSPredicate(format: "NOT (label CONTAINS ', in ')")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 45), "the first account's Mac, from Fleet's own connection")
        keep("first account listed")
        app.navigationBars.buttons["BackButton"].tap()
        let addAccount = app.buttons["tailnet-add-account"]
        XCTAssertTrue(scrolledTo(addAccount, within: 10), "signed in to one: Settings offers another")
        addAccount.tap()
        let second2 = app.descendants(matching: .any)["tailnet-state-2"]
        XCTAssertTrue(second2.waitForExistence(timeout: 45), "the second account comes up")
        app.buttons["add-computer"].tap()
        XCTAssertTrue(app.navigationBars["Add Computer"].waitForExistence(timeout: 5))
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let firstName = first.identifier
        let second = rows.matching(NSPredicate(format: "label CONTAINS ', in ' AND identifier != %@", firstName)).firstMatch
        XCTAssertTrue(scrolledTo(second, within: 30), "the second account's Macs, with its name")
        let account = String(second.label.components(separatedBy: ", in ").last ?? "")
        keep("both accounts listed")

        // Settings: both accounts on, each by the name Fleet has there.
        app.navigationBars.buttons["BackButton"].tap()
        let waiting = NSPredicate(format: "NOT (label CONTAINS 'Connecting' OR label CONTAINS 'Signing' OR label CONTAINS 'Off' OR label CONTAINS 'Signed out')")
        for id in ["tailnet-state", "tailnet-state-2"] {
            let row = app.descendants(matching: .any)[id]
            XCTAssertTrue(scrolledTo(row, within: 10), "\(id) is listed")
            XCTAssertTrue(waiting.evaluate(with: row), "\(id) is on: \(row.label)")
        }
        keep("two accounts on")

        // One Mac from each, added from Add Computer, which goes back to Settings after each.
        for row in [app.buttons[firstName], second] {
            let page = app.buttons["add-computer"]
            for _ in 0..<6 where !page.isHittable { app.swipeDown() }
            page.tap()
            XCTAssertTrue(scrolledTo(row, within: 10))
            row.tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        }
        app.navigationBars["Settings"].buttons["Done"].tap()
        let awake = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'awake '"))
        expectation(for: NSPredicate(format: "count >= 2"), evaluatedWith: awake)
        waitForExpectations(timeout: 45)
        keep("both answer")
        // Each page says how it was reached: over Tailscale, with the account's name now that Fleet is in two (or at home).
        var lines: [String] = []
        for name in awake.allElementsBoundByIndex.map({ String($0.identifier.dropFirst("awake ".count)) }) {
            app.buttons[name].tap()
            let line = app.buttons["ways-in"]
            XCTAssertTrue(line.waitForExistence(timeout: 10), "\(name)'s page")
            lines.append(line.label)
            keep("page \(name)")
            app.navigationBars.buttons["BackButton"].tap()
            sleep(1)
        }
        XCTAssertTrue(lines.contains { $0.contains("Tailscale \u{00B7} \(account)") }, "one reached through the second account, \(account): \(lines)")
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("Over Tailscale") || $0.hasPrefix("At home") }, "\(lines)")
    }

    /// Once Tailscale has signed Fleet out (its key expired, or the device was removed), here a device of the test's own
    /// that Fleet takes to have been on the tailnet (-tailnetPretendSignedOut): the card says so with Sign In Again, the
    /// Macs sheet too, and Sign Out there forgets it, with the card put off until tomorrow. Asks Tailscale's servers too
    /// (TEST_RUNNER_FLEET_TAILNET_SIGNIN=1).
    func testTailnetSignedOut() throws {
        guard ProcessInfo.processInfo.environment["FLEET_TAILNET_SIGNIN"] != nil else { throw XCTSkip("FLEET_TAILNET_SIGNIN is not set") }
        continueAfterFailure = false
        try tailnetLaunch(folder: "tailnet-ui-signed-out", ["-tailnetPretendSignedOut", "YES", "-tailnetAskAfter", "0"])
        XCTAssertTrue(app.staticTexts["Tailscale signed Fleet out"].waitForExistence(timeout: 30))
        sleep(1)
        XCTAssertEqual(app.buttons["tailnet-sign-in"].label, "Sign In Again")
        keep("tailnet signed out")
        app.buttons["Settings"].tap()
        let state = app.descendants(matching: .any)["tailnet-state"]
        XCTAssertTrue(scrolledTo(state, within: 10))
        XCTAssertTrue(state.label.contains("Signed out by Tailscale") || (state.value as? String)?.contains("Signed out by Tailscale") == true
                      || app.staticTexts["Signed out by Tailscale"].exists, "the sheet says so: \(state.label)")
        keep("tailnet signed out sheet")
        state.tap()
        let signOut = app.buttons["tailnet-sign-out"]
        XCTAssertTrue(scrolledTo(signOut, within: 5))
        keep("tailnet signed out page")
        signOut.tap()
        let sure = app.buttons.matching(NSPredicate(format: "label == 'Sign Out'")).firstMatch
        XCTAssertTrue(sure.waitForExistence(timeout: 5), "Sign Out asks first")
        sure.tap()
        XCTAssertTrue(app.buttons["tailnet-sheet-sign-in"].waitForExistence(timeout: 15), "signed out: the sheet offers to sign in")
        XCTAssertFalse(signOut.exists)
        app.navigationBars["Settings"].buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Can’t reach your Macs"].waitForExistence(timeout: 10), "and the card stays away today")
        XCTAssertFalse(app.descendants(matching: .any)["tailnet-ask"].exists)
    }

    /// Signed in (as testTailnetRemoteAccess needs), with the Macs at TEST_RUNNER_FLEET_TAILNET_MACS (Tailscale addresses
    /// or names, comma-separated): the green line after a sign-in (-tailnetJustJoined) with the Macs answering across it,
    /// then gone; the Macs sheet says how Fleet shows up and how each Mac is reached.
    func testTailnetSignedIn() throws {
        guard let list = ProcessInfo.processInfo.environment["FLEET_TAILNET_MACS"] else { throw XCTSkip("FLEET_TAILNET_MACS is not set") }
        continueAfterFailure = false
        let names = list.split(separator: ",").map(String.init)
        let data = try JSONSerialization.data(withJSONObject: names.map { ["name": $0, "alwaysOn": false] })
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-faceIDLock", "NO",
                               "-tailnetJustJoined", "YES"]
        app.launch()
        let joined = app.descendants(matching: .any)["tailnet-joined"]
        XCTAssertTrue(joined.waitForExistence(timeout: 20), "the green line, once on the tailnet")
        let all = NSPredicate(format: "label CONTAINS %@", "\(names.count) Mac")
        expectation(for: all, evaluatedWith: joined)
        waitForExpectations(timeout: 20)
        keep("tailnet joined")
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: joined)
        waitForExpectations(timeout: 20)

        app.buttons["Settings"].tap()
        keep("tailnet settings")
        openAccount()
        XCTAssertTrue(scrolledTo(app.descendants(matching: .any)["tailnet-name"], within: 10))
        XCTAssertTrue(scrolledTo(app.descendants(matching: .any)["tailnet-path \(names[names.count - 1])"], within: 10))
        let reached = NSPredicate(format: "label CONTAINS 'direct' OR label CONTAINS 'relay'")
        for name in names {
            expectation(for: reached, evaluatedWith: app.descendants(matching: .any)["tailnet-path \(name)"])
        }
        waitForExpectations(timeout: 30)
        keep("tailnet sheet")
    }

    /// Scrolls the sheet's list up until `element` is on screen: a list draws only the rows it shows. Within `seconds`.
    private func scrolledTo(_ element: XCUIElement, within seconds: Double) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        var swipes = 0
        while Date() < until {
            if element.exists && element.isHittable { return true }
            if swipes < 8 {
                app.swipeUp(velocity: .slow)
                swipes += 1
            } else {
                usleep(500_000)
            }
        }
        return element.exists && element.isHittable
    }

    /// Waits up to 15 seconds for `test` to hold of the file at `url`.
    /// Whether the element can be tapped within 10 seconds: not under the cover, say.
    private func hittable(_ element: XCUIElement) -> Bool {
        for _ in 0..<20 {
            if element.exists && element.isHittable { return true }
            usleep(500_000)
        }
        return false
    }

    private func wait(for url: URL, _ test: (URL) -> Bool) -> Bool {
        for _ in 0..<30 {
            if test(url) { return true }
            usleep(500_000)
        }
        return false
    }

    // MARK: A Linux machine (helper/)

    /// A Linux machine's card, power button and page, from the real helper answering a saved VPS's status
    /// (iOSUITests/linux-helper.sh start DIR, then TEST_RUNNER_FLEET_LINUX=DIR), and the offer to put the helper on a Linux
    /// machine that does not answer. Restart goes to the scratch helper, whose restart only leaves DIR/restarted.
    /// Pairing with a Linux machine on the home network, against the real Go helper of `iOSUITests/linux-helper.sh start DIR
    /// pair` (TEST_RUNNER_FLEET_LINUX_PAIR=DIR) at 127.0.0.1:4799, given in place of Bonjour: with nobody at its terminal
    /// the phone shows what to run there; once someone runs it (DIR/pair-now has the driver do it, answering y), the
    /// terminal asks with the digits the phone shows, and the machine's card takes this iPhone's own key.
    func testLinuxPairing() throws {
        guard let stand = ProcessInfo.processInfo.environment["FLEET_LINUX_PAIR"] else { throw XCTSkip("FLEET_LINUX_PAIR is not set") }
        let dir = URL(fileURLWithPath: stand)
        let phones = { ((try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("phones.json")))) as? [Any])?.count ?? 0 }
        continueAfterFailure = false
        app.launchArguments = ["-macs", "<5b5d>", "-nearbyHelper", "127.0.0.1:4799", "-nearbyKind", "linux", "-faceIDLock", "NO", "-nearbyAsked", "YES"]
        app.launch()

        let row = app.buttons["nearby scratch-linux"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the first screen must list the Linux machine")
        row.tap()
        let command = app.staticTexts["pair-command"]
        XCTAssertTrue(command.waitForExistence(timeout: 10), "with nobody at its terminal, the phone must say what to run there")
        XCTAssertEqual(command.label, "sudo fleetd --pair")
        keep("run this")

        try "".write(to: dir.appendingPathComponent("pair-now"), atomically: true, encoding: .utf8)
        let digits = app.staticTexts["pair-digits"]
        XCTAssertTrue(digits.waitForExistence(timeout: 20), "the phone must go on by itself once `fleetd --pair` runs")
        let shown = digits.label
        keep("six digits, linux")
        XCTAssertTrue(app.staticTexts["pair-added"].waitForExistence(timeout: 20))
        let asked = (try? String(contentsOf: dir.appendingPathComponent("pair.log"), encoding: .utf8)) ?? ""
        XCTAssertTrue(asked.contains("    \(shown.prefix(3)) \(shown.suffix(3))"), "the terminal must ask with the digits the phone shows, \(shown):\n\(asked)")

        let power = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'power '")).firstMatch
        XCTAssertTrue(power.waitForExistence(timeout: 20), "the paired helper must answer with the key made for it")
        keep("linux card, paired")
        XCTAssertEqual(phones(), 1)
    }

    func testLinuxMachine() throws {
        guard let stand = ProcessInfo.processInfo.environment["FLEET_LINUX"] else { throw XCTSkip("FLEET_LINUX is not set") }
        let dir = URL(fileURLWithPath: stand)
        let key = try String(contentsOf: dir.appendingPathComponent("key"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let restarted = dir.appendingPathComponent("restarted")
        try? FileManager.default.removeItem(at: restarted)
        continueAfterFailure = false
        // The scratch helper, and a Linux machine added from the tailnet's list that has no helper (nothing answers there).
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": true],
                                                               ["name": "127.0.0.3", "alwaysOn": false, "title": "box", "system": "linux"]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", "4796", "-faceIDLock", "NO"]
        app.launch()

        // The scratch helper's key, in place of any kept from an earlier run.
        putKey(key)

        // Its card: the distribution where a Mac has its battery, and what it does for the tailnet.
        let card = app.buttons["vps"]
        XCTAssertTrue(card.waitForExistence(timeout: 20), "the scratch helper must answer on 127.0.0.1:4796")
        XCTAssertTrue(app.staticTexts["Ubuntu 24.04.1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Exit node and relay for the tailnet"].exists)
        XCTAssertTrue(app.staticTexts["3 updates waiting · restart needed"].exists)
        sleep(1)
        keep("linux card")

        // Restart alone: no Sleep, no Lock Screen.
        let power = app.buttons["power vps"]
        XCTAssertTrue(power.waitForExistence(timeout: 5), "the power button needs the key the helper holds")
        power.tap()
        // The power button itself reads "Restart" when that is all it does, so the dialog's button is the other one.
        let restart = app.buttons.matching(NSPredicate(format: "label == 'Restart' AND identifier != 'power vps'")).firstMatch
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Sleep"].exists)
        XCTAssertFalse(app.buttons["Lock Screen"].exists)
        keep("linux power")
        restart.tap()
        let until = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: restarted.path) && Date() < until { usleep(250_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: restarted.path), "the helper ran its restart a second after answering")
        XCTAssertTrue(app.staticTexts["Restarting…"].waitForExistence(timeout: 5))
        keep("linux restarting")

        // Its page: what it is, its readings, and no offer of the helper, which has this iPhone's key and is this app's version.
        card.tap()
        XCTAssertTrue(app.staticTexts["Virtual machine"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["2 cores · 4 GB memory"].exists)
        XCTAssertFalse(app.buttons["install-helper"].exists)
        sleep(1)
        keep("linux page")
        let updates = app.staticTexts["Updates"]
        for _ in 0..<4 where !updates.isHittable { app.swipeUp() }
        XCTAssertTrue(updates.exists)
        XCTAssertTrue(app.staticTexts["For the tailnet"].exists)
        keep("linux page rows")
        app.navigationBars.buttons.firstMatch.tap()

        // A Linux machine whose helper does not answer is offered it.
        let box = app.buttons["box"]
        XCTAssertTrue(box.waitForExistence(timeout: 10))
        for _ in 0..<3 where !box.isHittable { app.swipeUp() }
        box.tap()
        let install = app.buttons["install-helper"]
        XCTAssertTrue(install.waitForExistence(timeout: 15))
        sleep(1)
        keep("linux not answering")
        install.tap()
        XCTAssertTrue(app.navigationBars["Install Fleet's Helper"].waitForExistence(timeout: 5))
        sleep(1)
        keep("install sheet")
        app.navigationBars["Install Fleet's Helper"].buttons["Cancel"].tap()
    }

    /// Updating a helper from its page (helper/update.go): the real helper built as 0.4.0, which trusts a throwaway key and
    /// takes releases from 127.0.0.1:4793 (iOSUITests/linux-helper.sh start DIR update, then TEST_RUNNER_FLEET_UPDATE=DIR).
    /// Its card says an update is ready; its page's button asks first; a release without its signature is refused with the
    /// helper's reason and nothing changes; with the signature back the helper starts again as this app's version, and
    /// neither the card's line nor the button is offered any more.
    func testHelperUpdate() throws {
        guard let stand = ProcessInfo.processInfo.environment["FLEET_UPDATE"] else { throw XCTSkip("FLEET_UPDATE is not set") }
        let dir = URL(fileURLWithPath: stand)
        let key = try String(contentsOf: dir.appendingPathComponent("key"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let version = try String(contentsOf: dir.appendingPathComponent("version"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let signature = dir.appendingPathComponent("release/v\(version)/SHA256SUMS.sig")
        let aside = dir.appendingPathComponent("SHA256SUMS.sig.aside")
        try? FileManager.default.removeItem(at: aside)
        try FileManager.default.moveItem(at: signature, to: aside)
        defer { if !FileManager.default.fileExists(atPath: signature.path) { try? FileManager.default.moveItem(at: aside, to: signature) } }
        // What the helper wrote: each update it refused, and the one it took.
        let said = { (try? String(contentsOf: dir.appendingPathComponent("fleetd.log"), encoding: .utf8)) ?? "" }
        continueAfterFailure = false
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": true]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", "4796", "-faceIDLock", "NO"]
        app.launch()

        // The scratch helper's key, in place of any kept from an earlier run.
        putKey(key)

        let card = app.buttons["vps"]
        XCTAssertTrue(card.waitForExistence(timeout: 20), "the scratch helper must answer on 127.0.0.1:4796")
        let ready = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Helper 0.4.0 · update to \(version)")).firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 5), "the card must say an update is ready")
        sleep(1)
        keep("update on the card")

        card.tap()
        let update = app.buttons["install-helper"]
        XCTAssertTrue(update.waitForExistence(timeout: 5))
        XCTAssertEqual(update.label, "Update Helper to \(version)")
        sleep(1)
        keep("update on the page")

        // Refused: the release has no signature. The helper's reason is shown, and it is still 0.4.0.
        update.tap()
        let yes = app.buttons["Update"]
        XCTAssertTrue(yes.waitForExistence(timeout: 5), "the update must be asked about first")
        XCTAssertTrue(app.staticTexts["Update vps's helper to \(version)?"].exists)
        keep("update asked")
        yes.tap()
        let refused = app.alerts["The helper was not updated"]
        XCTAssertTrue(refused.waitForExistence(timeout: 30))
        XCTAssertTrue(refused.staticTexts.matching(NSPredicate(format: "label CONTAINS 'SHA256SUMS.sig'")).firstMatch.exists, "the helper's reason must be shown")
        keep("update refused")
        refused.buttons["OK"].tap()
        XCTAssertTrue(said().contains("no update to \(version)"))
        XCTAssertFalse(said().contains("updated from"))

        // With its signature, the helper takes it and starts again as this app's version.
        try FileManager.default.moveItem(at: aside, to: signature)
        XCTAssertTrue(update.waitForExistence(timeout: 5))
        update.tap()
        XCTAssertTrue(yes.waitForExistence(timeout: 5))
        yes.tap()
        XCTAssertTrue(update.waitForNonExistence(timeout: 40), "the offer must go once the helper answers as \(version)")
        XCTAssertFalse(app.alerts.firstMatch.exists, "no refusal")
        XCTAssertTrue(said().contains("updated from 0.4.0 to \(version)"))
        sleep(1)
        keep("updated")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertFalse(ready.exists, "the card's line must go")
    }

    /// A Windows PC with helper/'s Windows build: its card and page from a scratch helper answering samples/windows-pc.json
    /// (iOSUITests/linux-helper.sh start DIR windows, then TEST_RUNNER_FLEET_WINDOWS=DIR), Restart alone, and for a PC that
    /// does not answer, the steps that put the helper on from the PC itself, with this iPhone's key to type.
    func testWindowsPC() throws {
        guard let stand = ProcessInfo.processInfo.environment["FLEET_WINDOWS"] else { throw XCTSkip("FLEET_WINDOWS is not set") }
        let dir = URL(fileURLWithPath: stand)
        let key = try String(contentsOf: dir.appendingPathComponent("key"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        continueAfterFailure = false
        let data = try JSONSerialization.data(withJSONObject: [["name": "127.0.0.1", "alwaysOn": true],
                                                               ["name": "127.0.0.4", "alwaysOn": false, "title": "desk", "system": "windows"]])
        app.launchArguments = ["-macs", "<" + data.map { String(format: "%02x", $0) }.joined() + ">", "-helperPort", "4796", "-faceIDLock", "NO"]
        app.launch()

        putKey(key)

        // Its card: Windows where a Mac has its battery, and its updates.
        let card = app.buttons["studio-pc"]
        XCTAssertTrue(card.waitForExistence(timeout: 20), "the scratch helper must answer on 127.0.0.1:4796")
        XCTAssertTrue(app.staticTexts["Windows 11 Pro 24H2"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["2 updates waiting"].exists)
        sleep(1)
        keep("windows card")
        let power = app.buttons["power studio-pc"]
        XCTAssertTrue(power.waitForExistence(timeout: 5))
        power.tap()
        let restart = app.buttons.matching(NSPredicate(format: "label == 'Restart' AND identifier != 'power studio-pc'")).firstMatch
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Sleep"].exists)
        keep("windows power")
        // The dialog has no Cancel button on iOS 26: a tap away from it closes it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        XCTAssertTrue(restart.waitForNonExistence(timeout: 5))

        card.tap()
        XCTAssertTrue(app.staticTexts["Micro-Star MS-7E26"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["16 cores · 34 GB memory"].exists)
        XCTAssertFalse(app.buttons["install-helper"].exists)
        sleep(1)
        keep("windows page")
        app.navigationBars.buttons.firstMatch.tap()

        // A PC whose helper does not answer: the steps on the PC, the installer's command, and this iPhone's key to give
        // it when it asks (never in the command, which PowerShell's history would keep).
        let desk = app.buttons["desk"]
        XCTAssertTrue(desk.waitForExistence(timeout: 10))
        for _ in 0..<3 where !desk.isHittable { app.swipeUp() }
        desk.tap()
        let install = app.buttons["install-helper"]
        XCTAssertTrue(install.waitForExistence(timeout: 15))
        sleep(1)
        keep("windows not answering")
        install.tap()
        XCTAssertTrue(app.navigationBars["Install Fleet's Helper"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Run its installer as administrator"].exists)
        let shown = app.staticTexts["windows-command"]
        XCTAssertTrue(shown.exists)
        XCTAssertEqual(shown.label, "powershell -ExecutionPolicy Bypass -File install.ps1 -AskKey")
        XCTAssertFalse(shown.label.replacingOccurrences(of: " ", with: "").contains(key), "the command must not carry the key")
        let given = app.staticTexts["windows-key"]
        XCTAssertTrue(given.exists, "the key to give the installer")
        XCTAssertEqual(given.label.replacingOccurrences(of: " ", with: ""), key)
        sleep(1)
        keep("windows steps")
        app.navigationBars["Install Fleet's Helper"].buttons["Done"].tap()
    }

    /// The sample computers, from the first screen: three made-up ones that answer from the app itself, a command acted
    /// out on one, nowhere to sign in to, and the way back to setting up one's own. Needs nothing on the network.
    func testSampleComputers() throws {
        continueAfterFailure = false
        app.launchArguments = ["-macs", "<5b5d>", "-faceIDLock", "NO"]
        app.launch()
        let show = app.buttons["samples-show"]
        for _ in 0..<4 where !show.waitForExistence(timeout: 1) { app.swipeUp() }
        keep("first run with samples")
        show.tap()
        for name in ["studio", "den", "nas", "gaming-pc"] { XCTAssertTrue(app.buttons[name].waitForExistence(timeout: 10), "\(name) must answer") }
        XCTAssertTrue(app.otherElements["samples-note"].exists)
        XCTAssertTrue(app.staticTexts["Ubuntu 24.04.1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Windows 11 Pro 24H2"].exists)
        XCTAssertTrue(app.staticTexts["2 updates waiting"].exists)
        sleep(1)
        keep("samples")

        // A restart goes down and comes back, as a real one would, and touches nothing.
        let power = app.buttons["power nas"]
        XCTAssertTrue(power.waitForExistence(timeout: 5), "a sample takes every command")
        power.tap()
        // gaming-pc's power button reads Restart too: the dialog's button is the one that is no power button.
        let restart = app.buttons.matching(NSPredicate(format: "label == 'Restart' AND NOT (identifier BEGINSWITH 'power ')")).firstMatch
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        restart.tap()
        let restarting = app.buttons["nas"].staticTexts["Restarting…"]
        XCTAssertTrue(restarting.waitForExistence(timeout: 8))
        keep("sample restarting")
        XCTAssertTrue(restarting.waitForNonExistence(timeout: 40), "a sample comes back from a restart")

        // Kept awake from its card, and let go.
        let cup = app.buttons["awake studio"]
        XCTAssertTrue(cup.waitForExistence(timeout: 5))
        cup.tap()
        XCTAssertTrue(cup.wait(for: \.label, toEqual: "Kept awake", timeout: 10))
        XCTAssertTrue(cup.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        cup.tap()
        XCTAssertTrue(cup.wait(for: \.label, toEqual: "Keep awake", timeout: 10))

        // Its page has its readings and nothing to sign in to.
        app.buttons["studio"].tap()
        XCTAssertTrue(app.staticTexts["Battery"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Terminal"].exists)
        sleep(1)
        keep("sample page")
        app.navigationBars.buttons.firstMatch.tap()

        // Set Up Your Own takes them off, back to the first screen.
        let leave = app.buttons["samples-leave"]
        for _ in 0..<3 where !leave.isHittable { app.swipeDown() }
        leave.tap()
        XCTAssertTrue(app.descendants(matching: .any)["first-run"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["studio"].exists)
    }

    /// Opens the Advanced row of a sign-in or set-up sheet (ports, SSH identity), where it is closed.
    private func openAdvanced() {
        let advanced = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Advanced'")).firstMatch
        for _ in 0..<4 where !(advanced.exists && advanced.isHittable) { app.swipeUp() }
        guard advanced.exists, !app.textFields["ssh-port"].exists else { return }
        advanced.tap()
        _ = app.textFields["ssh-port"].waitForExistence(timeout: 3)
    }

    /// Adds a computer by its address or name, from Settings or its Add Computer page, and is back in Settings after.
    private func add(_ name: String) {
        // By its identifier: its placeholder changes once a Mac added lists the tailnet.
        let field = app.textFields["address"], page = app.buttons["add-computer"]
        for _ in 0..<20 where !field.exists && !page.exists { usleep(250_000) }
        if !field.exists {
            for _ in 0..<6 where !page.isHittable { app.swipeUp() }
            page.tap()
        }
        // Below the Wi‑Fi's list and the tailnet's: the list draws it only once scrolled to.
        for _ in 0..<6 where !field.waitForExistence(timeout: 1) { app.swipeUp() }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        app.buttons["Add"].tap()
        // Back in Settings, its row at the top, which the list draws only once scrolled back to. Until the row is drawn
        // the list is not at its top, so a swipe down scrolls it and does not close the sheet.
        let added = app.switches[name]
        for _ in 0..<6 where !added.waitForExistence(timeout: 1) { app.swipeDown() }
        XCTAssertTrue(added.exists, "\(name) must be added")
    }

    /// Puts `key` in Settings in place of any kept from an earlier run, then closes Settings.
    private func putKey(_ key: String) {
        app.buttons["Settings"].tap()
        let field = app.textFields["key"], added = app.buttons["fleet-key"]
        for _ in 0..<4 where !added.exists && !field.exists { app.swipeUp() }
        if added.exists {
            added.tap()
            let remove = app.buttons["Remove Key"]
            XCTAssertTrue(remove.waitForExistence(timeout: 5))
            remove.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(key)
        XCTAssertTrue(added.waitForExistence(timeout: 5), "the key must be taken")
        app.navigationBars["Settings"].buttons["Done"].tap()
    }

    /// Opens the page of the account Fleet signed in to first, from Settings.
    private func openAccount() {
        let row = app.descendants(matching: .any)["tailnet-state"]
        XCTAssertTrue(scrolledTo(row, within: 10), "Settings must list Fleet's Tailscale account")
        row.tap()
    }

    private func keep(_ name: String, screen: Bool = false) {
        let shot = XCTAttachment(screenshot: screen ? XCUIScreen.main.screenshot() : app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

private extension XCUIElement {
    /// Empties a text field that has the keyboard, typed into at its end.
    func clearText() {
        guard let text = value as? String, !text.isEmpty, text != placeholderValue else { return }
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count))
    }
}
