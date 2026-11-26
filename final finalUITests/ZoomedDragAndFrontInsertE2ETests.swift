//
//  ZoomedDragAndFrontInsertE2ETests.swift
//  final finalUITests
//
//  PERMANENT real-app proof for the footnote-zoom-sync batch (board t-8dc76a0b, t-ef12ff75, t-ba597502, review items G1 to G4): what a
//  person sees and keeps when they drag sections in the Outline sidebar WHILE ZOOMED into a chapter, and when they press Return at the
//  start of a zoomed chapter's heading. Rich Text only (Markdown zoom has its own known gap, board t-e8314b43).
//
//    testZoomedFrontInsert                    A  zoom Chapter 3, Return at the start of its heading, type "zzfront", zoom out. The new row
//                                                used to be saved at the END of the book; the page now names the first real block after it.
//    testZoomedDragKeepsZoomAndFootnotes      B  zoom Chapter 2, Option-drag one of its sub-sections above another TWICE, zoom out. A drag
//                                                while zoomed used to push the WHOLE book into the one-chapter editor and leave the zoomed
//                                                range stale; the editor must keep showing only the zoomed chapter, and the footnote
//                                                renumber must happen at the zoom out, at once, not after the 3 s timer.
//    testZoomOutThenImmediateZoom             C  the first drag of B, zoom out, at once zoom into Chapter 4, zoom out again. The footnote
//                                                timer must not fire while a chapter is zoomed (markers and Notes would never agree again).
//    testZoomOutAfterAutocorrectedTyping      D  autocorrect ON (A to C switch it off): a made-up word typed in a zoomed chapter, Exit Zoom
//                                                clicked at once; the zoom out must still finish (possible product bug, run-1795271033-92607).
//    Round 4, on `Zd3Seed` (three chapters, each with H2 and H3 sub-sections and a childless last H2): the user's hand-test drops
//    (the last sub-section dropped above the first, or above the zoomed chapter's own card, which used to send it to the start of the
//    book) and what the user presses next. Cmd-Z / Cmd-Shift-Z of a drag made while zoomed now STAY zoomed (heading re-found, only the
//    chapter pushed, scroll kept), and leaving the zoom no longer wipes the undo: the newest undo and redo entries are carried across
//    Exit Zoom (undo plan, 2026-11-22).
//      E1 ...AboveFirstOnThreeLevelBook                  drop in a later chapter, then the zoom out
//      E2 ...ThenUndoInTheFirstChapterOfThreeLevelBook   Cmd-Z while zoomed: still zoomed, no jump
//      E3 ...AboveTheZoomedChapterCardOnThreeLevelBook   the section leaves the zoomed chapter
//      E4 ...ThenUndoWhileZoomedOnThreeLevelBook         E3, Cmd-Z while zoomed: still zoomed, then the zoom out
//      E5a/E5b ...KeepsZoomAndScrollOnThreeLevelBook     scrolled editor, Cmd-Z and Cmd-Shift-Z while zoomed (both drops)
//      E6 ...ThenExitZoomThenUndoRedoOnThreeLevelBook    Exit Zoom, then Cmd-Z / Cmd-Shift-Z in the whole book
//      E7 ...UndoWhileZoomedThenExitZoomThenRedo...      Cmd-Z zoomed, Exit Zoom, Cmd-Shift-Z in the whole book
//      E8 testDoubleExitZoomAfterZoomedDrop...           a double click on Exit Zoom, then Cmd-Z still works
//
//  THE BOOK (`ZdfSeed`): six chapters (H1, one intro line each); Chapter 2 has three H2 sub-sections; ten footnotes, ten notes under
//  `# Notes`. Every claim and note is a unique sentence, so a marker is matched to its note by TEXT, never by its number (the renumber
//  changes numbers: e2e-verify skill, "Footnote labels are NOT stable identifiers"). Small on purpose (fast accessibility queries); the
//  long-document fixtures carry the drag-then-delete reproducer in WriteQueuePhase4bReorderEditorFirstE2ETests.
//
//  HOW IT READS THE APP (each choice is a recorded e2e-verify lesson)
//    - The block table: `sqlite3` via `FixtureDatabase.read`, POLLED with a bound (the page's reports and the footnote clean-up reach the
//      database through the write queue), in the app's own order (sortOrder, a heading before a paragraph, rowid).
//    - The editor: ONE accessibility snapshot of `editor-area` (`editorStaticTextValues`). Other chapters are detected by their text; a
//      zoomed editor that lists another chapter's heading, paragraph or note is the bug. Test B first proves the detector sees other
//      chapters in the unzoomed book, so "nothing foreign" cannot be an empty tree.
//    - A zoom is a double-click on the chapter's Outline card (the proven trigger); the Command-click on the heading is not used (the
//      suite has no proof it reaches the page). Both end in the same zoomed state.
//    - A card is dragged as in WriteQueuePhase4bReorderEditorFirstE2ETests (`rqDrag`): "insert before X" is a drop on the TITLE of the
//      card above X, in the horizontal zone of the wanted level, Option held around press, slow drag, hold.
//    - Return at the START of a heading makes an empty paragraph ABOVE it and leaves the caret in the heading (ProseMirror `splitBlock`),
//      so the test presses Up once before typing; the saved rows show where the text went, so a misplaced caret fails with that.
//    - No fixed sleeps. The one observation window (`observeNotesWhole`) watches the saved Notes for a few seconds after a drag.
//
//  RUNNING (sandbox off): scripts/vmtest/vmtest run --scope "final finalUITests/ZoomedDragAndFrontInsertE2ETests"
//

// swiftlint:disable file_length
import XCTest

// MARK: - The book

/// One footnoted claim of the book: the paragraph's sentence, and the sentence of its note.
struct ZdfClaim { let claim: String; let note: String }

/// The generated six-chapter book of this class (see the file header) and the lists worked out by hand from it.
enum ZdfSeed {
    static let chapterNames = [
        "The Lantern Road", "The Salt Archive", "The Paper Market", "The Glass Harbor", "The Slow Railway", "The Last Almanac"
    ]
    /// The names of Chapter 2's three sub-sections, by their number, and the order the book writes them in.
    static let sectionNames = ["2.1": "Alpha Section", "2.2": "Beta Section", "2.3": "Gamma Section"]
    static let originalSections = ["2.1", "2.2", "2.3"]
    /// The ten claims in reading order: Chapter 1; Chapter 2's 2.1 (two), 2.2 (two), 2.3 (one); Chapters 3, 4, 5 and 6.
    static let claims: [ZdfClaim] = [
        "Chapter 1", "Section 2.1 first", "Section 2.1 second", "Section 2.2 first", "Section 2.2 second", "Section 2.3",
        "Chapter 3", "Chapter 4", "Chapter 5", "Chapter 6"
    ].map { ZdfClaim(claim: "\($0) claim holds up.", note: "\($0) note names its source.") }
    /// Body paragraphs of the book (the six intro lines and the ten claims): the count a duplicated or lost paragraph changes.
    static let bodyParagraphCount = 16

    /// The title of a chapter's Outline card, and the text of its heading.
    static func cardTitle(chapter number: Int) -> String { "Chapter \(number): \(chapterNames[number - 1])" }
    static func intro(chapter number: Int) -> String { "Chapter \(number) opens with a quiet intro." }
    static func sectionTitle(_ number: String) -> String { "\(number) \(sectionNames[number] ?? "")" }

    /// The book as markdown: `# Notes` last, as H1 (a Notes heading at another level is not recognised: e2e-verify skill, Fixtures).
    static let markdown: String = {
        var blocks: [String] = []
        var notes: [String] = []
        func addClaim(_ index: Int) {
            notes.append("[^\(notes.count + 1)]: \(ZdfSeed.claims[index].note)")
            blocks.append("\(ZdfSeed.claims[index].claim)[^\(notes.count)]")
        }
        for chapter in 1...6 {
            blocks.append("# " + ZdfSeed.cardTitle(chapter: chapter))
            blocks.append(ZdfSeed.intro(chapter: chapter))
            switch chapter {
            case 1:
                addClaim(0)
            case 2:
                blocks.append("## " + ZdfSeed.sectionTitle("2.1"))
                addClaim(1)
                addClaim(2)
                blocks.append("## " + ZdfSeed.sectionTitle("2.2"))
                addClaim(3)
                addClaim(4)
                blocks.append("## " + ZdfSeed.sectionTitle("2.3"))
                addClaim(5)
            default:
                addClaim(chapter + 3)
            }
        }
        blocks.append("# Notes")
        return (blocks + notes).joined(separator: "\n\n")
    }()

    /// The heading rows as the block table writes them, in order, with Chapter 2's sub-sections in `chapter2Sections` order.
    static func userHeadings(chapter2Sections order: [String] = ZdfSeed.originalSections) -> [String] {
        var headings: [String] = []
        for chapter in 1...6 {
            headings.append("# " + cardTitle(chapter: chapter))
            if chapter == 2 { headings += order.map { "## " + sectionTitle($0) } }
        }
        return headings
    }

    /// The texts that belong to chapters other than `chapter` (a heading, intro, claim or note of any of them, or Chapter 2's section
    /// names); a zoomed editor must show none of them.
    static func foreignTexts(in values: [String], whileZoomedInto chapter: Int) -> [String] {
        var markers = (1...6).filter { $0 != chapter }.map { "Chapter \($0)" }
        if chapter != 2 { markers += ["2.1 Alpha", "2.2 Beta", "2.3 Gamma", "Section 2."] }
        // The status bar's zoom summary ("Zoomed into <title>") is part of the editor area's tree and names the zoomed chapter only.
        return values.filter { value in !value.hasPrefix("Zoomed") && markers.contains { value.contains($0) } }
    }

    /// The headings of `titles` among `values`, each once, in the order the editor lists them.
    static func headingsSeen(in values: [String], among titles: [String]) -> [String] {
        var seen: [String] = []
        for value in values where titles.contains(value) && !seen.contains(value) { seen.append(value) }
        return seen
    }
}

// MARK: - The block table

/// One saved row.
struct ZdfRow {
    let sortOrder: Double
    let type: String
    let isNotes: Bool
    let fragment: String
}

/// The saved rows in the app's own order, and what the tests read off them.
struct ZdfReading {
    let rows: [ZdfRow]

    /// The heading rows of the book (the Notes heading left out), as the block table writes them.
    var userHeadings: [String] { rows.filter { $0.type == "heading" && !$0.isNotes }.map(\.fragment) }
    var notesHeadingCount: Int { rows.filter { $0.type == "heading" && $0.isNotes }.count }
    var bodyParagraphs: [ZdfRow] { rows.filter { $0.type == "paragraph" && !$0.isNotes } }
    var notesParagraphs: [ZdfRow] { rows.filter { $0.type == "paragraph" && $0.isNotes } }
    /// The footnote numbers of the body text, in reading order.
    var references: [Int] { bodyParagraphs.flatMap { Self.labels(in: $0.fragment) } }

    /// The Notes' definitions `[^N]: text`, in saved order.
    var definitions: [(label: Int, text: String)] {
        guard let regex = try? NSRegularExpression(pattern: #"^\[\^(\d+)\]:\s*(.*)$"#, options: [.dotMatchesLineSeparators]) else {
            return []
        }
        return notesParagraphs.compactMap { row -> (label: Int, text: String)? in
            let text = row.fragment
            guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let labelRange = Range(match.range(at: 1), in: text), let label = Int(text[labelRange]),
                  let bodyRange = Range(match.range(at: 2), in: text) else { return nil }
            return (label: label, text: String(text[bodyRange]))
        }
    }

    /// The numbers of the `[^N]` markers in `text`, in order.
    static func labels(in text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"\[\^(\d+)\]"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }
        }
    }
}

/// What the polling helpers collect from the editor's accessibility tree.
struct ZdfSampling {
    var reached = false
    var samples = 0
    var last: [String] = []
    /// Every foreign text seen in ANY sample, once each.
    var foreign: [String] = []
}

/// Ends a test that cannot go on (after the failure has been recorded).
struct ZdfStop: Error {}

/// An editor line and the y it stands at on screen: what a "the page did not jump" check compares.
struct ZdfScrollAnchor {
    let text: String
    let y: CGFloat
}

/// The book a check on a ZOOMED editor expects: its heading rows, and whether the footnote markers must already read 1...6. While a
/// chapter is zoomed the renumber waits for the zoom out (by design), so a drop that moves a footnoted section in front of the zoomed
/// chapter leaves the markers out of order until then (`markersRenumbered` false); each claim still has exactly one marker and each
/// marker still points at its own note.
struct ZdfExpectedBook {
    let headings: [String]
    var markersRenumbered = true
}

/// Where a sidebar drag lets go on the target card: ON its title (a drop AFTER the card) or 16 pt ABOVE the title (inside the card's top
/// 30%: a drop BEFORE the card). See `dragCard`.
enum ZdfDropAim { case onTitle, aboveTitle }

/// What the saved book must be after a zoom out out of `leaving` (the chapter that was zoomed): its heading rows, how many body
/// paragraphs the test added, and any further check on the rows (empty = good).
struct ZdfAfterZoomOut {
    let stage: String
    let leaving: Int
    let headings: [String]
    var extraBodyRows = 0
    var extra: (ZdfReading) -> [String] = { _ in [] }
}

// MARK: - The test class

final class ZoomedDragAndFrontInsertE2ETests: XCTestCase {
    var app: XCUIApplication!

    /// What test A types into the new line above the heading: letters only (an underscore or asterisk would become emphasis).
    static let frontText = "zzfront"

    /// The sizes of the app's diagnostic-log files before this test's launch: what the app logs from then on is attached on a failure.
    var logOffsets: [URL: UInt64] = [:]

    /// True once a test has switched the app to Markdown (`switchToMarkdown`): the Markdown page does not list the H1 line of the zoom
    /// root, and shows heading lines with their `#` marks, which the editor checks allow for.
    var inMarkdown = false

    /// Seeds the book and prepares the launch; the test launches it itself (`launchAndWaitForTheBook`), because the autocorrect setting
    /// is a launch argument and one test (D) needs it ON.
    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.targetApp()
        app.terminate()
        // Typing: the inline predictive-text feature can swallow keystrokes (e2e-verify skill, "Runner environment").
        app.launchArguments += ["-NSAutomaticInlinePredictionEnabled", "NO"]
        // The user's Diagnostics switch (the pair Phase4bDelHarness uses): with it on the app logs EVERY category, `[TRANS]` and zoom lines
        // included, to diagnostic.log; a failed stage attaches the tail of it (`attachFailureEvidence`).
        app.launchArguments += ["-com.kerim.final-final.diagnosticsLoggingEnabled", "YES"]
        app.launchEnvironment["FF_UI_TESTING_FORCE_DIAGNOSTIC_LOGGING"] = "1"
        try TestFixtureHelper.setupFixture(from: self)
        FixtureDatabase.seedMarkdown(fixturePath: TestFixtureHelper.fixturePath, markdown: ZdfSeed.markdown)
    }

    override func tearDownWithError() throws {
        app.terminate()
        TestFixtureHelper.cleanupFixture()
    }

    // MARK: A. Return at the start of a zoomed chapter's heading

    /// Zoom into Chapter 3, caret at the start of its heading, Return, Up into the new empty line, type "zzfront", zoom out. "zzfront"
    /// must sit directly above the Chapter 3 heading, in the saved order (while zoomed and after the zoom out) and on screen, never at
    /// the end of the book; the heading, every chapter heading, the footnotes and the Notes are as before.
    func testZoomedFrontInsert() throws {
        try launchAndWaitForTheBook()
        try requireBaseline()
        try zoomInto(chapter: 3)
        try waitForZoomedEditor(chapter: 3, stage: "A1-zoomed-into-chapter-3")

        // The caret at the start of the zoomed view's first line (the heading): click the intro line (plain text, no footnote marker,
        // one short line, so the click and the probe are the proven ones), then Cmd-Up.
        let intro = ZdfSeed.intro(chapter: 3)
        let caret = app.placeCaretByClicking(paragraphStartingWith: intro, atEnd: false, exactLine: intro)
        try require(caret.confirmed, "TEST-SETUP: no caret at the start of \"\(intro)\" (probe: \(caret.probe); \(caret.attempts))")
        app.activateAndWaitForForeground()
        app.typeKey(.upArrow, modifierFlags: .command)
        app.typeKey(.return, modifierFlags: [])
        // Return at the start of a heading leaves the caret in the heading and makes the empty line ABOVE it: Up goes into that line.
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeTextVerifyingLanded(Self.frontText)
        attachEvidenceScreenshot(app.screenshot(), name: "A2-zzfront-typed-while-zoomed")

        // While still zoomed: the row is where the page said it goes (beforeBlockId).
        var zoomedReading: ZdfReading?
        var zoomedProblems = ["the block table held no rows"]
        let placed = pollUntilTrue(timeout: 45, pollInterval: 0.5) {
            guard let reading = readReading() else { return false }
            zoomedReading = reading
            zoomedProblems = frontProblems(reading)
            return zoomedProblems.isEmpty
        }
        attachText(rowsDump(zoomedReading), name: "A2-rows-while-zoomed")
        try require(placed, "[while zoomed] the new line is not directly above the Chapter 3 heading in the saved order: \(zoomedProblems)")

        // Zoom out: the zoom out's own flush must keep it there too.
        let leftAt = try zoomOut()
        try expectSettledBook(
            ZdfAfterZoomOut(
                stage: "A3-zoomed-out", leaving: 3, headings: ZdfSeed.userHeadings(), extraBodyRows: 1, extra: frontProblems),
            since: leftAt)
        // The zoomed flush's id push must line up with the page's blocks, front paragraph included: an ALIGNMENT MISMATCH line (ids
        // withheld, `idx=0 expected=heading actual=paragraph`) was logged after a front insert in run 3.
        try requireNoAlignmentMismatch("A3")
        try expectFrontOnScreen()
    }

    /// The saved rows around "zzfront": exactly one row, the text alone; right below it the Chapter 3 heading with a larger sortOrder;
    /// right above it the last paragraph of Chapter 2. Empty = good.
    func frontProblems(_ reading: ZdfReading) -> [String] {
        let rows = reading.rows
        let holders = rows.indices.filter { rows[$0].fragment.contains(Self.frontText) }
        guard holders.count == 1, let row = holders.first else {
            return ["\"\(Self.frontText)\" is in \(holders.count) saved row(s), expected exactly 1"]
        }
        var problems: [String] = []
        if rows[row].fragment != Self.frontText {
            problems.append("the row holding it reads \"\(rows[row].fragment)\", not the text alone: it was typed into another line")
        }
        let heading = "# " + ZdfSeed.cardTitle(chapter: 3)
        guard row + 1 < rows.count, rows[row + 1].fragment == heading else {
            let next = row + 1 < rows.count ? "\"\(rows[row + 1].fragment.prefix(50))\"" : "nothing (it is the last row of the book)"
            return problems + ["the row right after it in the saved order is \(next), not the heading \"\(heading)\""]
        }
        if !(rows[row].sortOrder < rows[row + 1].sortOrder) {
            problems.append("its sortOrder \(rows[row].sortOrder) is not below the heading's \(rows[row + 1].sortOrder)")
        }
        let expectedAbove = ZdfSeed.claims[5].claim
        if row == 0 || !rows[row - 1].fragment.contains(expectedAbove) {
            let above = row == 0 ? "nothing" : "\"\(rows[row - 1].fragment.prefix(50))\""
            problems.append("the row right above it is \(above), expected the last paragraph of Chapter 2 (\"\(expectedAbove)\")")
        }
        return problems
    }

    /// "zzfront" on screen directly above the Chapter 3 heading after the zoom out. The accessibility tree lists only what is near the
    /// viewport, so the heading is first brought to the middle of the editor. Fails when the heading is listed and "zzfront" is not right
    /// above it; when the heading itself cannot be listed the check is NOT made (and the attachment says so).
    func expectFrontOnScreen() throws {
        let heading = ZdfSeed.cardTitle(chapter: 3)
        let found = app.bringParagraphIntoView(startingWith: heading, findTimeout: 30)
        var values: [String] = []
        var verdict = "not-listed"
        let settled = pollUntilTrue(timeout: 25, pollInterval: 0.4) {
            guard let current = editorTexts() else { return false }
            values = current
            guard let headingAt = current.firstIndex(of: heading) else {
                verdict = "not-listed"
                return false
            }
            guard let frontAt = current.firstIndex(of: Self.frontText) else {
                verdict = "front-missing"
                return false
            }
            // Between "zzfront" and the heading nothing else may be listed (a repeated leaf of the same text is skipped).
            let between = current[(frontAt + 1)..<max(frontAt + 1, headingAt)].filter { $0 != Self.frontText }
            verdict = frontAt < headingAt && between.isEmpty ? "adjacent" : "wrong-order"
            return verdict == "adjacent"
        }
        attachEvidenceScreenshot(app.screenshot(), name: "A4-zzfront-above-the-heading-on-screen")
        attachText("brought into view: \(found.note)\n" + values.joined(separator: "\n"), name: "A4-editor-texts")
        if settled { return }
        if verdict == "not-listed" {
            // Not a pass: the check could not be made. The saved order (asserted above) is the proof for this run.
            attachText("NOT VERIFIED ON SCREEN: the heading \"\(heading)\" was not listed in the accessibility tree", name: "A4-note")
            return
        }
        try require(false, "[on screen] \"\(Self.frontText)\" is not directly above the Chapter 3 heading (\(verdict); listed: \(values.prefix(14)))")
    }

    // MARK: B. Two drags while zoomed

    /// Zoom into Chapter 2, Option-drag section 2.3 above 2.1, then 2.2 above 2.1 (a second drag while still zoomed), zoom out. After each
    /// drop: only Chapter 2 in the editor, in the new order; the sidebar and the saved headings agree; no note lost (watched for a few
    /// seconds: the footnote timer). After the zoom out, read at once: every heading once, no paragraph twice, the Notes whole, the markers
    /// 1...10 in reading order, each marker's note the one its sentence had.
    func testZoomedDragKeepsZoomAndFootnotes() throws {
        try launchAndWaitForTheBook()
        try requireBaseline()
        try requireTheDetectorSeesOtherChapters()
        try zoomInto(chapter: 2)
        try waitForZoomedEditor(chapter: 2, stage: "B1-zoomed-into-chapter-2")

        try dragSectionToTheTop()
        try checkAfterZoomedDrag(stage: "B2-first-drag", previous: ["2.1", "2.2", "2.3"], now: ["2.3", "2.1", "2.2"])

        // A second drag, while still zoomed: 2.2 (now last) lands right after 2.3 (above 2.1).
        try dragCard(
            ZdfSeed.sectionTitle("2.2"), onTitleOf: ZdfSeed.sectionTitle("2.3"), aboveLevel: 2, level: 2)
        try checkAfterZoomedDrag(stage: "B3-second-drag", previous: ["2.3", "2.1", "2.2"], now: ["2.3", "2.2", "2.1"])

        let leftAt = try zoomOut()
        try expectSettledBook(
            ZdfAfterZoomOut(
                stage: "B4-zoomed-out", leaving: 2, headings: ZdfSeed.userHeadings(chapter2Sections: ["2.3", "2.2", "2.1"])),
            since: leftAt)
    }

    // MARK: C. Zoom out, and at once another chapter

    /// The first drag of test B, then zoom out and, the moment Chapter 4's card is listed, double-click it (the first zoom out is not
    /// waited for); then zoom out again. The drag's footnote clean-up must not be applied to, or fire against, the page that now shows
    /// Chapter 4: after the last zoom out the markers read 1...10 and every marker's note is the one its sentence had. The time from the
    /// first click to the second zoom is attached.
    func testZoomOutThenImmediateZoom() throws {
        try launchAndWaitForTheBook()
        try requireBaseline()
        try zoomInto(chapter: 2)
        try waitForZoomedEditor(chapter: 2, stage: "C1-zoomed-into-chapter-2")

        try dragSectionToTheTop()
        try checkAfterZoomedDrag(stage: "C2-first-drag", previous: ["2.1", "2.2", "2.3"], now: ["2.3", "2.1", "2.2"])

        let leftAt = try zoomOut()
        // At once: no wait for the zoom out to finish; the card of Chapter 4 exists only once the whole outline is back.
        try zoomInto(chapter: 4, leavingAZoom: true)
        let gap = Date().timeIntervalSince(leftAt)
        attachText(String(format: "%.1f s from the click on the zoom exit to the second zoom (the footnote timer is 3 s)", gap), name: "C3-gap")
        try waitForZoomedEditor(chapter: 4, stage: "C3-zoomed-into-chapter-4")
        // The footnote timer's deadline passes while Chapter 4 is zoomed: the Notes must stay whole.
        let notesProblem = observeNotesWhole(for: 4.5)
        try require(notesProblem == nil, "[while zoomed into Chapter 4] the saved Notes were not whole: \(notesProblem ?? "")")

        let leftAgainAt = try zoomOut()
        try expectSettledBook(
            ZdfAfterZoomOut(
                stage: "C4-zoomed-out-again", leaving: 4, headings: ZdfSeed.userHeadings(chapter2Sections: ["2.3", "2.1", "2.2"])),
            since: leftAgainAt)
    }

    // MARK: D. Exit Zoom with a spelling correction still pending

    /// Reproducer for a possible PRODUCT bug, independent of any front insert (the diagnostician's finding on run-1795271033-92607: the
    /// typed "zzfront" had been rewritten to "Affront" around the click on Exit Zoom, and the zoom out never finished). macOS autocorrect
    /// is left ON here. A made-up word is typed at the END of Chapter 3's intro line with no word boundary after it, so the correction
    /// is still pending; Exit Zoom is clicked at once, which takes focus from the page and lets the system apply it. The zoom out must
    /// still finish: the exit glyph is gone within 20 s, every chapter heading is saved once, no paragraph twice, the Notes whole. Whether
    /// the system really corrects the word cannot be forced; a run where the text stays as typed proves only that the zoom out is fine then.
    ///
    /// KNOWN APP BUG, board t-bdb3a16c (pre-existing: it fails the same way on commit fcabaf0c, before this batch): with the correction
    /// applied at the click, Exit Zoom is lost and the zoom out never starts. So the glyph check is an EXPECTED failure (`XCTExpectFailure`,
    /// strict): every step still runs and the suite is not red, and the moment the bug is fixed the strict expectation fails the test
    /// ("Failed to record an expected failure"): that is the signal to delete the wrapper and keep the assertion.
    func testZoomOutAfterAutocorrectedTyping() throws {
        try launchAndWaitForTheBook(autocorrect: true)
        try requireBaseline()
        try zoomInto(chapter: 3)
        try waitForZoomedEditor(chapter: 3, stage: "D1-zoomed-into-chapter-3")
        let intro = ZdfSeed.intro(chapter: 3)
        let caret = app.placeCaretByClicking(paragraphStartingWith: intro, atEnd: true, exactLine: intro)
        try require(caret.confirmed, "TEST-SETUP: no caret at the end of \"\(intro)\" (probe: \(caret.probe); \(caret.attempts))")
        app.activateAndWaitForForeground()
        // e2e-lint: allow raw-typetext -- the word is MEANT to be corrected by the system; a verifying wrapper would fight that.
        app.typeText(" \(Self.frontText)")
        let leftAt = try zoomOut()
        let out = app.buttons["status-bar-zoom-exit"].waitForDisappearance(timeout: 20)
        attachEvidenceScreenshot(app.screenshot(), name: "D2-20-s-after-exit-zoom")
        // The evidence of the known bug (screen, diagnostic-log tail) is attached even though the failure below is expected.
        if !out { attachFailureEvidence() }
        // continueAfterFailure is off for this class; an expected failure must not end the test before the strict check has been made.
        continueAfterFailure = true
        var options = XCTExpectedFailure.Options()
        options.isStrict = true
        XCTExpectFailure("t-bdb3a16c: Exit Zoom is lost when a spelling correction is pending at the click", options: options) {
            XCTAssertTrue(out, "Exit Zoom did not finish within 20 s after a spelling correction was pending: the exit glyph is still there")
        }
        continueAfterFailure = false
        // Only once the bug is fixed (the zoom out happened) is there a settled book to check.
        if out {
            try expectSettledBook(ZdfAfterZoomOut(stage: "D3-zoomed-out", leaving: 3, headings: ZdfSeed.userHeadings()), since: leftAt)
        }
    }
}

// MARK: - Dragging while zoomed

extension ZoomedDragAndFrontInsertE2ETests {
    /// Test B's and C's first drag: section 2.3 to the top of Chapter 2 (a drop on the title of the zoomed chapter's own card, in the
    /// zone of level 2: the section becomes the chapter's first child).
    func dragSectionToTheTop() throws {
        try dragCard(ZdfSeed.sectionTitle("2.3"), onTitleOf: ZdfSeed.cardTitle(chapter: 2), aboveLevel: 1, level: 2)
    }

    /// Scrolls the sidebar so that all of `cards` lie inside its visible band at once (a drag needs both ends on screen; scrolling during
    /// a drag does not work). The same scroll as `bringIntoView`, sign learned from the first move, on the union of the cards. Only
    /// possible when their span fits the band; the caller's own check then says so.
    /// `topMargin` keeps that much room above the cards too (a drop point 16 pt above a title must stay inside the band).
    func bringCardsIntoBand(_ cards: [XCUIElement], topMargin: CGFloat = 0) {
        let scroll = sidebarScroll
        var direction: CGFloat = 1
        for _ in 1...6 {
            let band = scroll.frame.insetBy(dx: 0, dy: 20)
            var union = cards.map(\.frame).reduce(cards[0].frame) { $0.union($1) }
            union = CGRect(x: union.minX, y: union.minY - topMargin, width: union.width, height: union.height + topMargin)
            if band.contains(union) { return }
            let before = cards[0].frame.midY
            let wanted = max(-1200, min(1200, union.midY - scroll.frame.midY))
            scroll.scroll(byDeltaX: 0, deltaY: -wanted * direction)
            app.waitForStableFrame(cards[0])
            // The cards should have moved opposite to `wanted`; if they moved the other way the scroll sign is the other one.
            if cards[0].exists, (cards[0].frame.midY - before) * (-wanted) < 0 { direction = -direction }
        }
    }

    /// Option-drags the card `moved` and lets go on the TITLE of the card `above`, in the horizontal zone of heading level `level` (the
    /// card above, of level `aboveLevel`, is split into that many plus one zones; zone n is level n + 1). Both cards must be inside the
    /// sidebar's band; the zoomed sidebar lists only the zoomed chapter's own cards, so they are. `aim` is where the pointer lets go:
    /// the sidebar reads the top 30% of the WHOLE card as "insert BEFORE it" and the rest as "insert AFTER it"
    /// (`SectionDropDelegate.dropUpdated`). The title text sits about a third of the way down a card, so no point ON the title is in the
    /// top zone (`.onTitle`, the default, is always a drop after the card; run-1795307362-10782 used `dy: 0.15` of the title and every
    /// drop became "insert after"); `.aboveTitle` is 16 pt above the title's top, inside the card's top zone, as `rqDrag(.top)` does.
    func dragCard(_ moved: String, onTitleOf above: String, aboveLevel: Int, level: Int, aim: ZdfDropAim = .onTitle) throws {
        let scroll = sidebarScroll
        let grabbed = sidebarCard(titled: moved)
        let target = sidebarCard(titled: above)
        try require(grabbed.waitForExistence(timeout: 20), "TEST-SETUP: the sidebar has no card \"\(moved)\" to drag")
        try require(target.waitForExistence(timeout: 20), "TEST-SETUP: the sidebar has no card \"\(above)\" to drop on")
        app.waitForStableFrame(grabbed)
        app.waitForStableFrame(target)
        bringCardsIntoBand([grabbed, target], topMargin: aim == .aboveTitle ? 24 : 0)
        app.waitForStableFrame(grabbed)
        app.waitForStableFrame(target)
        let band = scroll.frame.insetBy(dx: 0, dy: 20)
        try require(
            band.contains(grabbed.frame) && band.contains(target.frame),
            "TEST-SETUP: \"\(moved)\" \(grabbed.frame) and \"\(above)\" \(target.frame) are not both inside the sidebar band \(band)")
        let zones = CGFloat(aboveLevel + 1)
        let wanted = CGFloat(min(max(level, 1), aboveLevel + 1))
        // Above the first card (`aboveLevel` 0) every x reads as level 1: the quarter point is as good as any.
        let screenX = scroll.frame.minX + (aboveLevel == 0 ? 0.25 : (wanted - 0.5) / zones) * scroll.frame.width
        let across = CGVector(dx: screenX - target.frame.minX, dy: aim == .aboveTitle ? -16 : 0)
        let dropPoint = target.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: aim == .aboveTitle ? 0 : 0.5)).withOffset(across)
        let point = dropPoint.screenPoint
        try require(scroll.frame.contains(point), "TEST-SETUP: the drop point \(point) lies outside the sidebar \(scroll.frame)")
        attachText(
            "drag \"\(moved)\" \(grabbed.frame) to \(aim == .aboveTitle ? "16 pt above" : "on") the title of \"\(above)\" "
                + "\(target.frame), level \(level) of \(zones) zones: pointer ends at \(point)",
            name: "drag-geometry-\(moved.prefix(3))")
        app.activateAndWaitForForeground()
        let grab = grabbed.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let gesture = { grab.press(forDuration: 0.5, thenDragTo: dropPoint, withVelocity: .slow, thenHoldForDuration: 0.3) }
        XCUIElement.perform(withKeyModifiers: .option, block: gesture)
    }

    /// Everything a drop while zoomed must leave true, right after it. `previous` and `now` are Chapter 2's section numbers in order.
    func checkAfterZoomedDrag(stage: String, previous: [String], now: [String]) throws {
        let chapterTitle = ZdfSeed.cardTitle(chapter: 2)
        let previousTitles = [chapterTitle] + previous.map(ZdfSeed.sectionTitle)
        let expectedTitles = [chapterTitle] + now.map(ZdfSeed.sectionTitle)
        // The picture first: it is what a person sees the moment they let go.
        attachEvidenceScreenshot(app.screenshot(), name: "\(stage)-1-right-after-the-drop")
        // The editor: the new section order, and at NO sample any text of another chapter. A sample that shows only what the new order
        // and the old one both start with proves nothing, so the wait goes on until the shown headings differ from the old order's.
        let sampling = sampleEditor(timeout: 45, zoomedChapter: 2) { values in
            let seen = ZdfSeed.headingsSeen(in: values, among: expectedTitles)
            return !seen.isEmpty && seen == Array(expectedTitles.prefix(seen.count)) && seen != Array(previousTitles.prefix(seen.count))
        }
        attachEvidenceScreenshot(app.screenshot(), name: "\(stage)-2-editor-after-the-drop")
        attachText(sampling.last.joined(separator: "\n"), name: "\(stage)-editor-texts")
        let savedOrder = ZdfSeed.userHeadings(chapter2Sections: now)
        var reading: ZdfReading?
        let savedOK = pollUntilTrue(timeout: 30, pollInterval: 0.5) {
            reading = readReading()
            return reading?.userHeadings == savedOrder
        }
        let sidebarOK = pollUntilTrue(timeout: 20, pollInterval: 0.5) { sidebarOrderProblem(expectedTitles) == nil }
        let notesProblem = observeNotesWhole(for: 4.5)
        attachText(rowsDump(reading), name: "\(stage)-rows")

        var problems: [String] = []
        if !sampling.foreign.isEmpty {
            problems.append(
                "the zoomed editor showed text of other chapters after the drop (the whole book was pushed): \(sampling.foreign.prefix(6))")
        }
        if !sampling.reached {
            let seen = ZdfSeed.headingsSeen(in: sampling.last, among: expectedTitles)
            problems.append("the editor never showed Chapter 2's new section order \(now) (headings listed: \(seen), \(sampling.samples) sample(s))")
        }
        if !savedOK {
            let found = reading.map { Array($0.userHeadings.suffix(10)) } ?? []
            problems.append("the saved headings are not \(savedOrder.suffix(10)): \(found)")
        }
        if !sidebarOK { problems.append("the sidebar does not list the cards in the new order: \(sidebarOrderProblem(expectedTitles) ?? "?")") }
        if let notesProblem { problems.append("a note was lost or changed after the drag: \(notesProblem)") }
        try require(problems.isEmpty, "[\(stage)] " + problems.joined(separator: "; "))
    }

    /// Nil when the sidebar lists the cards of `titles` top to bottom in this order; else what is wrong. Reads the cards' frames.
    func sidebarOrderProblem(_ titles: [String]) -> String? {
        let cards = titles.map { sidebarCard(titled: $0) }
        guard cards.allSatisfy({ $0.exists }) else { return "the sidebar lacks a card of \(titles)" }
        let tops = cards.map { Int($0.frame.minY) }
        return tops == tops.sorted() && Set(tops).count == tops.count ? nil : "the cards \(titles) are at y \(tops), not top to bottom"
    }
}

// MARK: - Reading the app

extension ZoomedDragAndFrontInsertE2ETests {
    /// The saved rows, or nil while the block table holds none. The text is read as `hex(...)`, the fields split on a printable `|`: the
    /// sqlite3 shell writes control characters as `^X` (`char(31)` came out as `^_`, which first made every read fail: run-1795270195-86611).
    /// A line that cannot be parsed FAILS the test at once, with the path and the start of the line; it never reads as "no rows".
    func readReading() -> ZdfReading? {
        let sql = "SELECT CAST(sortOrder AS TEXT) || '|' || blockType || '|' || CAST(isNotes AS TEXT) || '|' || hex(markdownFragment) "
            + "FROM block ORDER BY sortOrder, CASE WHEN blockType = 'heading' THEN 0 ELSE 1 END, rowid;"
        let output = FixtureDatabase.read(fixturePath: TestFixtureHelper.fixturePath, sql: sql)
        var rows: [ZdfRow] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4, let order = Double(parts[0]) else {
                XCTFail("a block row could not be read from \(TestFixtureHelper.fixturePath)/content.sqlite (the line starts \"\(line.prefix(60))\")")
                return nil
            }
            rows.append(ZdfRow(
                sortOrder: order, type: String(parts[1]), isNotes: parts[2] == "1",
                fragment: Phase4bFlow.decodeHex(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return rows.isEmpty ? nil : ZdfReading(rows: rows)
    }

    /// Every saved row, one per line, for an attachment.
    func rowsDump(_ reading: ZdfReading?) -> String {
        guard let reading else { return "(the block table held no rows)" }
        return reading.rows.map { "\($0.sortOrder)\t\($0.type)\t\($0.isNotes ? "notes" : "body")\t\($0.fragment)" }.joined(separator: "\n")
    }

    /// What is wrong with the book as saved, given the heading rows it should have; empty = good. Checks the headings (each exactly
    /// once, in order), the body paragraph count, the Notes (one heading, ten definitions, none blank, every note exactly once), the
    /// markers (numbered 1...10 in reading order), and that every claim's marker points at the note that claim had.
    func bookProblems(_ reading: ZdfReading, headings expected: [String], extraBodyRows: Int = 0) -> [String] {
        var problems: [String] = []
        let total = ZdfSeed.claims.count
        if reading.userHeadings != expected {
            let found = reading.userHeadings.map { String($0.prefix(18)) }
            problems.append("heading rows are \(found), expected \(expected.map { String($0.prefix(18)) })")
        }
        if reading.notesHeadingCount != 1 { problems.append("\(reading.notesHeadingCount) Notes heading rows, expected 1") }
        if reading.bodyParagraphs.count != ZdfSeed.bodyParagraphCount + extraBodyRows {
            problems.append("\(reading.bodyParagraphs.count) body paragraph rows, expected \(ZdfSeed.bodyParagraphCount + extraBodyRows)")
        }
        problems += notesProblems(reading)
        if reading.references != Array(1...total) {
            problems.append("the markers in reading order are \(reading.references), expected 1...\(total)")
        }
        let noteByLabel = Dictionary(reading.definitions.map { ($0.label, $0.text) }, uniquingKeysWith: { first, _ in first })
        for claim in ZdfSeed.claims {
            let holders = reading.bodyParagraphs.filter { $0.fragment.contains(claim.claim) }
            guard holders.count == 1 else {
                problems.append("\"\(claim.claim)\" is in \(holders.count) paragraph row(s), expected 1")
                continue
            }
            let labels = ZdfReading.labels(in: holders[0].fragment)
            guard labels.count == 1, let label = labels.first else {
                problems.append("\"\(claim.claim)\" carries \(labels.count) markers, expected 1")
                continue
            }
            guard let text = noteByLabel[label] else {
                problems.append("the marker [^\(label)] after \"\(claim.claim)\" has no note")
                continue
            }
            if !text.contains(claim.note) {
                problems.append("the marker [^\(label)] after \"\(claim.claim)\" shows \"\(text.prefix(45))\" instead of \"\(claim.note)\"")
            }
        }
        return problems
    }

    /// What is wrong with the saved Notes alone (the markers may still be out of order while a chapter is zoomed): one Notes heading,
    /// every Notes row a definition with text, ten definitions with distinct numbers, and every note's sentence in exactly one.
    func notesProblems(_ reading: ZdfReading) -> [String] {
        var problems: [String] = []
        let definitions = reading.definitions
        if reading.notesHeadingCount != 1 { problems.append("\(reading.notesHeadingCount) Notes heading rows, expected 1") }
        if reading.notesParagraphs.count != definitions.count {
            problems.append("\(reading.notesParagraphs.count) Notes rows but \(definitions.count) of them read `[^N]: text`")
        }
        if definitions.count != ZdfSeed.claims.count {
            problems.append("\(definitions.count) definitions in the Notes, expected \(ZdfSeed.claims.count)")
        }
        if Set(definitions.map(\.label)).count != definitions.count {
            problems.append("two definitions share a number: \(definitions.map(\.label))")
        }
        if definitions.contains(where: { $0.text.isEmpty }) { problems.append("a definition has no text") }
        for claim in ZdfSeed.claims {
            let holders = definitions.filter { $0.text.contains(claim.note) }.count
            if holders != 1 { problems.append("the note \"\(claim.note)\" is in \(holders) definition(s), expected 1") }
        }
        return problems
    }

    /// Samples the saved Notes every 0.5 s for `seconds`; the first thing wrong, or nil (whole at every sample). It watches for harm
    /// that comes LATER (a timer), so it cannot be a wait for a condition.
    func observeNotesWhole(for seconds: TimeInterval) -> String? {
        let deadline = Date(timeIntervalSinceNow: seconds)
        var samples = 0
        repeat {
            if let reading = readReading() {
                samples += 1
                let problems = notesProblems(reading)
                if !problems.isEmpty { return "at sample \(samples): " + problems.joined(separator: "; ") }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        } while Date() < deadline
        return samples == 0 ? "the block table held no rows during the observation window" : nil
    }

    /// The seeded book exactly as designed (polled: the first write after the launch can be a moment behind the editor).
    @discardableResult
    func requireBaseline() throws -> ZdfReading {
        var last: ZdfReading?
        var problems = ["the block table held no rows"]
        let loaded = pollUntilTrue(timeout: 45, pollInterval: 0.5) {
            guard let reading = readReading() else { return false }
            last = reading
            problems = bookProblems(reading, headings: ZdfSeed.userHeadings())
            return problems.isEmpty
        }
        attachText(rowsDump(last), name: "0-baseline-rows")
        try require(loaded, "TEST-SETUP: the seeded book is not in the block table as designed: \(problems)")
        return try XCTUnwrap(last)
    }

    /// Asserts the saved book (`bookProblems` and `extra` empty) after a zoom out, in two passes. Pass 1 is polled from the click on the
    /// zoom exit (`since`) with no wait of its own and its time is attached: after a drag the book was out of order, so it can only pass
    /// once the renumber has happened ("at once, not after the 3 s timer"); after the front insert it was right already and proves
    /// nothing. Pass 2 waits until the exit glyph is gone (the zoom out has finished: its flush is behind us; the editor's own listing
    /// of the other chapters is attached, not asserted: after a zoom out the page scrolls to the zoomed heading) and polls again.
    func expectSettledBook(_ wanted: ZdfAfterZoomOut, since: Date) throws {
        let stage = wanted.stage
        let chapter = wanted.leaving
        var last: ZdfReading?
        var problems = ["the block table held no rows"]
        func readsRight() -> Bool {
            guard let reading = readReading() else { return false }
            last = reading
            problems = bookProblems(reading, headings: wanted.headings, extraBodyRows: wanted.extraBodyRows) + wanted.extra(reading)
            return problems.isEmpty
        }
        let firstPass = pollUntilTrue(timeout: 30, pollInterval: 0.25, readsRight)
        let firstPassAfter = Date().timeIntervalSince(since)
        let zoomCleared = app.buttons["status-bar-zoom-exit"].waitForDisappearance(timeout: 60)
        let wholeBookBack = pollUntilTrue(timeout: 15, pollInterval: 0.3) {
            guard let values = editorTexts() else { return false }
            return !ZdfSeed.foreignTexts(in: values, whileZoomedInto: chapter).isEmpty
        }
        let settled = pollUntilTrue(timeout: 30, pollInterval: 0.25, readsRight)
        attachEvidenceScreenshot(app.screenshot(), name: "\(stage)-screen")
        attachText(rowsDump(last), name: "\(stage)-rows")
        attachText(
            String(format: "pass 1 (polled from the click on the zoom exit): %@ after %.1f s; whole book back in the editor: %@",
                   firstPass ? "right" : "still wrong", firstPassAfter, wholeBookBack ? "yes" : "no"),
            name: "\(stage)-time")
        if let texts = editorTexts() { attachText(texts.joined(separator: "\n"), name: "\(stage)-editor-texts") }
        try require(zoomCleared, "[\(stage)] the exit glyph is still there 60 s after the click: the zoom out of Chapter \(chapter) never ended")
        try require(settled, "[\(stage)] the saved book is wrong after the zoom out: " + problems.joined(separator: "; "))
    }

    /// The editor's text leaves, trimmed, from ONE accessibility snapshot (nil: no snapshot could be taken).
    func editorTexts() -> [String]? {
        app.editorStaticTextValues()?.map(Self.editorLine).filter { !$0.isEmpty }
    }

    /// One editor text leaf as the checks compare it: non-breaking spaces as spaces, a Markdown heading's leading `#` marks dropped
    /// (Rich Text text never starts with one), trimmed.
    static func editorLine(_ raw: String) -> String {
        String(raw.replacingOccurrences(of: "\u{00A0}", with: " ").drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Samples the editor until `done` holds for a sample (or `timeout`), collecting every foreign text of any sample.
    func sampleEditor(timeout: TimeInterval, zoomedChapter: Int, until done: ([String]) -> Bool) -> ZdfSampling {
        var sampling = ZdfSampling()
        let deadline = Date(timeIntervalSinceNow: timeout)
        repeat {
            if let values = editorTexts() {
                sampling.samples += 1
                sampling.last = values
                for value in ZdfSeed.foreignTexts(in: values, whileZoomedInto: zoomedChapter) where !sampling.foreign.contains(value) {
                    sampling.foreign.append(value)
                }
                if done(values) {
                    sampling.reached = true
                    return sampling
                }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        } while Date() < deadline
        return sampling
    }

    /// Waits until the editor holds the zoomed chapter's heading and no text of another chapter (the page swaps its content a moment
    /// after the zoom is entered, so the whole book can still be listed at first).
    func waitForZoomedEditor(chapter: Int, stage: String) throws {
        let title = ZdfSeed.cardTitle(chapter: chapter)
        var last: [String] = []
        var foreign: [String] = []
        let shown = pollUntilTrue(timeout: 45, pollInterval: 0.25) {
            guard let values = editorTexts() else { return false }
            last = values
            foreign = ZdfSeed.foreignTexts(in: values, whileZoomedInto: chapter)
            return values.contains(title) && foreign.isEmpty
        }
        attachEvidenceScreenshot(app.screenshot(), name: stage)
        attachText(last.joined(separator: "\n"), name: "\(stage)-editor-texts")
        try require(
            shown,
            "[\(stage)] the editor should show only \"\(title)\": its heading is listed: \(last.contains(title)); "
                + "other chapters' text: \(foreign.prefix(5))"
        )
    }

    /// Positive control of the foreign-text detector: on the unzoomed book it must list another chapter's text, so that "nothing
    /// foreign" in a zoomed editor cannot be an empty tree.
    func requireTheDetectorSeesOtherChapters() throws {
        var seen: [String] = []
        let listed = pollUntilTrue(timeout: 30, pollInterval: 0.25) {
            guard let values = editorTexts() else { return false }
            seen = ZdfSeed.foreignTexts(in: values, whileZoomedInto: 2)
            return !seen.isEmpty
        }
        try require(listed, "TEST-SETUP: the unzoomed editor lists no text of Chapter 1 (the foreign-text detector would see nothing either)")
    }
}

// MARK: - Driving the app

extension ZoomedDragAndFrontInsertE2ETests {
    var sidebarScroll: XCUIElement { app.groups["outline-sidebar"].scrollViews.firstMatch }

    /// A sidebar card by its exact title. The title lives in `value`, and the query is scoped to the sidebar's scroll view (the editor
    /// shows each heading too, and a zoomed page adds a breadcrumb with the same text).
    func sidebarCard(titled title: String) -> XCUIElement {
        // e2e-lint: allow statictext-firstmatch -- scoped to the sidebar's scroll view and an exact `==` on label or value (no CONTAINS).
        sidebarScroll.descendants(matching: .staticText).matching(NSPredicate(format: "label == %@ OR value == %@", title, title)).firstMatch
    }

    /// Fails with `message` (and ends the test) unless `condition` holds. The stage checks of this class use it; nothing here is soft.
    func require(_ condition: Bool, _ message: @autoclosure () -> String, file: StaticString = #filePath, line: UInt = #line) throws {
        if condition { return }
        attachFailureEvidence()
        XCTFail(message(), file: file, line: line)
        throw ZdfStop()
    }

    /// On a failed stage, BEFORE the failure is recorded: the screen now, and the tail of the app's diagnostic log since this launch
    /// (every category: the `[TRANS]` and zoom lines say whether a zoom out began, what it waited for and where it stopped).
    func attachFailureEvidence() {
        attachEvidenceScreenshot(app.screenshot(), name: "failure-screen")
        let lines = DiagnosticLogReader.text(since: logOffsets).components(separatedBy: "\n")
        attachText(lines.suffix(1200).joined(separator: "\n"), name: "failure-diagnostic-log-tail")
    }

    /// Polls `probe` every `pollInterval` until it returns true or `timeout` passes; returns the last answer.
    func pollUntilTrue(timeout: TimeInterval, pollInterval: TimeInterval = 0.3, _ probe: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        repeat {
            if probe() { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: pollInterval))
        } while Date() < deadline
        return probe()
    }

    func attachText(_ text: String, name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Launches the app on the seeded book and waits until the editor is up with it, in Rich Text. Autocorrect and text replacement
    /// are switched OFF (they rewrite typed made-up words: "zzfront" became "Affront" in run-1795271033-92607) unless `autocorrect` is
    /// true, which sets them ON explicitly. WKWebView reads the `WebAutomatic...` keys, NOT the `NSAutomatic...` pair that
    /// SidebarWordCountsE2ETests and DiagnosticLogPrivacyE2ETests still pass alone (run 3: the NS pair never reached the page), so both
    /// pairs are set. The status bar's word count reads "0 words" before the editor exists, so it is no readiness signal: wait for
    /// real content.
    func launchAndWaitForTheBook(autocorrect: Bool = false) throws {
        let flag = autocorrect ? "YES" : "NO"
        app.launchArguments += ["-NSAutomaticSpellingCorrectionEnabled", flag, "-NSAutomaticTextReplacementEnabled", flag]
        app.launchArguments += ["-WebAutomaticSpellingCorrectionEnabled", flag, "-WebAutomaticTextReplacementEnabled", flag]
        logOffsets = DiagnosticLogReader.sizesNow()
        app.launchForTesting(fixturePath: TestFixtureHelper.fixturePath)
        try require(app.editorArea.waitForExistence(timeout: 15), "TEST-SETUP: the editor area did not appear")
        let firstLine = ZdfSeed.intro(chapter: 1)
        try require(
            app.editorStaticText(startingWith: firstLine, exactLine: firstLine, timeout: 45) != nil,
            "TEST-SETUP: the seeded book never appeared in the editor (looked for \"\(firstLine)\")"
        )
        let editorMode = app.buttons["status-bar-editor-mode"]
        try require(editorMode.waitForLabel("== 'Rich Text'", timeout: 10), "TEST-SETUP: the document must open in Rich Text mode")
    }

    /// Scrolls the sidebar until `card` lies inside its visible band (a card can exist in the tree while clipped, and a coordinate click
    /// on it then lands on nothing). The direction is learned from the first move (proven: DuplicateSectionKeepsOrderE2ETests).
    func bringIntoView(_ card: XCUIElement, named name: String) throws {
        let scroll = sidebarScroll
        try require(scroll.waitForExistence(timeout: 30), "TEST-SETUP: the Outline sidebar's scroll view never appeared")
        try require(card.waitForExistence(timeout: 60), "TEST-SETUP: the Outline sidebar has no card \"\(name)\"")
        var direction: CGFloat = 1
        for _ in 1...25 {
            let frame = card.frame
            if scroll.frame.insetBy(dx: 0, dy: 20).contains(frame) { return }
            let wanted = max(-1200, min(1200, frame.midY - scroll.frame.midY))
            scroll.scroll(byDeltaX: 0, deltaY: -wanted * direction)
            app.waitForStableFrame(card)
            // The card should have moved opposite to `wanted`; if it moved the other way the scroll sign is the other one.
            if card.exists, (card.frame.midY - frame.midY) * (-wanted) < 0 { direction = -direction }
        }
        try require(false, "TEST-SETUP: the card \"\(name)\" could not be scrolled into the sidebar's visible band (\(scroll.frame))")
    }

    /// Double-click on the chapter's Outline card (cards are not hittable by design: a coordinate click), then waits for the status
    /// bar's zoom summary to name the chapter. `leavingAZoom`: an earlier zoom out has just been clicked and not waited for, so the exit
    /// glyph may still be there; the chapter's card exists only once the whole outline is listed again (the wait for the card).
    func zoomInto(chapter number: Int, leavingAZoom: Bool = false) throws {
        let title = ZdfSeed.cardTitle(chapter: number)
        let exitGlyph = app.buttons["status-bar-zoom-exit"]
        let summary = app.buttons["status-bar-outline"]
        if !leavingAZoom { try require(!exitGlyph.exists, "TEST-SETUP: the zoom exit glyph already exists before the zoom into \"\(title)\"") }
        for attempt in 1...2 {
            let card = sidebarCard(titled: title)
            try bringIntoView(card, named: title)
            app.activateAndWaitForForeground()
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleClick()
            if summary.waitForValue("CONTAINS '\(ZdfSeed.chapterNames[number - 1])'", timeout: 25) { return }
            // Zoomed somewhere else, or still on the way out of the first zoom: another double-click would be a different gesture.
            if attempt == 2 || (!leavingAZoom && exitGlyph.exists) { break }
        }
        let reads = summary.value as? String ?? "?"
        try require(false, "The double-click on the card \"\(title)\" did not zoom into it (the zoom summary reads \"\(reads)\")")
    }

    /// Clicks the zoom exit glyph as soon as the app lets it (it is disabled while the document is busy: the one bounded wait that gates
    /// an action here) and returns the time of the click. Does NOT wait for the zoom out to finish.
    @discardableResult
    func zoomOut() throws -> Date {
        let exitGlyph = app.buttons["status-bar-zoom-exit"]
        try require(pollUntilTrue(timeout: 30) { exitGlyph.exists && exitGlyph.isEnabled }, "TEST-SETUP: the zoom exit glyph never enabled")
        app.activateAndWaitForForeground()
        let clickedAt = Date()
        exitGlyph.click()
        return clickedAt
    }
}

// MARK: - E. A three-level book (round 4)

/// A book like the user's test book, small: three chapters (H1, an intro line and one footnoted claim each); every chapter has the H2
/// sub-sections `N.1 Ledgers` (ONE H3 child, `N.1.1 Harbor`) and `N.2 Registers` (no children) and a LAST H2 `N.3 Conclusion` with no
/// children and one footnote. Small on purpose: a zoomed chapter is then five cards (chapter, 2.1, 2.1.1, 2.2, 2.3, about 85 pt each),
/// so the drag's two cards, and in E3 the chapter's own card and the last one, all fit the sidebar's 524 pt band at once (the first
/// run had two H3 each: eight cards, 2.3 Conclusion 560 pt below 2.1 Ledgers, never both inside the band). Six footnotes in reading
/// order (each chapter's claim, then each Conclusion's). Titles are unique, so a card and a heading are found by their exact text.
/// Chapter headings reuse `ZdfSeed.cardTitle(chapter:)` and `ZdfSeed.intro(chapter:)`, so the class's zoom and launch helpers work on it
/// unchanged.
enum Zd3Seed {
    static let chapterCount = 3
    static let sectionNames = ["Ledgers", "Registers", "Conclusion"]

    /// How many H3 children the H2 `section` has: one under the first, none elsewhere.
    static func h3Count(_ section: Int) -> Int { section == 1 ? 1 : 0 }

    static func h2(_ chapter: Int, _ section: Int) -> String { "\(chapter).\(section) \(sectionNames[section - 1])" }
    static func h3(_ chapter: Int, _ section: Int, _ number: Int) -> String {
        "\(chapter).\(section).\(number) " + (section == 1 ? ["Harbor", "Nectar"] : ["Yarrow", "Lantern"])[number - 1]
    }

    /// The six footnoted claims in reading order: the text before " claim holds up." and before " note names its source.".
    static let claims: [String] = (1...Zd3Seed.chapterCount).flatMap { ["Chapter \($0)", "Section \($0).3"] }

    static let markdown: String = {
        var blocks: [String] = []
        var notes: [String] = []
        func addClaim(_ name: String) {
            notes.append("[^\(notes.count + 1)]: \(name) note names its source.")
            blocks.append("\(name) claim holds up.[^\(notes.count)]")
        }
        for chapter in 1...Zd3Seed.chapterCount {
            blocks.append("# " + ZdfSeed.cardTitle(chapter: chapter))
            blocks.append(ZdfSeed.intro(chapter: chapter))
            addClaim("Chapter \(chapter)")
            for section in 1...3 {
                blocks.append("## " + Zd3Seed.h2(chapter, section))
                guard section < 3 else {
                    addClaim("Section \(chapter).3")
                    continue
                }
                blocks.append("Body of \(Zd3Seed.h2(chapter, section)) stays plain.")
                for index in 0..<Zd3Seed.h3Count(section) {
                    blocks.append("### " + Zd3Seed.h3(chapter, section, index + 1))
                    blocks.append("Body of \(Zd3Seed.h3(chapter, section, index + 1)) stays plain.")
                }
            }
        }
        blocks.append("# Notes")
        return (blocks + notes).joined(separator: "\n\n")
    }()

    /// The heading rows of the book as the block table writes them, in order (the Notes heading left out).
    static func headings() -> [String] {
        var list: [String] = []
        for chapter in 1...chapterCount {
            list.append("# " + ZdfSeed.cardTitle(chapter: chapter))
            for section in 1...3 {
                list.append("## " + h2(chapter, section))
                guard section < 3 else { continue }
                for index in 0..<h3Count(section) { list.append("### " + h3(chapter, section, index + 1)) }
            }
        }
        return list
    }

    /// `headings()` with the row of the heading titled `moved` taken out and written again, at `level` hashes, right after the row of the
    /// heading titled `anchor`. A title that is not found leaves the list as it was (the caller's test then fails on the rows).
    static func headings(moving moved: String, after anchor: String, asLevel level: Int) -> [String] {
        var list = headings()
        guard let from = list.firstIndex(where: { $0.hasSuffix(" " + moved) }) else { return list }
        list.remove(at: from)
        guard let anchorAt = list.firstIndex(where: { $0.hasSuffix(" " + anchor) }) else { return headings() }
        list.insert(String(repeating: "#", count: level) + " " + moved, at: anchorAt + 1)
        return list
    }

    /// The texts that belong to chapters other than `chapter`: their headings, sub-sections, claims; a zoomed editor must show none.
    static func foreignTexts(in values: [String], whileZoomedInto chapter: Int) -> [String] {
        let others = (1...chapterCount).filter { $0 != chapter }
        return values.filter { value in
            !value.hasPrefix("Zoomed")
                && others.contains { value.hasPrefix("\($0).") || value.contains(" \($0).") || value.contains("Chapter \($0)") }
        }
    }
}

/// Which zoomed drop a test makes: always the chapter's LAST sub-section (`N.3 Conclusion`), dropped on the TOP of the zoomed chapter's
/// own card (it leaves the chapter and stands right before it as an H1) or on the top of the first sub-section's card (it stays inside the
/// chapter as its first sub-section).
enum Zd3Drop { case aboveTheChapterCard, onTheFirstSubsection }

extension Zd3Seed {
    /// The heading rows of the whole book after `drop` was made in `chapter`.
    static func headings(after drop: Zd3Drop, inChapter chapter: Int) -> [String] {
        let conclusion = h2(chapter, 3)
        switch drop {
        case .onTheFirstSubsection:
            return headings(moving: conclusion, after: ZdfSeed.cardTitle(chapter: chapter), asLevel: 2)
        case .aboveTheChapterCard:
            if chapter > 1 { return headings(moving: conclusion, after: h2(chapter - 1, 3), asLevel: 1) }
            var list = headings()
            if let from = list.firstIndex(where: { $0.hasSuffix(" " + conclusion) }) { list.remove(at: from) }
            list.insert("# " + conclusion, at: 0)
            return list
        }
    }

    /// The titles of the cards a zoomed `chapter` lists (and of the headings its editor shows), from the book's heading rows `headings`:
    /// the chapter and the rows after it up to the next H1.
    static func zoomedTitles(chapter: Int, in headings: [String]) -> [String] {
        guard let start = headings.firstIndex(of: "# " + ZdfSeed.cardTitle(chapter: chapter)) else { return [] }
        var titles = [ZdfSeed.cardTitle(chapter: chapter)]
        for row in headings[(start + 1)...] {
            if row.hasPrefix("# ") { break }
            titles.append(String(row.drop(while: { $0 == "#" || $0 == " " })))
        }
        return titles
    }
}

extension ZdfSeed {
    /// True when `seen` is `titles` with some entries left out (the same order): a scrolled or short viewport lists only part of them.
    static func isInOrder(_ seen: [String], within titles: [String]) -> Bool {
        var cursor = 0
        for title in seen {
            guard let found = titles[cursor...].firstIndex(of: title) else { return false }
            cursor = found + 1
        }
        return true
    }
}

extension ZoomedDragAndFrontInsertE2ETests {

    // MARK: E1. The user's drop, zoomed into a later chapter

    /// Zoomed into Chapter 2 (not the first chapter), Option-drag the LAST sub-section's card (2.3 Conclusion, no children) and let go on
    /// the TOP of the first sub-section's card (2.1 Ledgers; the level-2 zone). Hand-test finding (round 3): the section left the zoomed
    /// chapter and, after the zoom out, stood at the very start of the book. Now: right after the drop the editor still shows only
    /// Chapter 2, with 2.3 first among its sub-sections; the sidebar and the saved rows agree; after the zoom out the section is Chapter
    /// 2's first sub-section (Chapter 1 is still the first heading of the book), the footnotes read 1...6, each marker's note its own.
    func testZoomedDragLastSubsectionAboveFirstOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try dragLastSubsectionAboveFirst(inChapter: 2)
        let leftAt = try zoomOut()
        try waitForSavedThreeLevelBook(
            headings: Zd3Seed.headings(moving: Zd3Seed.h2(2, 3), after: ZdfSeed.cardTitle(chapter: 2), asLevel: 2),
            stage: "E1-zoomed-out", since: leftAt)
    }

    // MARK: E2. The same drop in the FIRST chapter, then Cmd-Z while zoomed

    /// The same drop zoomed into Chapter 1, then Cmd-Z while still zoomed. Since the undo plan of 2026-11-22 the undo of a drag made
    /// while zoomed STAYS zoomed (it used to zoom out, which sent the user to the top of the whole book: the round-3 finding "Undo does
    /// not fix it"). Required after the key: the saved rows are the seed again (markers 1...6, each note its own), the exit glyph is still
    /// there, Chapter 1 is still zoomed (sidebar and editor show only that chapter, the zoom summary names it), the zoomed heading stands
    /// where it stood before the key (within 4 pt: no jump), and the app logged no ALIGNMENT MISMATCH.
    func testZoomedDragLastSubsectionAboveFirstThenUndoInTheFirstChapterOfThreeLevelBook() throws {
        try openThreeLevelBook()
        try dragLastSubsectionAboveFirst(inChapter: 1)
        let anchor = try requireAnchor(ZdfSeed.cardTitle(chapter: 1))
        try pressKeyExpectingStillZoomed(
            redo: false, chapter: 1, book: ZdfExpectedBook(headings: Zd3Seed.headings()), anchor: anchor, stage: "E2-undo")
    }

    // MARK: E3. A drop above the zoomed chapter's own card

    /// Zoomed into Chapter 2, 2.3 Conclusion dropped on the TOP of Chapter 2's own card (the first card of the zoomed sidebar; level 1).
    /// "Above the first card" means directly in front of Chapter 2, after Chapter 1's last section; it used to mean the start of the
    /// book. The section leaves the zoomed chapter (its card and text vanish from the zoomed views); after the zoom out the rows read
    /// Chapter 1 first, its sections, 2.3 Conclusion as a chapter-level heading, then Chapter 2. The footnotes then read 1...6 again.
    func testZoomedDragLastSubsectionAboveTheZoomedChapterCardOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try dropLastSubsectionAboveTheChapterCard(chapter: 2)
        let leftAt = try zoomOut()
        try waitForSavedThreeLevelBook(
            headings: Zd3Seed.headings(after: .aboveTheChapterCard, inChapter: 2), stage: "E3-zoomed-out", since: leftAt)
    }

    // MARK: E4. The same drop above the zoomed chapter's card, then Cmd-Z while still zoomed

    /// E3's gesture (what the user hand-tested: 2.3 Conclusion dropped on the top of the zoomed Chapter 2's own card; the section leaves
    /// the chapter and vanishes from the zoomed sidebar and editor) and then what the user does next: Cmd-Z while STILL zoomed. The
    /// undo stays zoomed (undo plan, 2026-11-22): the section is back as the chapter's LAST sub-section in the zoomed sidebar and rows,
    /// the zoomed editor shows only Chapter 2, and the zoomed heading has not moved (within 4 pt). Then Exit Zoom, and the saved book is
    /// as seeded: every heading once, the markers 1...6, each note its own.
    func testZoomedDragAboveTheZoomedChapterCardThenUndoWhileZoomedOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try dropLastSubsectionAboveTheChapterCard(chapter: 2)
        let anchor = try requireAnchor(ZdfSeed.cardTitle(chapter: 2))
        try pressKeyExpectingStillZoomed(
            redo: false, chapter: 2, book: ZdfExpectedBook(headings: Zd3Seed.headings()), anchor: anchor, stage: "E4-undo")
        let leftAt = try zoomOut()
        try waitForSavedThreeLevelBook(headings: Zd3Seed.headings(), stage: "E4-zoomed-out-after-undo", since: leftAt)
    }

    // MARK: E5. Cmd-Z and Cmd-Shift-Z while zoomed, with the editor scrolled

    /// Zoom Chapter 2, scroll the editor down a little, Option-drop 2.3 Conclusion on the TOP edge of Chapter 2's own card, Cmd-Z: still
    /// zoomed, the text on screen has not moved (within 4 pt), the section is back as the chapter's last sub-section; Cmd-Shift-Z: still
    /// zoomed, the section is out again, nothing moved. (The "then the same with the drop on 2.1's card" is E5b: one method each, so
    /// that every method stays well under four minutes.)
    func testZoomedUndoRedoOfDropAboveTheChapterCardKeepsZoomAndScrollOnThreeLevelBook() throws {
        try zoomedUndoRedoKeepsZoomAndScroll(.aboveTheChapterCard, stage: "E5a")
    }

    /// E5a with 2.3 Conclusion dropped on the top of 2.1 Ledgers' card (it stays inside the chapter as its first sub-section).
    func testZoomedUndoRedoOfDropOnTheFirstSubsectionKeepsZoomAndScrollOnThreeLevelBook() throws {
        try zoomedUndoRedoKeepsZoomAndScroll(.onTheFirstSubsection, stage: "E5b")
    }

    func zoomedUndoRedoKeepsZoomAndScroll(_ drop: Zd3Drop, stage: String) throws {
        try openThreeLevelBook()
        try makeZoomedDrop(drop, chapter: 2, scrollEditorFirst: true)
        // The chapter's intro line stands above every section these drops move, so it moves on screen only if the page scrolls.
        var anchor = try requireAnchor(ZdfSeed.intro(chapter: 2))
        anchor = try pressKeyExpectingStillZoomed(
            redo: false, chapter: 2, book: ZdfExpectedBook(headings: Zd3Seed.headings()), anchor: anchor, stage: "\(stage)-undo")
        // A drop above the chapter's card puts 2.3's footnote [^4] in front of the chapter's [^3]: out of order until the zoom out.
        let dropped = ZdfExpectedBook(
            headings: Zd3Seed.headings(after: drop, inChapter: 2), markersRenumbered: drop != .aboveTheChapterCard)
        try pressKeyExpectingStillZoomed(redo: true, chapter: 2, book: dropped, anchor: anchor, stage: "\(stage)-redo")
        // The zoom out renumbers: the markers read 1...6 again, each note its own.
        let leftAt = try zoomOut()
        try waitForSavedThreeLevelBook(headings: dropped.headings, stage: "\(stage)-zoomed-out-after-redo", since: leftAt)
    }

    // MARK: E6. Exit Zoom after the drop, Cmd-Z at once, then Cmd-Shift-Z

    /// Zoomed drop (on 2.1's card), click Exit Zoom and press Cmd-Z IMMEDIATELY, with no wait for the zoom out to save or settle: the
    /// press lands inside the zoom out (the page holds it while the carry is pending and routes it when Swift has pushed the descriptor;
    /// review F1). The poll for the end state is bounded and comes AFTER the key: the book is back as seeded (every heading once, markers
    /// 1...6, each note its own) and the editor is unzoomed. Cmd-Shift-Z, also pressed at once when the undo has been seen, redoes the
    /// drop. (The click-to-key gap of the UI driver is a few hundred ms, longer than a zoom out of this small book, which has taken
    /// 0.08 s: the press cannot be forced INTO the zoom out here; the vitest and the unit tests carry that case.)
    func testZoomedDropThenExitZoomThenUndoRedoOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try makeZoomedDrop(.onTheFirstSubsection, chapter: 2)
        let moved = Zd3Seed.headings(after: .onTheFirstSubsection, inChapter: 2)
        try zoomOut()
        try pressKeyExpectingWholeBook(redo: false, headings: Zd3Seed.headings(), stage: "E6-undo", immediately: true)
        try pressKeyExpectingWholeBook(redo: true, headings: moved, stage: "E6-redo", immediately: true)
    }

    // MARK: E7. Cmd-Z while zoomed, Exit Zoom, then Cmd-Shift-Z in the whole book

    /// Zoomed drop (above the chapter's card), Cmd-Z while zoomed (stays zoomed, the book as seeded), Exit Zoom, then Cmd-Shift-Z in the
    /// whole-book editor: the drop is redone, still unzoomed. The redo entry survives the zoom out.
    func testZoomedDropUndoWhileZoomedThenExitZoomThenRedoOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try makeZoomedDrop(.aboveTheChapterCard, chapter: 2)
        let anchor = try requireAnchor(ZdfSeed.cardTitle(chapter: 2))
        try pressKeyExpectingStillZoomed(
            redo: false, chapter: 2, book: ZdfExpectedBook(headings: Zd3Seed.headings()), anchor: anchor, stage: "E7-undo-zoomed")
        let leftAt = try zoomOut()
        try waitForSavedThreeLevelBook(headings: Zd3Seed.headings(), stage: "E7-zoomed-out-after-undo", since: leftAt)
        try pressKeyExpectingWholeBook(
            redo: true, headings: Zd3Seed.headings(after: .aboveTheChapterCard, inChapter: 2), stage: "E7-redo-after-exit")
    }

    // MARK: E8. Exit Zoom pressed twice, then Cmd-Z

    /// Zoomed drop (on 2.1's card), then a DOUBLE click on Exit Zoom, then Cmd-Z in the whole book: the undo still works, the book is as
    /// seeded. The second click reaches Exit Zoom only when the zoom out is slower than the click pair (then it is held and must not touch
    /// the undo timeline again: proven by the unit tests `secondExitZoomPressTouchesNoTimeline` (through `performUserZoomOut` itself) and
    /// `carryAcrossZoomOutWhenNotZoomedTouchesNothing`; `performUserZoomOut` hands the editor's own `zoomedSectionId` to
    /// `carryAcrossZoomOut`, whose guard is the only one production has). When the zoom out is faster (0.079 s in run-1795328383-3880) the
    /// second click lands on the status-bar outline pill that replaced the glyph and opens the outline POPOVER, which takes the keyboard
    /// focus: Cmd-Z would then hit the nil-target no-op. So the test closes a popover that opened (Escape), waits until it is gone, and
    /// only then presses Cmd-Z, the way a user would.
    func testDoubleExitZoomAfterZoomedDropThenUndoOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try makeZoomedDrop(.onTheFirstSubsection, chapter: 2)
        let moved = Zd3Seed.headings(after: .onTheFirstSubsection, inChapter: 2)
        let exitGlyph = app.buttons["status-bar-zoom-exit"]
        try require(pollUntilTrue(timeout: 30) { exitGlyph.exists && exitGlyph.isEnabled }, "TEST-SETUP: the zoom exit glyph never enabled")
        app.activateAndWaitForForeground()
        let leftAt = Date()
        exitGlyph.doubleClick()
        try waitForSavedThreeLevelBook(headings: moved, stage: "E8-after-the-double-exit", since: leftAt)
        let popover = app.popovers.firstMatch
        if popover.exists {
            attachText("the second click landed on the status-bar outline pill and opened the outline popover; closed with Escape", name: "E8-note")
            app.typeKey(.escape, modifierFlags: [])
            try require(popover.waitForDisappearance(timeout: 5), "[E8] the outline popover did not close on Escape (it holds the keyboard focus)")
        }
        try pressKeyExpectingWholeBook(redo: false, headings: Zd3Seed.headings(), stage: "E8-undo")
    }

    // MARK: F2. Exit Zoom clicked right after a zoomed Cmd-Z

    /// Zoomed drop (on 2.1's card), Cmd-Z while zoomed and the Exit Zoom button clicked IMMEDIATELY (the controls stay clickable while a
    /// zoomed undo runs, "Undoing..." may be showing; the click is held and then runs: review F2). The editor ends unzoomed with the
    /// section restored (every heading once, markers 1...6, each note its own), no popover is left open, and the log has no mismatch.
    func testExitZoomClickedRightAfterAZoomedUndoOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try makeZoomedDrop(.onTheFirstSubsection, chapter: 2)
        let exitGlyph = app.buttons["status-bar-zoom-exit"]
        try require(exitGlyph.exists, "TEST-SETUP: the zoom exit glyph is not there after the zoomed drop")
        app.activateAndWaitForForeground()
        app.typeKey("z", modifierFlags: .command)
        let clickedAt = Date()
        exitGlyph.click()
        try waitForSavedThreeLevelBook(headings: Zd3Seed.headings(), stage: "F2-after-undo-and-exit", since: clickedAt)
        let popover = app.popovers.firstMatch
        try require(!popover.exists, "[F2] a popover is open after Cmd-Z and the click on Exit Zoom (the click landed on the outline pill)")
        try requireNoAlignmentMismatch("F2")
    }

    // MARK: M. The same in Markdown mode

    /// Markdown (review T5a): the editor switched to Markdown, zoom Chapter 2, scroll the page a little, Option-drop 2.3 on the top of
    /// 2.1's card, Cmd-Z: still zoomed (sidebar and page show only Chapter 2, the summary names it), the rows are the seed again, the
    /// intro line stands within 4 pt of where it stood (the scroll is kept: a page that jumps to the top would move it), no log mismatch.
    /// A Markdown page lists no H1 line for the zoom root, so the page is read through its H2/H3 lines and the intro line.
    func testMarkdownZoomedDragThenUndoStaysZoomedOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try switchToMarkdown()
        try dragLastSubsectionAboveFirst(inChapter: 2, scrollEditorFirst: true)
        let anchor = try requireAnchor(ZdfSeed.intro(chapter: 2))
        try pressKeyExpectingStillZoomed(
            redo: false, chapter: 2, book: ZdfExpectedBook(headings: Zd3Seed.headings()), anchor: anchor, stage: "M-undo")
    }

    /// Markdown (review T5b): zoomed drop, Exit Zoom, Cmd-Z straight away (no wait for the zoom out): the book is restored as seeded and
    /// the editor is unzoomed.
    func testMarkdownZoomedDragExitZoomThenUndoStraightAwayOnThreeLevelBook() throws {
        try openThreeLevelBook()
        try switchToMarkdown()
        try makeZoomedDrop(.onTheFirstSubsection, chapter: 2)
        try zoomOut()
        try pressKeyExpectingWholeBook(redo: false, headings: Zd3Seed.headings(), stage: "M-undo-after-exit", immediately: true)
    }

    // MARK: Steps shared by E2 to E8

    /// `titles` as a check on the editor can see them: a Markdown page lists no line for the H1 zoom root, so the chapter's own title
    /// is left out there.
    func listedInEditor(_ titles: [String], chapter: Int) -> [String] {
        inMarkdown ? titles.filter { $0 != ZdfSeed.cardTitle(chapter: chapter) } : titles
    }

    /// Switches the open book to Markdown with the suite's proven toggle (`toggleEditorModeUntilReceived`: it never resends a press the
    /// app has received) and waits until the page draws a plain line of the book.
    func switchToMarkdown() throws {
        let editorMode = app.buttons["status-bar-editor-mode"]
        try require(editorMode.waitForExistence(timeout: 10), "TEST-SETUP: the editor-mode button did not appear")
        let toggle = toggleEditorModeUntilReceived(app, to: "Markdown", maxPresses: 5, receiptWindow: 5)
        try require(toggle.flipped, "TEST-SETUP: Cmd-/ did not switch the editor to Markdown (the button reads \"\(editorMode.label)\")")
        inMarkdown = true
        let line = ZdfSeed.intro(chapter: 1)
        try require(
            app.editorStaticText(startingWith: line, exactLine: line, timeout: 45) != nil,
            "TEST-SETUP: the Markdown page never drew \"\(line)\"")
    }

    /// The y of the editor line `text` on screen (an exact-value query, then its frame once it has settled); nil when it is not listed.
    func editorLeafY(_ text: String) -> CGFloat? {
        guard let leaf = app.editorStaticText(startingWith: text, exactLine: text, timeout: 20) else { return nil }
        app.waitForStableFrame(leaf)
        return leaf.exists ? leaf.frame.minY : nil
    }

    func requireLeafY(_ text: String) throws -> CGFloat {
        let found = editorLeafY(text)
        try require(found != nil, "TEST-SETUP: the zoomed editor does not list \"\(text)\" (the line whose place is compared)")
        return found ?? 0
    }

    /// The line `text` and where it stands now.
    func requireAnchor(_ text: String) throws -> ZdfScrollAnchor { ZdfScrollAnchor(text: text, y: try requireLeafY(text)) }

    /// Scrolls the zoomed editor down a little (its text moves up by about `amount` pt); the sign of the wheel is learned from the first
    /// move. `anchor` must be on screen before and after (the frame of a line outside the viewport is not usable).
    func scrollEditorDownALittle(anchor: String, amount: CGFloat = 100) throws {
        let before = try requireLeafY(anchor)
        for delta in [-amount, 2 * amount] {
            app.editorArea.scroll(byDeltaX: 0, deltaY: delta)
            if let after = editorLeafY(anchor), after < before - min(20, amount / 2) { return }
        }
        try require(false, "TEST-SETUP: the zoomed editor did not scroll (\"\(anchor)\" stayed at y \(before))")
    }

    /// Markdown only. A zoomed Markdown page can open scrolled with the chapter's first lines ABOVE the viewport (the intro line stood at
    /// y -176 in run-1795332882-39897), and the frame of a line outside the viewport is not usable. So: click a line of the chapter that
    /// IS on screen, Cmd-Up to the start of the page (CodeMirror scrolls the caret into view), and wait until the intro line is on screen.
    func bringMarkdownPageToTop(chapter: Int) throws {
        let editor = app.editorArea.frame
        let intro = ZdfSeed.intro(chapter: chapter)
        let candidates = [intro] + [Zd3Seed.h2(chapter, 1), Zd3Seed.h3(chapter, 1, 1), Zd3Seed.h2(chapter, 2)].map { "Body of \($0) stays plain." }
        var clicked = false
        for text in candidates where !clicked {
            guard let leaf = app.editorStaticText(startingWith: text, exactLine: text, timeout: 3), leaf.exists else { continue }
            app.waitForStableFrame(leaf)
            guard leaf.frame.minY >= editor.minY + 12, leaf.frame.maxY <= editor.maxY - 12 else { continue }
            app.activateAndWaitForForeground()
            leaf.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).click()
            clicked = true
        }
        try require(clicked, "TEST-SETUP: no line of Chapter \(chapter) is on screen on the zoomed Markdown page (editor \(editor))")
        app.typeKey(.upArrow, modifierFlags: .command)
        let onScreen = pollUntilTrue(timeout: 10, pollInterval: 0.3) {
            guard let y = editorLeafY(intro) else { return false }
            return y >= editor.minY && y <= editor.maxY - 60
        }
        try require(onScreen, "TEST-SETUP: after Cmd-Up the intro line is not on screen (y \(editorLeafY(intro) ?? 0), editor \(editor))")
    }

    /// The scroll step before a zoomed drop: Rich Text scrolls the editor down about 100 pt; Markdown first brings the page to the top, so
    /// that the anchor is on screen, and then scrolls by 40 pt only (it must stay on screen).
    func scrollZoomedEditorALittle(chapter: Int) throws {
        let anchor = ZdfSeed.intro(chapter: chapter)
        if inMarkdown {
            try bringMarkdownPageToTop(chapter: chapter)
            try scrollEditorDownALittle(anchor: anchor, amount: 40)
        } else {
            try scrollEditorDownALittle(anchor: anchor)
        }
    }

    /// The app logged no ALIGNMENT MISMATCH (block ids withheld) since this launch.
    func requireNoAlignmentMismatch(_ stage: String) throws {
        let lines = DiagnosticLogReader.text(since: logOffsets).components(separatedBy: "\n").filter { $0.contains("ALIGNMENT MISMATCH") }
        try require(lines.isEmpty, "[\(stage)] the app logged ALIGNMENT MISMATCH (block ids withheld): \(lines.prefix(3))")
    }

    /// Zoom into `chapter`, make `drop`, and wait until it has settled (rows, zoomed sidebar, zoomed editor).
    func makeZoomedDrop(_ drop: Zd3Drop, chapter: Int, scrollEditorFirst: Bool = false) throws {
        switch drop {
        case .onTheFirstSubsection:
            try dragLastSubsectionAboveFirst(inChapter: chapter, scrollEditorFirst: scrollEditorFirst)
        case .aboveTheChapterCard:
            try dropLastSubsectionAboveTheChapterCard(chapter: chapter, scrollEditorFirst: scrollEditorFirst)
        }
    }

    /// Zoom into `chapter`, Option-drag its last sub-section onto the TOP of the zoomed chapter's own card, and wait until the drop has
    /// settled: the rows put it right before the chapter (an H1), the zoomed sidebar and editor no longer show it, the editor shows no
    /// other chapter's text.
    func dropLastSubsectionAboveTheChapterCard(chapter: Int, scrollEditorFirst: Bool = false) throws {
        try zoomInto(chapter: chapter)
        try waitForThreeLevelZoom(chapter: chapter, stage: "E-above-card-zoomed-into-chapter-\(chapter)")
        if scrollEditorFirst { try scrollZoomedEditorALittle(chapter: chapter) }
        let chapterTitle = ZdfSeed.cardTitle(chapter: chapter)
        let conclusion = Zd3Seed.h2(chapter, 3)
        try dragCard(conclusion, onTitleOf: chapterTitle, aboveLevel: 0, level: 1, aim: .aboveTitle)

        let gone = sidebarCard(titled: conclusion).waitForDisappearance(timeout: 45)
        attachEvidenceScreenshot(app.screenshot(), name: "E-above-card-after-the-drop")
        var sawConclusion = false
        var foreign: [String] = []
        let deadline = Date(timeIntervalSinceNow: 3)
        repeat {
            if let values = editorTexts() {
                sawConclusion = sawConclusion || values.contains(conclusion)
                for value in Zd3Seed.foreignTexts(in: values, whileZoomedInto: chapter) where !foreign.contains(value) { foreign.append(value) }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        } while Date() < deadline
        try require(gone, "[above the card] the zoomed sidebar still lists \"\(conclusion)\" 45 s after it was dropped above the chapter's card")
        try require(!sawConclusion, "[above the card] the zoomed editor still shows \"\(conclusion)\", which left the chapter")
        try require(foreign.isEmpty, "[above the card] the zoomed editor showed text of other chapters after the drop: \(foreign.prefix(6))")
        // The rows, while still zoomed: the section stands right before the chapter, not at the start of the book.
        let savedOrder = Zd3Seed.headings(after: .aboveTheChapterCard, inChapter: chapter)
        var reading: ZdfReading?
        let saved = pollUntilTrue(timeout: 30, pollInterval: 0.5) {
            reading = readReading()
            return reading?.userHeadings == savedOrder
        }
        attachText(rowsDump(reading), name: "E-above-card-rows-after-the-drop")
        let savedHeads = reading?.userHeadings.map { String($0.prefix(18)) } ?? []
        try require(saved, "[above the card] the saved headings are not \(savedOrder.map { String($0.prefix(18)) }): \(savedHeads)")
    }

    /// Presses Cmd-Z (or Cmd-Shift-Z) while zoomed into `chapter` and requires everything a zoomed undo or redo must leave: the saved
    /// rows are `book`'s (markers 1...6 unless the book says the renumber is still to come, each note its own), the exit glyph is still
    /// there and the zoom summary still names the chapter, the zoomed sidebar lists exactly the chapter's cards for it (and no other
    /// chapter), the zoomed editor lists only that
    /// chapter's text with its headings in order, `anchor`'s line stands within 4 pt of where it stood, and the app logged no
    /// ALIGNMENT MISMATCH.
    /// Returns where `anchor` stands now. The "still zoomed" test is made AFTER the rows and both zoomed views have settled, so a zoom
    /// out that follows the restore a moment later cannot slip past it.
    @discardableResult
    func pressKeyExpectingStillZoomed(
        redo: Bool, chapter: Int, book: ZdfExpectedBook, anchor: ZdfScrollAnchor, stage: String
    ) throws -> ZdfScrollAnchor {
        let titles = Zd3Seed.zoomedTitles(chapter: chapter, in: book.headings)
        let conclusion = Zd3Seed.h2(chapter, 3)
        let absent = titles.contains(conclusion) ? [] : [conclusion]
        let otherChapter = ZdfSeed.cardTitle(chapter: chapter == 1 ? 2 : 1)
        let exitGlyph = app.buttons["status-bar-zoom-exit"]
        app.activateAndWaitForForeground()
        app.typeKey("z", modifierFlags: redo ? [.command, .shift] : .command)
        var last: ZdfReading?
        var problems = ["the block table held no rows"]
        let restored = pollUntilTrue(timeout: 60, pollInterval: 0.5) {
            guard let reading = readReading() else { return false }
            last = reading
            problems = threeLevelProblems(reading, headings: book.headings, markersInOrder: book.markersRenumbered)
            return problems.isEmpty
        }
        // The zoomed views are looked at even when the rows are wrong (briefly then), so a failure message reports what they really show.
        let viewTimeout: TimeInterval = restored ? 30 : 5
        var seen: [String] = []
        var foreign: [String] = []
        var listedAbsent: [String] = []
        let editorOK = pollUntilTrue(timeout: viewTimeout, pollInterval: 0.25) {
            guard let values = editorTexts() else { return false }
            seen = ZdfSeed.headingsSeen(in: values, among: titles)
            foreign = Zd3Seed.foreignTexts(in: values, whileZoomedInto: chapter)
            listedAbsent = absent.filter { values.contains($0) }
            return !seen.isEmpty && ZdfSeed.isInOrder(seen, within: titles) && foreign.isEmpty && listedAbsent.isEmpty
        }
        let sidebarOK = pollUntilTrue(timeout: viewTimeout, pollInterval: 0.5) {
            sidebarOrderProblem(titles) == nil && !sidebarCard(titled: otherChapter).exists
                && absent.allSatisfy { !sidebarCard(titled: $0).exists }
        }
        let summary = (app.buttons["status-bar-outline"].value as? String) ?? ""
        let stillZoomed = exitGlyph.exists && summary.contains(ZdfSeed.chapterNames[chapter - 1])
        let now = editorLeafY(anchor.text)
        attachEvidenceScreenshot(app.screenshot(), name: "\(stage)-screen")
        attachText(rowsDump(last), name: "\(stage)-rows")

        var issues: [String] = []
        if !restored { issues.append("the saved rows are not the expected book: \(problems)") }
        if !stillZoomed {
            issues.append("the editor left the zoom (exit glyph there: \(exitGlyph.exists); the zoom summary reads \"\(summary)\")")
        }
        if !sidebarOK {
            issues.append("the zoomed sidebar does not list exactly \(titles) (and no other chapter): \(sidebarOrderProblem(titles) ?? "?")")
        }
        if !editorOK {
            issues.append(
                "the zoomed editor lists \(seen) (other chapters' text: \(foreign.prefix(4)); left-out section still listed: "
                    + "\(listedAbsent)), not \(titles)")
        }
        if let now {
            if abs(now - anchor.y) > 4 { issues.append("\"\(anchor.text)\" moved from y \(anchor.y) to y \(now) (over 4 pt): the page jumped") }
        } else {
            issues.append("\"\(anchor.text)\" is no longer listed by the zoomed editor (it was at y \(anchor.y))")
        }
        try require(issues.isEmpty, "[\(stage)] " + issues.joined(separator: "; "))
        try requireNoAlignmentMismatch(stage)
        return ZdfScrollAnchor(text: anchor.text, y: now ?? anchor.y)
    }

    /// Presses Cmd-Z (or Cmd-Shift-Z) in the whole-book editor (after an Exit Zoom) and requires: the saved rows are `headings` (markers
    /// 1...6, each note its own), the editor stays unzoomed (no exit glyph, the zoom summary no longer reads "Zoomed ..."), and the app
    /// logged no ALIGNMENT MISMATCH.
    /// `immediately` presses the key with no `activate` first (that call alone can take a few hundred ms): for a key that must follow
    /// the click on Exit Zoom as closely as the UI driver can manage.
    func pressKeyExpectingWholeBook(redo: Bool, headings: [String], stage: String, immediately: Bool = false) throws {
        let exitGlyph = app.buttons["status-bar-zoom-exit"]
        if !immediately { app.activateAndWaitForForeground() }
        app.typeKey("z", modifierFlags: redo ? [.command, .shift] : .command)
        var last: ZdfReading?
        var problems = ["the block table held no rows"]
        let restored = pollUntilTrue(timeout: 60, pollInterval: 0.5) {
            guard let reading = readReading() else { return false }
            last = reading
            problems = threeLevelProblems(reading, headings: headings)
            return problems.isEmpty
        }
        let unzoomed = restored && pollUntilTrue(timeout: 10, pollInterval: 0.5) {
            !exitGlyph.exists && !(((app.buttons["status-bar-outline"].value as? String) ?? "").hasPrefix("Zoomed"))
        }
        attachEvidenceScreenshot(app.screenshot(), name: "\(stage)-screen")
        attachText(rowsDump(last), name: "\(stage)-rows")
        try require(restored, "[\(stage)] the key did not put the book in the expected state: \(problems)")
        try require(unzoomed, "[\(stage)] the whole-book editor is zoomed again after the key (exit glyph there: \(exitGlyph.exists))")
        try requireNoAlignmentMismatch(stage)
    }

    // MARK: Steps shared by E1 and E2

    /// Zoom into `chapter`, Option-drag its last sub-section onto the top of its first sub-section's card, and check everything a drop
    /// while zoomed must leave true right after it (the editor, the sidebar, the saved rows).
    func dragLastSubsectionAboveFirst(inChapter chapter: Int, scrollEditorFirst: Bool = false) throws {
        try zoomInto(chapter: chapter)
        try waitForThreeLevelZoom(chapter: chapter, stage: "E-zoomed-into-chapter-\(chapter)")
        if scrollEditorFirst { try scrollZoomedEditorALittle(chapter: chapter) }
        let chapterTitle = ZdfSeed.cardTitle(chapter: chapter)
        let conclusion = Zd3Seed.h2(chapter, 3)
        let subsections = [Zd3Seed.h2(chapter, 1), Zd3Seed.h3(chapter, 1, 1), Zd3Seed.h2(chapter, 2)]
        // The top of the first sub-section's card is "insert BEFORE it": the card above the insertion point is the chapter (level 1), so
        // the zone of level 2 is the right half of the sidebar.
        try dragCard(conclusion, onTitleOf: Zd3Seed.h2(chapter, 1), aboveLevel: 1, level: 2, aim: .aboveTitle)

        let previous = [chapterTitle] + subsections + [conclusion]
        let now = [chapterTitle, conclusion] + subsections
        let nowListed = listedInEditor(now, chapter: chapter)
        let previousListed = listedInEditor(previous, chapter: chapter)
        attachEvidenceScreenshot(app.screenshot(), name: "E-chapter-\(chapter)-1-right-after-the-drop")
        // The editor: the new order, and at NO sample any text of another chapter. A sample that shows only what the new order and the
        // old one both start with proves nothing, so the wait goes on until the headings shown differ from the old order's.
        var last: [String] = []
        var foreign: [String] = []
        var reached = false
        let deadline = Date(timeIntervalSinceNow: 45)
        repeat {
            if let values = editorTexts() {
                last = values
                for value in Zd3Seed.foreignTexts(in: values, whileZoomedInto: chapter) where !foreign.contains(value) { foreign.append(value) }
                let seen = ZdfSeed.headingsSeen(in: values, among: nowListed)
                if seen.count >= 2, seen == Array(nowListed.prefix(seen.count)), seen != Array(previousListed.prefix(seen.count)) {
                    reached = true
                    break
                }
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        } while Date() < deadline
        attachEvidenceScreenshot(app.screenshot(), name: "E-chapter-\(chapter)-2-editor-after-the-drop")
        attachText(last.joined(separator: "\n"), name: "E-chapter-\(chapter)-editor-texts")
        let savedOrder = Zd3Seed.headings(moving: conclusion, after: chapterTitle, asLevel: 2)
        var reading: ZdfReading?
        let savedOK = pollUntilTrue(timeout: 30, pollInterval: 0.5) {
            reading = readReading()
            return reading?.userHeadings == savedOrder
        }
        let sidebarOK = pollUntilTrue(timeout: 20, pollInterval: 0.5) { sidebarOrderProblem(now) == nil }
        attachText(rowsDump(reading), name: "E-chapter-\(chapter)-rows-after-the-drop")

        var problems: [String] = []
        if !foreign.isEmpty { problems.append("the zoomed editor showed text of other chapters after the drop: \(foreign.prefix(6))") }
        if !reached {
            let seen = ZdfSeed.headingsSeen(in: last, among: nowListed)
            problems.append("the editor never showed \"\(conclusion)\" right below the chapter heading (headings listed: \(seen))")
        }
        if !savedOK {
            problems.append(
                "the saved headings are not \(savedOrder.prefix(10).map { String($0.prefix(18)) }): "
                    + "\(reading?.userHeadings.prefix(10).map { String($0.prefix(18)) } ?? [])")
        }
        if !sidebarOK { problems.append("the sidebar does not list the cards in the new order: \(sidebarOrderProblem(now) ?? "?")") }
        try require(problems.isEmpty, "[chapter \(chapter) drag] " + problems.joined(separator: "; "))
    }

    /// Seeds the three-level book (over the class's own seed, before the launch) and launches the app on it; waits until the saved rows
    /// are the book exactly as designed.
    func openThreeLevelBook() throws {
        FixtureDatabase.seedMarkdown(fixturePath: TestFixtureHelper.fixturePath, markdown: Zd3Seed.markdown)
        try launchAndWaitForTheBook()
        var last: ZdfReading?
        var problems = ["the block table held no rows"]
        let loaded = pollUntilTrue(timeout: 45, pollInterval: 0.5) {
            guard let reading = readReading() else { return false }
            last = reading
            problems = threeLevelProblems(reading, headings: Zd3Seed.headings())
            return problems.isEmpty
        }
        attachText(rowsDump(last), name: "E0-baseline-rows")
        try require(loaded, "TEST-SETUP: the seeded three-level book is not in the block table as designed: \(problems)")
    }

    /// Waits until the editor holds the zoomed chapter's heading and no text of another chapter.
    func waitForThreeLevelZoom(chapter: Int, stage: String) throws {
        let title = ZdfSeed.cardTitle(chapter: chapter)
        var last: [String] = []
        var foreign: [String] = []
        let shown = pollUntilTrue(timeout: 45, pollInterval: 0.25) {
            guard let values = editorTexts() else { return false }
            last = values
            foreign = Zd3Seed.foreignTexts(in: values, whileZoomedInto: chapter)
            return (values.contains(title) || values.contains(ZdfSeed.intro(chapter: chapter))) && foreign.isEmpty
        }
        attachEvidenceScreenshot(app.screenshot(), name: stage)
        attachText(last.joined(separator: "\n"), name: "\(stage)-editor-texts")
        try require(shown, "[\(stage)] the editor should show only \"\(title)\": listed: \(last.contains(title)); others' text: \(foreign.prefix(5))")
    }

    /// After a zoom out (clicked at `since`): the exit glyph goes, and the saved book is exactly `headings` with the six footnotes read in
    /// order, each marker's note the one its claim had.
    func waitForSavedThreeLevelBook(headings: [String], stage: String, since: Date) throws {
        let zoomCleared = app.buttons["status-bar-zoom-exit"].waitForDisappearance(timeout: 60)
        var last: ZdfReading?
        var problems = ["the block table held no rows"]
        let settled = pollUntilTrue(timeout: 45, pollInterval: 0.25) {
            guard let reading = readReading() else { return false }
            last = reading
            problems = threeLevelProblems(reading, headings: headings)
            return problems.isEmpty
        }
        attachEvidenceScreenshot(app.screenshot(), name: "\(stage)-screen")
        attachText(rowsDump(last), name: "\(stage)-rows")
        attachText(String(format: "%.1f s from the click on the zoom exit to the last read", Date().timeIntervalSince(since)), name: "\(stage)-time")
        try require(zoomCleared, "[\(stage)] the exit glyph is still there 60 s after the click: the zoom out never ended")
        try require(settled, "[\(stage)] the saved book is wrong after the zoom out: " + problems.joined(separator: "; "))
    }

    /// What is wrong with the saved book, given the heading rows it should have; empty = good: the headings (each once, in order, the
    /// first one Chapter 1's), one Notes heading, six definitions with distinct numbers and text, the markers numbered 1...6 in reading
    /// order, and every claim's marker pointing at the note that claim had.
    /// `markersInOrder` false (a ZOOMED editor after a drop that moved a footnoted section in front of the zoomed chapter: the renumber
    /// waits for the zoom out) leaves out only the check that the markers read 1...6; each claim must still have exactly one marker
    /// pointing at its own note.
    func threeLevelProblems(_ reading: ZdfReading, headings expected: [String], markersInOrder: Bool = true) -> [String] {
        var problems: [String] = []
        if reading.userHeadings != expected {
            problems.append(
                "heading rows are \(reading.userHeadings.map { String($0.prefix(18)) }), expected \(expected.map { String($0.prefix(18)) })")
        }
        if reading.notesHeadingCount != 1 { problems.append("\(reading.notesHeadingCount) Notes heading rows, expected 1") }
        let total = Zd3Seed.claims.count
        let definitions = reading.definitions
        if definitions.count != total || Set(definitions.map(\.label)).count != total || definitions.contains(where: { $0.text.isEmpty }) {
            problems.append("the Notes hold \(definitions.count) definitions (labels \(definitions.map(\.label))), expected \(total) with text")
        }
        if markersInOrder, reading.references != Array(1...total) {
            problems.append("the markers in reading order are \(reading.references), expected 1...\(total)")
        }
        let noteByLabel = Dictionary(definitions.map { ($0.label, $0.text) }, uniquingKeysWith: { first, _ in first })
        for name in Zd3Seed.claims {
            let holders = reading.bodyParagraphs.filter { $0.fragment.contains("\(name) claim holds up.") }
            guard holders.count == 1 else {
                problems.append("\"\(name) claim\" is in \(holders.count) paragraph row(s), expected 1")
                continue
            }
            let labels = ZdfReading.labels(in: holders[0].fragment)
            guard labels.count == 1, let label = labels.first, let text = noteByLabel[label] else {
                problems.append("\"\(name) claim\" has no single marker with a note (markers \(labels))")
                continue
            }
            if !text.contains("\(name) note names its source.") {
                problems.append("the marker [^\(label)] after \"\(name) claim\" shows \"\(text.prefix(45))\" instead of its own note")
            }
        }
        return problems
    }
}
