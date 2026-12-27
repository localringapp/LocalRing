// Synthetic-only. Run on a fresh standard iPhone Duo via tools/ui-check.sh.
// The suite never imports databases, modifies another simulator, or grants permissions.
import XCTest

private func launch(_ args: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = args
    app.launch()
    return app
}

/// Tap `button`, then wait for `next`, tapping again if the tap was dropped: a paged view ignores
/// a tap that lands while it is still sliding to the page.
private func step(_ button: XCUIElement, to next: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    for _ in 0..<3 {
        if button.exists && !button.isHittable { XCUIApplication().swipeUp() }
        if button.hittable(within: 3) { button.tap() }
        if next.waitForExistence(timeout: 5) {
            if !next.isHittable { XCUIApplication().swipeUp() }
            if next.hittable(within: 5) { return }
        }
    }
    XCTFail("\(next) never came after \(button)", file: file, line: line)
}

private extension XCUIElement {
    /// Whether it is on screen and can take a tap within `seconds` (a paged view loads its next
    /// page early, so being there isn't enough).
    func hittable(within seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !(exists && isHittable), Date() < end { usleep(200_000) }
        return exists && isHittable
    }

    /// Scrolled far enough to tap: a tap goes to the middle, and `isHittable` is already true when only a
    /// sliver shows at the edge of the screen.
    var isInReach: Bool {
        isHittable && XCUIApplication().windows.firstMatch.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Wait until it stops moving: Clear and Done ride up with the keyboard.
    func settle(within seconds: TimeInterval = 5) {
        let end = Date().addingTimeInterval(seconds)
        var last = frame, still = 0
        while still < 2, Date() < end {
            usleep(150_000)
            let now = frame
            still = now == last ? still + 1 : 0
            last = now
        }
    }

    /// Tap once it is on screen, has stopped moving and can take a tap.
    func tapWhenReady(_ seconds: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(hittable(within: seconds), "\(self) can be tapped", file: file, line: line)
        settle()
        tap()
    }

    /// Type a number on the on-screen pad. typeText counts as a hardware keyboard: the pad hides,
    /// then slides back under the next tap, so a tap meant for Done lands on the delete key.
    func typeOnPad(_ number: String) {
        let keys = XCUIApplication().keys
        keys[String(number.prefix(1))].settle()
        // The shared simulator can think a keyboard is plugged in (another project's tests leave it so). iOS then
        // keeps the pad below the screen, where it can't be tapped, and typing goes straight to the field.
        guard keys[String(number.prefix(1))].isHittable else { typeText(number); return }
        for digit in number { keys[String(digit)].tap() }
    }

    /// Empty the field it has focus in: the number pad has no select-all.
    func clear() {
        let n = (value as? String).map { $0 == "–" ? 0 : $0.count } ?? 0
        if n > 0 { typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: n)) }
    }
}

/// Fix 33: a typed weight is kept with the keyboard's Done key, and when the screen goes away
/// with the keyboard still up. Fresh app data.
final class ProfileEntryUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func weightField(_ app: XCUIApplication) -> XCUIElement {
        let f = app.textFields["Weight"]
        XCTAssertTrue(f.waitForExistence(timeout: 20), "the weight field on Ring")
        return f
    }

    func testWeightIsKeptWithDone() {
        let app = launch(["-shot", "ring"])
        let f = weightField(app)
        f.tap()
        app.buttons["Clear"].firstMatch.tapWhenReady()
        f.typeOnPad("151")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertEqual(f.value as? String, "151")
        app.terminate()
        let again = launch(["-shot", "ring"])
        XCTAssertEqual(weightField(again).value as? String, "151", "kept after a relaunch")
    }

    func testInvalidWeightKeepsPreviousEntryUntilExplicitlyCleared() {
        let app = launch(["-shot", "ring"])
        let field = weightField(app)
        func enter(_ text: String) {
            field.tapWhenReady()
            app.buttons["Clear"].firstMatch.tapWhenReady()
            XCTAssertTrue(["–", ""].contains(field.value as? String ?? ""), "Clear emptied the field")
            if !text.isEmpty {
                field.typeOnPad(text)
                XCTAssertEqual(field.value as? String, text)
            }
            let done = app.buttons["Done"].firstMatch
            done.tapWhenReady()
            XCTAssertTrue(done.waitForNonExistence(timeout: 8))
        }
        enter("150")
        XCTAssertEqual(field.value as? String, "150", "The valid entry went through first")
        enter("9999")
        let alert = app.alerts["Check your weight"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        alert.buttons["OK"].tapWhenReady()
        XCTAssertEqual(field.value as? String, "150")
        enter("")
        XCTAssertTrue(["–", ""].contains(field.value as? String ?? ""))
    }

    func testNumberIsKeptWhenTheScreenGoesAwayMidEntry() {
        // With the number pad up the tab bar is covered on an iPhone, so leave through the link a
        // few rows under the field: the field goes away with the keyboard still up, as a tab switch
        // does. Age (the same NumberEntry as weight) sits closest to the link; dragging it near the
        // top first keeps the link above the keyboard.
        let app = launch(["-shot", "ring"])
        _ = weightField(app)
        let f = app.textFields["Age"]
        for _ in 0..<4 where !f.exists { app.swipeUp() }
        XCTAssertTrue(f.exists)
        // Slow drags that stop before letting go, so the list doesn't coast past (as for the
        // other screen sizes can need several small drags).
        let screen = app.windows.firstMatch.frame
        for _ in 0..<8 where f.frame.minY > screen.minY + screen.height * 0.3 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        f.tap()
        app.buttons["Clear"].firstMatch.tapWhenReady()
        f.typeOnPad("47")
        let link = app.buttons["Today screen"]
        // The pad stays up, and its Clear and Done bar can lie over the link: a tap then lands on
        // the bar. Scroll the link clear of it, in small drags that leave the pad where it is.
        let bar = app.buttons["Done"].firstMatch
        for _ in 0..<8 where !link.exists || link.frame.maxY > bar.frame.minY - 16 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.42))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.34)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(app.keys["4"].exists, "the number pad is still up")
        XCTAssertLessThan(link.frame.maxY, bar.frame.minY, "the link is clear of the keyboard's bar")
        XCTAssertTrue(link.hittable(within: 3), "the Today screen link shows above the keyboard (screen \(screen), field \(f.frame), link \(link.frame))")
        link.tap()
        XCTAssertTrue(app.navigationBars["Today screen"].waitForExistence(timeout: 10), "the Today screen opened")
        // The destination replacing the profile is the event under test.
        // Relaunch to verify storage independently of the system Back button.
        app.terminate()
        let again = launch(["-shot", "ring"])
        _ = weightField(again)
        for _ in 0..<4 where !again.textFields["Age"].exists { again.swipeUp() }
        XCTAssertEqual(again.textFields["Age"].value as? String, "47", "kept after a relaunch")
    }

    /// Fix 36: with no sync (or an old one), the widgets' clock is read as words.
    func testWidgetsSayTheyAreOld() {
        let app = launch(["-shot", "widgets"])
        let old = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'not synced for over 3 hours'"))
        XCTAssertTrue(old.firstMatch.waitForExistence(timeout: 20))
        // The two round widgets read as one element each, with the words.
        var round: [CGRect] = []
        for what in ["steps", "active calories"] {
            let e = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "\(what), not synced for over 3 hours")).firstMatch
            XCTAssertTrue(e.exists, "the round \(what) widget says it is old")
            if e.exists { round.append(e.frame) }
        }
        // XCUITest still lists the small picture inside each round widget, though it is hidden and
        // the widget reads as one element: whether VoiceOver skips it is for the phone. A bare
        // "clock" anywhere else is the bug fix 36 fixed.
        let bare = app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] 'clock'")).allElementsBoundByIndex.map(\.frame)
        print("UI-CHECK widgets: \(bare.count) bare clock(s) at \(bare); round widgets at \(round)")
        let loose = bare.filter { b in !round.contains { $0.insetBy(dx: -1, dy: -1).contains(b) } }
        XCTAssertEqual(loose, [], "no bare \"clock\" outside the round widgets (bare \(bare), round \(round))")
    }
}

final class OnboardingUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testWelcomePreviewAndPrivacy() {
        let app = launch(["-onboarding"])
        let start = app.buttons["Get started"]
        XCTAssertTrue(start.hittable(within: 25))
        capture("Welcome")
        XCTAssertEqual(start.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 2)
        let preview = app.buttons["WelcomePreview"]
        if preview.exists && !preview.isHittable { app.swipeUp() }
        preview.tapWhenReady()
        let day = app.navigationBars["Sample day"]
        XCTAssertTrue(day.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Fictional readings • Nothing is saved"].exists)
        app.segmentedControls.buttons["Steps"].tapWhenReady()
        XCTAssertTrue(app.staticTexts["6,420 steps"].waitForExistence(timeout: 5))
        capture("Sample")
        day.buttons["Done"].tapWhenReady()
        let privacyButton = app.buttons["Data & Privacy"]
        if !privacyButton.isHittable { app.swipeUp() }
        privacyButton.tapWhenReady()
        let privacy = app.navigationBars["Data & Privacy"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 10))
        capture("Privacy")
        privacy.buttons["Done"].tapWhenReady()
    }

    func testViewOtherAppsDirectlyFromWelcome() {
        let app = launch(["-onboarding"])
        let button = app.buttons["Activity by app"]
        XCTAssertTrue(button.hittable(within: 25))
        XCTAssertEqual(button.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 2)
        button.tapWhenReady()
        let activity = app.navigationBars["Activity by app"]
        XCTAssertTrue(activity.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["View shared activity"].isEnabled)
        XCTAssertFalse(app.buttons["Refresh activity"].exists)
        activity.buttons["Done"].tapWhenReady()
        XCTAssertTrue(app.buttons["Get started"].hittable(within: 10))
        XCTAssertTrue(app.buttons["WelcomePreview"].exists)
    }

    func testProfileDraftIsNotSavedWhenSkipped() {
        let app = launch(["-onboarding"])
        let start = app.buttons["Get started"]
        XCTAssertTrue(start.hittable(within: 25))
        step(start, to: app.buttons["Skip for now"])
        step(app.buttons["Skip for now"], to: app.buttons["Not now"])
        let field = app.textFields["Weight"]
        step(app.buttons["Not now"], to: field)
        let before = field.value as? String
        field.tap()
        field.typeText("9")
        app.buttons["Done"].firstMatch.tapWhenReady()
        step(app.buttons["Skip"], to: app.buttons["Open Today"])
        app.buttons["Back"].firstMatch.tapWhenReady()
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        XCTAssertEqual(field.value as? String, before)
    }

    func testFreshInstallSkipAndRelaunch() {
        let app = launch()
        let start = app.buttons["Get started"]
        XCTAssertTrue(start.hittable(within: 25))
        app.terminate()
        app.launch()
        XCTAssertTrue(start.hittable(within: 15), "Incomplete setup must reopen")
        step(app.buttons["Get started"], to: app.buttons["Skip for now"])
        XCTAssertTrue(app.buttons["Move from another iPhone"].exists)
        XCTAssertLessThanOrEqual(app.buttons["Skip for now"].frame.maxY,
                                 app.windows.firstMatch.frame.maxY - 8,
                                 "Leave room below the option to keep an existing pairing")
        capture("Pair")
        step(app.buttons["Skip for now"], to: app.buttons["Not now"])
        capture("Health")
        let weight = app.textFields["Weight"]
        step(app.buttons["Not now"], to: weight)
        weight.tapWhenReady()
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 8))
        weight.clear(); weight.typeText("158")
        capture("Profile entry")
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            XCTAssertLessThan(app.buttons["Continue"].firstMatch.frame.maxY, keyboard.frame.minY,
                              "Continue must stay completely above the software keyboard")
        }
        let next = app.buttons.matching(identifier: "Continue").allElementsBoundByIndex.first { $0.isHittable }
        guard let next else { return XCTFail("Continue can be tapped with the keyboard up") }
        step(next, to: app.buttons["Open Today"])
        app.buttons["Open Today"].tapWhenReady()
        XCTAssertTrue(app.buttons["Explore a sample day"].firstMatch.hittable(within: 10))
        capture("Empty today")
        // The Duo's side controls aren't always exposed as a tab bar.
        app.buttons["Ring"].firstMatch.tapWhenReady()
        capture("Settings")
        for _ in 0..<3 where !app.textFields["Weight"].exists { app.swipeUp() }
        XCTAssertEqual(app.textFields["Weight"].value as? String, "158", "the weight typed in onboarding")
        app.terminate()
        let again = launch()
        XCTAssertTrue(again.buttons["Set up ring"].firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(again.buttons["Get started"].exists, "finished onboarding doesn't come back")
    }
}

// Snapshot attachments contain only test fixtures from the disposable simulator.
private extension XCTestCase {
    func capture(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
    }
}

final class DeviceOnlyUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testActivityByAppRequiresAnExplicitRead() {
        let app = launch(["-shot", "today"])
        let button = app.buttons["Activity by app"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 18))
        if !button.isHittable { app.swipeUp() }
        button.tapWhenReady()
        XCTAssertTrue(app.navigationBars["Activity by app"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["View shared activity"].isEnabled)
        XCTAssertFalse(app.buttons["Refresh activity"].exists)
        capture("Existing setup")
        app.buttons["Done"].firstMatch.tapWhenReady()
        XCTAssertTrue(button.hittable(within: 8))
        XCTAssertTrue(app.buttons["Set up ring"].firstMatch.exists)
    }

    func testActivityByAppKeepsSourcesAndMissingTypesSeparate() {
        let app = launch(["-shot", "sources", "-shotState", "illustration"])
        app.buttons["View shared activity"].tapWhenReady(20)
        let picker = app.descendants(matching: .any)["Activity source"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        app.buttons["Active kcal"].firstMatch.tapWhenReady()
        capture("Activity sources")
        picker.tapWhenReady()
        app.buttons["Example watch"].firstMatch.tapWhenReady()
        XCTAssertTrue(app.staticTexts["No active energy shared by this source."].waitForExistence(timeout: 8))
        app.buttons["Steps"].firstMatch.tapWhenReady()
        XCTAssertFalse(app.staticTexts["No active energy shared by this source."].exists)
        // A simulated Home press can leave Ring in front on the Duo.
        // Switch apps on the disposable simulator and verify the transition.
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        defer { settings.terminate() }
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended,
                      "Expected Ring in the background, got state \(app.state.rawValue)")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(picker.waitForNonExistence(timeout: 8), "Switching apps cleared the source list")
        let view = app.buttons["View shared activity"]
        if !view.exists { app.swipeDown() }
        XCTAssertTrue(view.waitForExistence(timeout: 10), "A new read requires a tap")
    }

    /// The person whose ring won't sync can send the connection record from where the failure shows.
    func testAFailedSyncOffersTheReport() {
        var app = launch(["-shot", "today", "-shotState", "error"])
        XCTAssertTrue(app.buttons["Send report"].waitForExistence(timeout: 20))
        capture("Failed sync today")
        app.buttons["Send report"].tapWhenReady()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 15), "The share sheet opens")
        app.terminate()
        app = launch(["-shot", "ring", "-shotState", "error"])
        XCTAssertTrue(app.buttons["Send report"].waitForExistence(timeout: 20))
        capture("Failed sync ring")
    }

    func testAdvancedHasNoFolderLogOrPreviousUser() {
        let app = launch(["-shot", "advanced"])
        XCTAssertTrue(app.navigationBars["Advanced"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Move from another iPhone"].exists)
        for button in ["Move to a new iPhone", "Earlier keys", "Log", "Choose folder", "Pause for the Mac (2 hours)"] {
            XCTAssertFalse(app.buttons[button].exists)
        }
        let record = app.buttons["Connection record"]
        for _ in 0..<4 where !record.isInReach { app.swipeUp() }
        record.tapWhenReady()
        XCTAssertTrue(app.navigationBars["Connection record"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Share record"].exists)
        capture("Connection record")
        app.buttons["BackButton"].firstMatch.tapWhenReady()
        let move = app.buttons["Move from another iPhone"]
        for _ in 0..<4 where !move.isInReach { app.swipeDown() }
        move.tapWhenReady()
        XCTAssertTrue(app.buttons["Scan reply"].waitForExistence(timeout: 15))
        app.buttons["Cancel"].tapWhenReady()
        XCTAssertFalse(app.buttons["Move to a new iPhone"].exists)
    }

    func testEraseExplainsKeyLossAndCanBeCancelled() {
        let app = launch(["-shot", "ring"])
        let privacy = app.buttons["Data & Privacy"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 20))
        if !privacy.isHittable { app.swipeUp() }
        privacy.tapWhenReady()
        let erase = app.buttons["Erase Local Ring data on this iPhone"]
        for _ in 0..<7 where !erase.isInReach { app.swipeUp() }
        erase.tapWhenReady()
        XCTAssertTrue(app.buttons["Erase data and pairing keys"].waitForExistence(timeout: 5))
        capture("Erase warning")
        app.alerts.buttons["Cancel"].firstMatch.tapWhenReady()
        XCTAssertTrue(erase.hittable(within: 8))
    }

    func testCalibrationStartsWithoutBorrowedCorrections() {
        let app = launch(["-shot", "calibration"])
        XCTAssertTrue(app.navigationBars["Calibration"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No qualifying periods'")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Meets criteria"].exists)
    }
}

final class TrendsVoiceOverUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testDaysReadAsTheyShow() {
        let app = launch(["-shot", "trends", "-shotState", "illustration", "-trendDays", "30"])
        let days = app.descendants(matching: .any).matching(NSPredicate(
            format: "label MATCHES '^(Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday), [A-Z][a-z]+ [0-9]{1,2}$'"))
        XCTAssertTrue(days.firstMatch.waitForExistence(timeout: 30), "days are named")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(
            format: "label MATCHES 'Steps chart, [0-9]+ days, goal [0-9,]+.*'")).firstMatch.exists, "the steps goal is read out")
        let values = days.allElementsBoundByIndex.prefix(60).compactMap { $0.value as? String }
        XCTAssertFalse(values.isEmpty)
        // Sleep reads as hours and minutes; nothing reads as a long decimal.
        XCTAssertTrue(values.contains { $0.range(of: #"^\d+h \d{2}m"#, options: .regularExpression) != nil }, "\(values.prefix(8))")
        XCTAssertFalse(values.contains { $0.range(of: #"\.\d{3,}"#, options: .regularExpression) != nil }, "\(values.prefix(8))")
    }
}

final class SlowSyncUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// The ring takes 20 s to answer: the charger tip comes while the sync is still trying, and
    /// goes once the ring is found, before the sync ends.
    func testChargerTipComesAndGoes() {
        let app = launch(["-shot", "today", "-shotState", "searching"])
        let tip = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Still looking for your ring'")).firstMatch
        let syncing = app.buttons["Syncing"].firstMatch
        XCTAssertTrue(syncing.waitForExistence(timeout: 10))
        XCTAssertFalse(tip.exists, "not before a connection normally takes")
        XCTAssertTrue(tip.waitForExistence(timeout: 18))
        XCTAssertTrue(syncing.exists, "still trying")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Slow sync"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(tip.waitForNonExistence(timeout: 12))
        XCTAssertTrue(syncing.exists, "gone because the ring answered, not because the sync ended")
    }
}
