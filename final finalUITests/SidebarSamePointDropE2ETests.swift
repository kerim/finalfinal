//
//  SidebarSamePointDropE2ETests.swift
//  final finalUITests
//
//  t-15517e5d: a second drag in the Outline sidebar that ends at exactly the same point inside its target card as an earlier drag
//  (in the same launch) must still reorder the sections.
//
//  The bug: the sidebar's drop delegates (`SectionDropDelegate`, `EndDropDelegate`, OutlineSidebar+DropDelegates.swift) refused a
//  drop whose point equalled the last drop's point, and that remembered point (`OutlineSidebar.lastDropLocation`) was never
//  forgotten. The point is local to the card the drop lands on, so any later drag that ended on the same spot of ANY card (or the
//  same spot of the same card) was dropped silently: no reorder, no message. A real mouse almost never lands on the same point
//  twice; a UI test always does. Fix: the remembered point is cleared when a new drag starts.
//
//  The unit tests cannot reach this (a `DropInfo` cannot be built outside a real SwiftUI drag), so it needs the running app. What a
//  person does, in one launch, on four one-level sections Alpha, Bravo, Charlie, Delta (each a heading and one short paragraph):
//    1. drags Alpha's card and lets it go on Charlie's title, a fixed number of points in from the title's left edge and half way
//       down it (the lower part of the card: "insert after Charlie"). Hand-worked result: Bravo, Charlie, Alpha, Delta.
//    2. drags Bravo's card and lets it go on EXACTLY the same spot of Charlie's card (the same offset from the title's top-left
//       corner; Charlie's card has only moved one slot up, so the point local to the card is the same). Hand-worked result:
//       Charlie, Bravo, Alpha, Delta. On the old code this second drop was ignored and the order stayed Bravo, Charlie, Alpha,
//       Delta. Only if that happens, a control drag at ANOTHER spot of Charlie's card is made, to tell "the same-point drop was
//       ignored" from "drags do not work here at all"; the control's result is printed in the failure message.
//  The order is read from the block table (the headings by sortOrder, polled: an editor-first reorder shows on screen at once and
//  its rows follow through the write queue) and from the sidebar's own cards (their order on screen, read from their frames).
//
//  How it follows the recorded e2e-verify lessons: sidebar cards are non-hittable, so the drag is a coordinate press-and-drag
//  (`press(forDuration:thenDragTo:withVelocity:thenHoldForDuration:)`, the proven shape of `rqDrag` and `dragSidebarCard`); the
//  drop point is built from the target title's top-left corner plus whole-point offsets, never a fractional normalized offset, so
//  that the point local to the card is exactly equal in the two drags (a fraction could differ in the last bit between two card
//  positions, and the old code compared with `==`); every card is checked to lie inside the sidebar's visible band before a drag;
//  editor readiness is real content, not the word count; every wait is a bound poll; the still is attached before the assertion.
//
//  NOT RUN by the coder (compile only): the driver runs it in the VM, `scripts/vmtest/vmtest run --scope
//  "final finalUITests/SidebarSamePointDropE2ETests/testSecondDragEndingAtTheSamePointInTheSameCardStillReorders"`.
//

import XCTest

final class SidebarSamePointDropE2ETests: XCTestCase {
    var app: XCUIApplication!

    /// All one level (`#`), so no horizontal zone can turn a drop into a level change, and the order is the only thing a drag changes.
    static let titles = ["Alpha", "Bravo", "Charlie", "Delta"]

    static var seedMarkdown: String {
        titles.map { "# \($0)\n\n\($0) paragraph text." }.joined(separator: "\n\n")
    }

    /// Hand-worked: Alpha dropped after Charlie, from Alpha, Bravo, Charlie, Delta.
    static let afterFirstDrag = ["Bravo", "Charlie", "Alpha", "Delta"]
    /// Hand-worked: Bravo dropped after Charlie, from Bravo, Charlie, Alpha, Delta.
    static let afterSecondDrag = ["Charlie", "Bravo", "Alpha", "Delta"]

    /// The drop point: whole points from the target title's top-left corner. The title is about 28 pt tall and sits in the lower
    /// 70% of its card, so a point 14 pt down it is in the "insert after" zone, and 8 pt in from its left edge is in the
    /// leftmost horizontal zone (level 1) of a 300 pt sidebar.
    static let sameSpot = CGVector(dx: 8, dy: 14)
    /// The control drag's other spot, still on the title (so still "insert after") but not the same point.
    static let otherSpot = CGVector(dx: 30, dy: 18)

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.targetApp()
        app.terminate()
        try TestFixtureHelper.setupFixture(from: self)
        FixtureDatabase.seedMarkdown(fixturePath: TestFixtureHelper.fixturePath, markdown: Self.seedMarkdown)
    }

    override func tearDownWithError() throws {
        app.terminate()
        TestFixtureHelper.cleanupFixture()
    }

    // MARK: - The test

    func testSecondDragEndingAtTheSamePointInTheSameCardStillReorders() throws {
        app.launchForTesting(fixturePath: TestFixtureHelper.fixturePath)
        XCTAssertTrue(app.editorArea.waitForExistence(timeout: 15), "TEST-SETUP: the editor area did not appear")
        // The status-bar word count reads "0 words" before the editor exists, so it is no readiness signal: wait for real content.
        XCTAssertNotNil(
            app.editorStaticText(startingWith: "Alpha paragraph text", timeout: 45),
            "TEST-SETUP: the editor never showed the first paragraph, so the page is not ready"
        )
        XCTAssertTrue(
            waitFor(timeout: 30) { headingTitles() == Self.titles },
            "TEST-SETUP: the block table's headings are \(headingTitles()), expected \(Self.titles)"
        )
        XCTAssertTrue(
            waitFor(timeout: 15) { sidebarOrder() == Self.titles },
            "TEST-SETUP: the sidebar's cards are in the order \(sidebarOrder()), expected \(Self.titles)"
        )

        // 1. Alpha after Charlie.
        let firstDrop = dragCard("Alpha", after: "Charlie", spot: Self.sameSpot)
        let firstApplied = waitFor(timeout: 20) { headingTitles() == Self.afterFirstDrag }
        let firstSidebar = waitFor(timeout: 10) { sidebarOrder() == Self.afterFirstDrag }
        attachEvidenceScreenshot(app.screenshot(), name: "1-after-first-drag")
        attachText("1-first-drag", "drop \(firstDrop); block table \(headingTitles()); sidebar \(sidebarOrder())")
        XCTAssertTrue(
            firstApplied,
            "TEST-SETUP: the first drag (Alpha after Charlie) did not reorder the block table to \(Self.afterFirstDrag); it reads "
                + "\(headingTitles()). The drag mechanics did not work, so the same-point check below cannot be made"
        )
        XCTAssertTrue(firstSidebar, "the sidebar's cards after the first drag read \(sidebarOrder()), expected \(Self.afterFirstDrag)")

        // 2. Bravo after Charlie, at exactly the same spot of Charlie's card.
        let secondDrop = dragCard("Bravo", after: "Charlie", spot: Self.sameSpot)
        let secondApplied = waitFor(timeout: 20) { headingTitles() == Self.afterSecondDrag }
        let secondSidebar = waitFor(timeout: 10) { sidebarOrder() == Self.afterSecondDrag }
        attachEvidenceScreenshot(app.screenshot(), name: "2-after-second-drag-same-spot")
        attachText("2-second-drag", "drop \(secondDrop); block table \(headingTitles()); sidebar \(sidebarOrder())")

        if !secondApplied {
            // Control, only on the failing path: the same drag at ANOTHER spot of the same card.
            let controlDrop = dragCard("Bravo", after: "Charlie", spot: Self.otherSpot)
            let controlApplied = waitFor(timeout: 20) { headingTitles() == Self.afterSecondDrag }
            attachEvidenceScreenshot(app.screenshot(), name: "3-control-drag-other-spot")
            attachText("3-control-drag", "drop \(controlDrop); block table \(headingTitles()); sidebar \(sidebarOrder())")
            let controlVerdict = controlApplied
                ? "DID reorder it (so only the same-spot drop was ignored)"
                : "did NOT reorder it either (so drags do not work here at all)"
            XCTFail(
                "SECOND DRAG IGNORED: the second drag (Bravo after Charlie), ending at exactly the same spot of Charlie's card as the "
                    + "first (first drop \(firstDrop), second drop \(secondDrop)), left the block table at \(headingTitles()) instead "
                    + "of \(Self.afterSecondDrag). A control drag ending at another spot of the same card \(controlVerdict). "
                    + "t-15517e5d: the sidebar forgot to clear its last drop point when a new drag started"
            )
            return
        }
        XCTAssertTrue(
            secondSidebar,
            "the sidebar's cards after the second drag read \(sidebarOrder()), expected \(Self.afterSecondDrag) (the block table did reorder)"
        )
    }

    // MARK: - Driving the sidebar

    /// The sidebar's scroll view (cards are scoped to it, not to the whole `outline-sidebar` group: a zoom breadcrumb there carries a
    /// section's title too).
    private var sidebarScroll: XCUIElement { app.groups["outline-sidebar"].scrollViews.firstMatch }

    /// A card's title text. Matches `label` and `value`: the card's title lives in `value`.
    private func sidebarCard(_ title: String) -> XCUIElement {
        sidebarScroll.descendants(matching: .staticText)
            .matching(NSPredicate(format: "label == %@ OR value == %@", title, title))
            .firstMatch
    }

    /// Drags the card `moved` and lets it go `spot` points from the top-left corner of the title of the card `target`. Returns the
    /// absolute screen point it ended at, for the log.
    @discardableResult
    private func dragCard(_ moved: String, after target: String, spot: CGVector) -> String {
        let source = sidebarCard(moved)
        let targetCard = sidebarCard(target)
        XCTAssertTrue(source.waitForExistence(timeout: 10), "TEST-SETUP: the card \"\(moved)\" is not in the sidebar")
        XCTAssertTrue(targetCard.waitForExistence(timeout: 10), "TEST-SETUP: the card \"\(target)\" is not in the sidebar")
        app.waitForStableFrame(source)
        app.waitForStableFrame(targetCard)
        // A card can exist in the accessibility tree and still lie outside the visible band (a click there lands on nothing).
        let band = XCUIApplication.describeFrame(sidebarScroll.frame)
        let sourceFrame = XCUIApplication.describeFrame(source.frame)
        let targetFrame = XCUIApplication.describeFrame(targetCard.frame)
        XCTAssertTrue(
            sidebarScroll.frame.contains(source.frame) && sidebarScroll.frame.contains(targetCard.frame),
            "TEST-SETUP: a card lies outside the sidebar's visible band (sidebar \(band), \"\(moved)\" \(sourceFrame), \"\(target)\" \(targetFrame))"
        )
        // Whole points from the title's top-left corner (exact arithmetic), never a fractional normalized offset.
        let dropPoint = targetCard.coordinate(withNormalizedOffset: .zero).withOffset(spot)
        let grab = source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let screenPoint = dropPoint.screenPoint
        let description = "(\(screenPoint.x), \(screenPoint.y)) = \"\(target)\" title \(targetFrame) + (\(spot.dx), \(spot.dy))"
        XCTAssertTrue(
            sidebarScroll.frame.contains(screenPoint),
            "TEST-SETUP: the drop point \(description) lies outside the sidebar \(band)"
        )
        app.activateAndWaitForForeground()
        grab.press(forDuration: 0.5, thenDragTo: dropPoint, withVelocity: .slow, thenHoldForDuration: 0.3)
        return description
    }

    // MARK: - Reading the result

    /// The block table's headings (Notes and Bibliography left out), in order, as bare titles. The database is safe to read while the
    /// app is open (WAL mode).
    private func headingTitles() -> [String] {
        FixtureDatabase.read(
            fixturePath: TestFixtureHelper.fixturePath,
            sql: "SELECT markdownFragment FROM block WHERE blockType = 'heading' AND isNotes = 0 AND isBibliography = 0 "
                + "ORDER BY sortOrder, id;"
        )
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map { String($0.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// The titles of the sidebar's cards, top to bottom (the cards' frames, read fresh).
    private func sidebarOrder() -> [String] {
        Self.titles
            .compactMap { title -> (String, CGFloat)? in
                let card = sidebarCard(title)
                return card.exists ? (title, card.frame.minY) : nil
            }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
    }

    // MARK: - Small helpers

    /// Polls `condition` until it holds or `timeout` seconds pass; returns whether it held.
    private func waitFor(timeout: TimeInterval, pollInterval: TimeInterval = 0.25, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: pollInterval))
        }
    }

    private func attachText(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
