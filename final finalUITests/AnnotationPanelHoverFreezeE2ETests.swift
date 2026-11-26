//
//  AnnotationPanelHoverFreezeE2ETests.swift
//  final finalUITests
//
//  Reproduction attempt for t-39912ef5: a possible hang in the Annotations panel. The panel's list is a
//  ScrollView { LazyVStack } of variable-height cards (AnnotationPanel.swift, `annotationList`), and every
//  card has an `.onHover` that flips a state value which shows or hides its delete button
//  (AnnotationCardView.swift). That is the shape of docs/lessons/swiftui-lazyvstack-hover-layout-hang.md, the
//  Version History hang of t-65f85d38 (VersionHistoryHoverFreezeE2ETests.swift). Whether the panel can hang
//  the same way is not known; this test hovers a long, varied list the way a user would and measures.
//
//  Detection without in-app instrumentation, as in the Version History test: XCUITest waits for the app to
//  go idle around every hover, scroll and query, so on a wedged app those calls block and elapsed time is the
//  signal. Every hover and scroll is timed and fails past 20 s, and a final bounded query (the panel's
//  "Document Notes" header, after scrolling back to the top) fails past 30 s. Every accessibility lookup is
//  bounded too: 60 s for one lookup of the cards on screen, 90 s for a setup wait, so a wedged app produces a
//  timed failure (with the screenshot and `sample` stack below) instead of the runner's cap killing the run.
//  Each lookup is also recorded in the timing list as "(lookup)". tearDown attaches the timing list on
//  success and failure, and on a wedged app force-quits it and attaches a screenshot and a `sample` stack.
//
//  A lookup is ONE accessibility snapshot walked in Swift, never a per-element walk. Every `element(boundBy:)`,
//  `.exists`, `.value`, `.label` or `.frame` on a live element asks the app's accessibility tree again, so
//  reading the cards one element at a time took 27-51 s per lookup in the VM (about 55 lookups) and the first
//  version of this test was cut off by the runner's cap without the app ever failing to answer (diagnosed
//  2026-11-21). A pointer move is made by coordinate from the frame the last snapshot gave.
//
//  A pass means this path did not hang in this run, not that the panel cannot hang.
//
//  Book: 12 chapters ("Panel Section NN"), 7 inline annotations each (comment, task and reference in turn),
//  84 cards in all, each "Panel card NN" followed by one to six sentences so the card heights differ, plus
//  three Document Notes.
//
import XCTest
import AppKit

final class AnnotationPanelHoverFreezeE2ETests: XCTestCase {
    var app: XCUIApplication!
    var launched = false
    var appMayBeHung = false
    var stopped = false
    /// Number of the card hovered last: tells `reveal` which way to scroll when no card is on screen to go by.
    var lastCard = 1
    /// The panel scroll view's frame, read once at setup (the window never resizes during the test), so no step
    /// has to ask the live scroll view for it again.
    var viewport = CGRect.zero
    /// One line per timed interaction (hover, scroll, lookup, final query), every lookup's card count, and the
    /// slowest of the timed ones; attached at teardown on success and failure so a slow-but-passing run is visible.
    var timings: [String] = []
    var longestTimed: (what: String, seconds: TimeInterval) = ("(none)", 0)
    /// Raw sqlite3 output of the most recent row-count query, for failure messages.
    var lastDBOutput = ""

    static let bundleId = "com.kerim.final-final.testhost"   // UITestHelpers.targetApp()
    static let chapterCount = 12
    static let cardsPerChapter = 7
    static let cardCount = chapterCount * cardsPerChapter
    static let cardPrefix = "Panel card "
    static let annotationTypes = ["comment", "task", "reference"]
    static let words = ["alpha", "brook", "cedar", "delta", "ember", "fjord", "garnet", "harbor",
                        "island", "juniper", "kernel", "lantern", "meadow", "nectar", "orchard", "prairie"]
    static let documentNotes = [
        "Panel note 01 Remember to check the second chapter against the archive.",
        "Panel note 02 A reference for the whole book. Keep it in view while revising.",
        "Panel note 03 Open question about the order of the middle chapters."
    ]

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.targetApp()
        app.terminate()
        try TestFixtureHelper.setupFixture(from: self)
    }

    override func tearDownWithError() throws {
        let failed = !(testRun?.hasSucceeded ?? false)
        if launched { attachTimings() }
        if launched && (failed || appMayBeHung) {
            // XCUIScreen + Process only -- never the (possibly wedged) app's AX tree.
            attachEvidenceScreenshot(XCUIScreen.main.screenshot(), name: "annotation-panel-hover screen at teardown")
            attachSample(name: "annotation-panel-hover sample of app")
        }
        if failed || appMayBeHung {
            NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleId).forEach { $0.forceTerminate() }
        }
        app.terminate()
        TestFixtureHelper.cleanupFixture()
    }

    // MARK: - The test

    /// Hover card 01; ten times scroll the panel down 400 pt and hover the first card on screen; hover the last
    /// card (84); sweep back up with no rest over cards 80, 60, 40, 20 and 01; then hover 84 and 83 again.
    func testHoverAcrossAnnotationCardsDoesNotFreeze() throws {
        guard let panel = prepareAnnotationsPanel() else { return }

        appMayBeHung = true   // from here a wedge is possible (hover, or the scrolling between hovers)
        if !hoverCard(1, rest: 1.0, in: panel) { return }
        recordHoverEvidence(forCard: 1, in: panel)

        if !scrollDownHoveringFirstVisibleCard(in: panel) { return }

        if !hoverCard(Self.cardCount, rest: 0.5, in: panel) { return }
        if !sweepBackUp(in: panel) { return }

        assertResponsive(panel, after: "the whole hover sequence")
        if stopped { return }
        attachEvidenceScreenshot(app.screenshot(), name: "annotation-panel-hover app after the sequence")
        appMayBeHung = false
    }

    // MARK: - Setup

    /// Seeds the book and the Document Notes, launches, makes the panel visible, waits for card 01 and the
    /// seeded row count, and returns the panel's scroll view. Nil once a failure was recorded.
    private func prepareAnnotationsPanel() -> XCUIElement? {
        FixtureDatabase.seedMarkdown(fixturePath: TestFixtureHelper.fixturePath, markdown: Self.seed())
        for (index, text) in Self.documentNotes.enumerated() {
            seedDocumentNote(id: "e2e-panel-note-\(index)-\(shortUUID())", type: Self.annotationTypes[index % 3], text: text)
        }
        app.launchForTesting(fixturePath: TestFixtureHelper.fixturePath)
        launched = true
        // Every wait below runs inside `timed(limit: 90)`: a wedged app ends in a timed failure (with the
        // teardown screenshot and stack sample), never in the runner's cap.
        guard timed("waiting for the editor and its word count", limit: 90, {
            XCTAssertTrue(self.app.editorArea.waitForExistence(timeout: 30), "Editor area should appear")
            XCTAssertTrue(self.app.staticTexts["status-bar-word-count"].waitForValue("CONTAINS 'words'", timeout: 30),
                          "Status bar should show a word count")
        }) else { return nil }

        guard timed("making the Annotations panel visible", limit: 90, { self.ensureAnnotationsPanelVisible() }) else { return nil }
        // The seeded rows are the premise of the whole test: all 84 inline annotations must have been parsed.
        var settled = false
        guard timed("waiting for the seeded annotation rows to be parsed", limit: 90, {
            settled = self.poll(timeout: 45) { self.inlineAnnotationCount() == Self.cardCount }
        }) else { return nil }
        XCTAssertEqual(inlineAnnotationCount(), Self.cardCount,
                       "SETUP FAULT: the inline annotation rows were not all parsed (settled=\(settled), "
                       + "last sqlite3 output: \"\(lastDBOutput)\")")
        // Content-addressed readiness: the first card must show in the panel before anything is hovered.
        var firstCardShown = false
        guard timed("waiting for card 01 to show in the Annotations panel", limit: 90, {
            firstCardShown = self.poll(timeout: 60) {
                (self.lookupCards(in: self.panelScope(), "lookup of the cards on screen (setup)") ?? [])
                    .contains { $0.number == 1 }
            }
        }) else { return nil }
        XCTAssertTrue(firstCardShown, "SETUP FAULT: card 01 never showed in the Annotations panel")

        let scrollView = panelScope().scrollViews.firstMatch
        var frame = CGRect.zero
        guard timed("locating the Annotations panel's scroll view", limit: 90, {
            XCTAssertTrue(scrollView.waitForExistence(timeout: 10), "SETUP FAULT: the Annotations panel has no scroll view")
            frame = scrollView.frame
        }) else { return nil }
        timings.append("(setup)  panel scroll view frame \(frame)")
        guard frame.height > 100 else {
            XCTFail("SETUP FAULT: the panel scroll view is too small to scroll or hover in: \(frame)")
            return nil
        }
        viewport = frame
        return scrollView
    }

    /// 12 chapters of 7 paragraphs, each paragraph followed by an inline annotation line.
    static func seed() -> String {
        var parts: [String] = []
        for chapter in 1...chapterCount {
            parts.append(String(format: "# Panel Section %02d", chapter))
            for slot in 0..<cardsPerChapter {
                let number = (chapter - 1) * cardsPerChapter + slot + 1
                parts.append("Body paragraph \(slot + 1) of section \(chapter), so the editor has text around each mark.")
                parts.append("<!-- ::\(annotationTypes[number % 3]):: \(cardText(number)) -->")
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// "Panel card NN" and one to six sentences (the count follows the number), so card heights vary from one
    /// line to a card cut off at three lines with a "More" row.
    static func cardText(_ number: Int) -> String {
        let sentenceCount = 1 + (number * 5) % 6
        var cursor = number * 7
        var sentences: [String] = []
        for sentence in 0..<sentenceCount {
            let length = 6 + (cursor + sentence) % 5
            var parts: [String] = []
            for _ in 0..<length {
                parts.append(words[cursor % words.count])
                cursor += 3
            }
            parts[0] = parts[0].capitalized
            sentences.append(parts.joined(separator: " ") + ".")
        }
        return String(format: "\(cardPrefix)%02d ", number) + sentences.joined(separator: " ")
    }

    /// The card's number from its text (`"Panel card 07 Alpha ..."` is 7), nil for any other text.
    static func cardNumber(in text: String) -> Int? {
        let parts = text.split(separator: " ", maxSplits: 3)
        guard parts.count >= 3, parts[0] == "Panel", parts[1] == "card" else { return nil }
        return Int(parts[2])
    }

    // MARK: - Panel queries (one accessibility snapshot per lookup, each bounded by `timed`)

    private func panelScope() -> XCUIElement { app.groups["annotations-panel"] }

    /// One card of the panel's lazy list as the accessibility tree shows it right now.
    private struct RealizedCard {
        let number: Int
        let frame: CGRect
    }

    /// Every node below `snapshot`, depth first. Plain Swift over one snapshot: no live accessibility query.
    private static func flatten(_ snapshot: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
        var nodes: [XCUIElementSnapshot] = []
        for child in snapshot.children {
            nodes.append(child)
            nodes.append(contentsOf: flatten(child))
        }
        return nodes
    }

    /// The cards the panel's lazy list currently has in the accessibility tree, with their text and frames, from ONE
    /// snapshot of `scope` (a thrown error is recorded in the timings and gives []). The snapshot's static texts are
    /// matched in Swift, never with a `BEGINSWITH` predicate: that operator throws on an element whose value is not
    /// a string (the editor's headings carry an NSNumber), and the text is read from `value` first (SwiftUI text
    /// keeps its content there), then `label`.
    private func realizedCards(in scope: XCUIElement) -> [RealizedCard] {
        let snapshot: XCUIElementSnapshot
        do {
            snapshot = try scope.snapshot()
        } catch {
            timings.append("(lookup) the snapshot of the panel failed: \(error)")
            return []
        }
        var found: [RealizedCard] = []
        for node in Self.flatten(snapshot) where node.elementType == .staticText {
            let value = (node.value as? String) ?? ""
            let text = value.isEmpty ? node.label : value
            guard text.hasPrefix(Self.cardPrefix), let number = Self.cardNumber(in: text) else { continue }
            found.append(RealizedCard(number: number, frame: node.frame))
        }
        timings.append("(lookup) \(found.count) cards in the accessibility tree")
        return found
    }

    /// One bounded lookup: `realizedCards` inside `timed(limit: 60)`. Nil when the lookup itself ran past 60 s (the
    /// failure is recorded and `stopped` is set).
    private func lookupCards(in scope: XCUIElement, _ what: String = "lookup of the cards on screen") -> [RealizedCard]? {
        var cards: [RealizedCard] = []
        guard timed(what, limit: 60, { cards = self.realizedCards(in: scope) }) else { return nil }
        return cards
    }

    /// The topmost card whose middle lies inside the panel's viewport; polled for a few seconds because the tree can
    /// be briefly empty right after a scroll. Nil if none shows up, or if a lookup ran past its limit (`stopped`).
    private func firstVisibleCard(in scrollView: XCUIElement) -> RealizedCard? {
        var result: RealizedCard?
        _ = poll(timeout: 8) {
            guard let cards = self.lookupCards(in: scrollView, "lookup of the cards on screen (after a scroll)") else { return true }
            result = cards
                .filter { self.viewport.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
                .min { $0.frame.minY < $1.frame.minY }
            return result != nil
        }
        return result
    }

    /// Scrolls the panel until the middle of card `number` lies inside the viewport and returns the card as the last
    /// snapshot showed it; nil if not found after 80 steps or if a timed interaction or lookup failed (`stopped`).
    /// Negative deltaY scrolls down. Steps are 400 pt, less than the viewport, so no card can be jumped over.
    private func reveal(_ number: Int, in scrollView: XCUIElement) -> RealizedCard? {
        for _ in 0..<80 {
            guard let realized = lookupCards(in: scrollView, "lookup of the cards on screen (looking for card \(number))") else { return nil }
            let delta: CGFloat
            if let card = realized.first(where: { $0.number == number }) {
                // Reachable by a hover: the middle of the card text (where the pointer lands) is inside the viewport.
                if viewport.contains(CGPoint(x: card.frame.midX, y: card.frame.midY)) { return card }
                let needed = card.frame.minY - (viewport.minY + 40)
                delta = -max(-400, min(400, needed))
            } else {
                let reference = realized.first?.number ?? lastCard
                delta = number > reference ? -400 : 400
            }
            guard timed("scrolling the panel toward card \(number)", { scrollView.scroll(byDeltaX: 0, deltaY: delta) }) else { return nil }
        }
        return nil
    }

    /// Moves the pointer to the middle of the card's text, by coordinate from the frame the last snapshot gave: no
    /// live element is looked up for the card. The offset is measured from the scroll view's top-left corner.
    private func hover(_ card: RealizedCard, in scrollView: XCUIElement) {
        scrollView.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: card.frame.midX - viewport.minX, dy: card.frame.midY - viewport.minY))
            .hover()
    }

    private func hoverCard(_ number: Int, rest: TimeInterval, in scrollView: XCUIElement) -> Bool {
        guard let card = reveal(number, in: scrollView) else {
            if !stopped { XCTFail("SETUP FAULT: could not bring card \(number) into view after 80 scroll steps") }
            return false
        }
        guard timed("hovering card \(number)", { self.hover(card, in: scrollView) }) else { return false }
        lastCard = number
        if rest > 0 { RunLoop.current.run(until: Date().addingTimeInterval(rest)) }
        return true
    }

    /// Evidence, not a gate: whether hovering the card revealed its delete button (a button inside the panel, to
    /// the right of the card text and level with it), and a still of the panel while the card is hovered. The
    /// geometric button lookup follows AnnotationDeleteE2ETests and is unproven for multi-line cards, so a miss
    /// is recorded rather than failed; the freeze signal does not depend on it.
    private func recordHoverEvidence(forCard number: Int, in scrollView: XCUIElement) {
        guard let cards = lookupCards(in: scrollView, "lookup of the cards on screen (evidence)") else { return }
        guard let cardFrame = cards.first(where: { $0.number == number })?.frame else {
            timings.append("(evidence) card \(number) was not in the accessibility tree after the hover")
            return
        }
        // The buttons of the panel come from one snapshot per poll, like the cards.
        var revealed = false
        guard timed("lookup of the panel's buttons (evidence)", limit: 60, {
            _ = self.poll(timeout: 3) {
                guard let snapshot = try? self.panelScope().snapshot() else { return false }
                for button in Self.flatten(snapshot) where button.elementType == .button {
                    let frame = button.frame
                    if frame.width > 0, frame.minX >= cardFrame.maxX - 4,
                       frame.midY >= cardFrame.minY - 10, frame.midY <= cardFrame.maxY + 10 {
                        revealed = true
                        return true
                    }
                }
                return false
            }
        }) else { return }
        timings.append("(evidence) hovering card \(number) revealed its delete button: \(revealed ? "yes" : "no")")
        attachEvidenceScreenshot(app.screenshot(), name: "annotation-panel-hover first card hovered")
    }

    private func assertResponsive(_ scrollView: XCUIElement, after what: String) {
        // The Document Notes header is the first item of a lazy list, so go back to the top before asking for it.
        let header = panelScope().staticTexts
            .matching(NSPredicate(format: "label == %@ OR value == %@", "Document Notes", "Document Notes"))
        for _ in 0..<20 {
            var headerShown = false
            guard timed("looking for the Document Notes header", limit: 60, { headerShown = header.element(boundBy: 0).exists }) else { return }
            if headerShown { break }
            guard timed("scrolling the panel back to the top", { scrollView.scroll(byDeltaX: 0, deltaY: 1500) }) else { return }
        }
        var answered = false
        guard timed("final responsiveness check", limit: 30, {
            answered = header.element(boundBy: 0).waitForExistence(timeout: 15)
        }) else { return }
        XCTAssertTrue(answered, "Annotations panel stopped answering accessibility queries after \(what)")
    }

}

// The rest of the helpers live in an extension so the class body stays under the type-body-length limit. Members
// of a `private` extension are file-private: the class above and this extension see each other's helpers.
private extension AnnotationPanelHoverFreezeE2ETests {
    // MARK: - Test steps

    /// Ten times: scroll the panel down 400 pt and hover the first card on screen. False once a failure was recorded.
    func scrollDownHoveringFirstVisibleCard(in panel: XCUIElement) -> Bool {
        for round in 1...10 {
            guard timed("scrolling the panel down 400 pt (round \(round))", { panel.scroll(byDeltaX: 0, deltaY: -400) }) else { return false }
            guard let first = firstVisibleCard(in: panel) else {
                if !stopped {
                    XCTFail("SETUP FAULT: no card was on screen after scroll round \(round) (see the lookup lines in the timings)")
                }
                return false
            }
            guard timed("hovering card \(first.number) (first on screen, round \(round))", { self.hover(first, in: panel) }) else { return false }
            lastCard = first.number
        }
        return true
    }

    /// The sweep back up with no rest between hovers: cards 80, 60, 40, 20 and 01, then 84 and 83 again. False once a
    /// failure was recorded.
    func sweepBackUp(in panel: XCUIElement) -> Bool {
        for number in [80, 60, 40, 20, 1] where !hoverCard(number, rest: 0, in: panel) { return false }
        for number in [Self.cardCount, Self.cardCount - 1] where !hoverCard(number, rest: 0, in: panel) { return false }
        return true
    }

    // MARK: - Timing

    /// Runs one XCUITest input event (hover, scroll), one accessibility lookup (60 s) or setup wait (90 s), or the
    /// final responsiveness query; fails if it took longer than `limit`. On a wedged app XCUITest's wait-for-idle
    /// makes these calls block, so elapsed time is the freeze signal. A lookup is one snapshot (see the header),
    /// so a slow one means the app is slow to answer, not that the test walks the tree element by element. Every
    /// call is recorded in `timings` / `longestTimed`. The limit is checked once the call returns: a call that
    /// never returns is left to XCTest's own timeouts and the runner's cap.
    func timed(_ what: String, limit: TimeInterval = 20, _ action: () -> Void) -> Bool {
        let started = Date()
        action()
        let elapsed = Date().timeIntervalSince(started)
        timings.append(String(format: "%7.2fs  %@", elapsed, what))
        if elapsed > longestTimed.seconds { longestTimed = (what, elapsed) }
        guard elapsed <= limit else {
            stopped = true
            XCTFail("Annotations panel stopped responding: \(what) took \(Int(elapsed))s (limit \(Int(limit))s) "
                    + "-- the t-39912ef5 hover freeze")
            return false
        }
        return true
    }

    // MARK: - Panel visibility and utilities

    /// The panel is visible by default, but a toggleable panel's state is queried, never assumed (e2e-verify
    /// skill): press the toggle only if the "Document Notes" header is not already there.
    func ensureAnnotationsPanelVisible() {
        let header = panelScope().staticTexts
            .matching(NSPredicate(format: "label == %@ OR value == %@", "Document Notes", "Document Notes"))
        if header.element(boundBy: 0).waitForExistence(timeout: 20) { return }
        app.activateAndWaitForForeground()
        app.typeKey("]", modifierFlags: .command)
        XCTAssertTrue(header.element(boundBy: 0).waitForExistence(timeout: 15),
                      "Annotations panel should show its \"Document Notes\" header once visible")
    }

    func poll(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        } while Date() < deadline
        return condition()
    }

    /// Number of inline (charOffset >= 0) annotation rows; -1 when sqlite3's output is not a number (e.g. a
    /// transient lock), which a poll simply retries.
    func inlineAnnotationCount() -> Int {
        let out = FixtureDatabase.read(fixturePath: TestFixtureHelper.fixturePath,
                                       sql: "SELECT count(*) FROM annotation WHERE charOffset >= 0;")
        lastDBOutput = out
        return Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    /// Attaches the slowest timed interaction and the per-step timing list (success and failure alike).
    func attachTimings() {
        let text = String(format: "Slowest timed interaction: %.2fs -- ", longestTimed.seconds) + longestTimed.what
            + "\nLimits: 20s per hover or scroll, 60s per lookup, 90s per setup wait, 30s for the final responsiveness check\n\n"
            + (timings.isEmpty ? "(no timed interactions ran)" : timings.joined(separator: "\n"))
        let attachment = XCTAttachment(string: text)
        attachment.name = "annotation-panel-hover interaction timings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Best effort: a 3s stack sample of the (possibly hung) app; attaches whatever it gets.
    func attachSample(name: String) {
        var text: String
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleId).first {
            // A unique file per run (never a path an earlier run could have left behind).
            let out = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("ap-hover-sample-\(UUID().uuidString).txt")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            process.arguments = [String(running.processIdentifier), "3", "-mayDie", "-file", out.path]
            do {
                try process.run(); process.waitUntilExit()
                text = (try? String(contentsOf: out, encoding: .utf8))
                    ?? "(sample wrote nothing; exit \(process.terminationStatus); path \(out.path))"
            } catch { text = "(sample failed to launch: \(error))" }
        } else { text = "(no running app with bundle id \(Self.bundleId))" }
        let attachment = XCTAttachment(string: text)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
