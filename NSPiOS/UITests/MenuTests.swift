import XCTest

/// The menu of a game (hold the cartridge), with the sample games of scripts/ui_shots.sh, while a build reports progress.
final class MenuTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() { continueAfterFailure = false }

    /// Opens the case of a game and holds its cartridge.
    private func openMenu(_ game: String, cartridge: String, _ more: [String]) {
        app.launchArguments = ["-appLanguage", "en", "-updateAutoCheck", "NO", "-demoTab", "games", "-gamesLayout", "cases",
                               "-demoOpen", "YES", "-demoGame", game, "-demoBuild", "YES"] + more
        app.launch()
        XCTAssertTrue(app.buttons["Close case"].waitForExistence(timeout: 40), "the case did not open")
        sleep(3)
        let card = app.buttons[cartridge].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "no cartridge")
        card.press(forDuration: 1.5)
        XCTAssertTrue(app.buttons["Mods"].waitForExistence(timeout: 10), "the menu did not open")
        sleep(1)
    }

    private func shot(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
    }

    func testOnlyUsableEntriesWhileBuilding() {
        openMenu("010000000ABC2000", cartridge: "Cancel build", ["-demoBuilding", "010000000ABC2000"])
        shot("building")
        for name in ["Mods", "Own cover…", "Logs"] {
            XCTAssertTrue(app.buttons[name].firstMatch.isHittable && app.buttons[name].firstMatch.isEnabled, name)
        }
        for name in ["Play", "Play on TV (AirPlay)", "Reload shaders", "Rebuild", "Install update…", "Other files", "Delete"] {
            XCTAssertFalse(app.buttons[name].exists, name)
        }
        let cancel = app.buttons.matching(NSPredicate(format: "label == 'Cancel build'")).allElementsBoundByIndex
        XCTAssertTrue(cancel.contains { $0.isHittable && $0.frame.minY > app.buttons["Logs"].firstMatch.frame.minY }, "Cancel build")
    }

    func testLongMenuScrolls() { scroll("010000000ABC2000", cartridge: "Play", end: "Delete", []) }

    /// The game being built shows the progress itself: its case is redrawn all the time while the menu is open.
    func testLongMenuScrollsWhileBuilding() {
        scroll("010000000ABC4000", cartridge: "Cancel build", end: "Cancel build", ["-demoBuilding", "010000000ABC4000"])
    }

    /// The menu entry can be touched (the cartridge may have the same label, but is much taller)
    private func reached(_ entry: String) -> Bool {
        app.buttons.matching(NSPredicate(format: "label == %@", entry)).allElementsBoundByIndex.contains { $0.isHittable && $0.frame.height < 200 }
    }

    private func scroll(_ game: String, cartridge: String, end: String, _ more: [String]) {
        // Largest text: the menu is longer than the space for it
        openMenu(game, cartridge: cartridge, more + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        shot("long-top")
        let first = app.buttons["Mods"].firstMatch
        let before = first.frame.minY
        XCTAssertFalse(reached(end), "the menu is not too long, the test shows nothing")
        for _ in 0..<4 where !(reached(end)) {
            let from = app.buttons["Logs"].firstMatch.exists && app.buttons["Logs"].firstMatch.isHittable ? app.buttons["Logs"].firstMatch : first
            let point = from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            point.press(forDuration: 0.05, thenDragTo: point.withOffset(CGVector(dx: 0, dy: -220)))
            sleep(1)
        }
        shot("long-scrolled")
        XCTAssertTrue(reached(end), "the end of the menu cannot be reached")
        sleep(3)   // the progress changes about ten times: the menu must stay where it is
        shot("long-later")
        XCTAssertTrue(reached(end) && (!first.exists || first.frame.minY < before), "the menu jumped back")
    }
}
