//
//  EditorBatchFixesE2ETests.swift
//  final finalUITests
//
//  DISPOSABLE real-app proof for three Rich Text editor fixes of the editor-bugs-batch (each test launches its own fixture):
//
//    1. testClickBelowTextFocusesEditorAndTypingLands (t-b2b2f192): in a short document a click in the blank space BELOW the last
//       line used to land on the non-editable `#editor` wrapper, focus nothing, and the typing that followed went nowhere. Now the
//       click puts the caret at the end of the document. Proof: click far below the text, type a marker, the marker is at the END of
//       the last paragraph (read back from the database). Done twice in a row; before the second click the caret is moved to the
//       START of the document, so a click that merely left the old caret alone could not pass.
//    2. testEmptyProjectShowsNoSectionBreakGlyph (t-80a57748): the first open of an EMPTY project showed a lone section-break glyph
//       (the section sign) instead of an empty page, because ProseMirror filled the required first block with the first block type it
//       could create, which is `section_break`. Proof: the section sign is observable in this app's accessibility tree at all (a control
//       document with a real break), then an empty project shows none, right after the editor is ready and again after typing "hello",
//       and the typed text is saved as a paragraph with no section-break row.
//    3. testDuplicateParagraphCaretSurvivesModeSwitch (t-7536ea39): when a paragraph's text repeats (here in all three chapters), the
//       caret mapping chose the FIRST copy when the editor switched Rich Text to Markdown. Proof: caret at the end of the THIRD copy,
//       switch to Markdown, type a marker, switch back; the marker is in the third copy's row and in neither of the first two.
//
//  How it reads the app (the recorded e2e-verify patterns): typed text is read back from the fixture database with a bounded poll
//  (never a single read, never the accessibility tree for text that came from two typing actions); the section sign is searched in one
//  `snapshot()` of `editor-area` walked in-process; the mode switch is `toggleEditorModeUntilReceived` (never resends a received
//  toggle); the editor-ready moment of the empty project is the app's own "editor-ready gate satisfied" log line (the word count reads
//  "0 words" there by design, and a heading-less empty page exposes no paragraph to wait for); every paragraph the caret probe reads is
//  41 characters or fewer; the markers are letters and digits only (Rich Text saves through the serializer, which escapes `_` and `*`).
//
//  An XCTFail ends the method (continueAfterFailure is false), so the evidence screenshots are attached BEFORE the assertion that can
//  abort the method.
//

import XCTest

private struct BatchStop: Error {}

final class EditorBatchFixesE2ETests: XCTestCase {
    var app: XCUIApplication!

    /// One line of body text, well under the 41 characters the caret probe can read as one visual line.
    static let shortParagraph = "A short line of body text."
    static let shortHeading = "# Short Chapter"
    /// The paragraph that repeats in every chapter of test 3: 32 characters, 5 words (the probe's expectation).
    static let repeatedParagraph = "The same paragraph repeats here."
    static let repeatedParagraphWords = 5
    static let sectionSign = "\u{00A7}"
    static let rowEnd = "###ROWEND###"

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.targetApp()
        app.terminate()
        // toggleEditorModeUntilReceived reads the app's diagnostic log; test 2 waits for the "editor-ready gate satisfied" line, which
        // is only written with the Diagnostics toggle on. Inline predictive text can swallow keystrokes (e2e-verify, "Runner environment").
        app.launchEnvironment["FF_UI_TESTING_FORCE_DIAGNOSTIC_LOGGING"] = "1"
        app.launchArguments += [
            "-com.kerim.final-final.diagnosticsLoggingEnabled", "YES",
            "-NSAutomaticInlinePredictionEnabled", "NO"
        ]
        try TestFixtureHelper.setupFixture(from: self)
    }

    override func tearDownWithError() throws {
        app.terminate()
        TestFixtureHelper.cleanupFixture()
    }

    // MARK: - 1. A click below the text puts the caret at the end of the document (t-b2b2f192)

    func testClickBelowTextFocusesEditorAndTypingLands() throws {
        let path = TestFixtureHelper.fixturePath
        // A heading first: a heading-less seed defeats the readiness checks (e2e-verify, "Fixtures").
        FixtureDatabase.seedMarkdown(fixturePath: path, markdown: "\(Self.shortHeading)\n\n\(Self.shortParagraph)")
        app.launchForTesting(fixturePath: path)
        try require(app.editorArea.waitForExistence(timeout: 15), "TEST-SETUP: the editor area did not appear")
        guard let paragraph = app.editorStaticText(
            startingWith: Self.shortParagraph, exactLine: Self.shortParagraph, timeout: 30
        ) else {
            XCTFail("TEST-SETUP: the seeded paragraph never appeared in the editor\n\(app.editorStaticTextsDump())")
            return
        }
        app.waitForStableFrame(paragraph)
        try require(paragraph.exists, "TEST-SETUP: the seeded paragraph left the accessibility tree while its frame settled")
        let lastLineMaxY = paragraph.frame.maxY

        // Round 1: click far below the one-line document, type a marker.
        let markerA = "BELOWA" + String(shortUUID().prefix(6))
        try clickFarBelowTheText(lastLineMaxY: lastLineMaxY)
        typeAtTheCaret(markerA)
        let landedA = pollUntilTrue(timeout: 25) { self.blockFragments(ofType: "paragraph").last?.hasSuffix(markerA) == true }
        attachEvidenceScreenshot(app.screenshot(), name: "after-first-click-below-and-typing")
        XCTAssertTrue(
            landedA,
            "After a click in the blank space below the text, \"\(markerA)\" did not land at the END of the last paragraph "
                + "(the click focused nothing, or the caret went somewhere else). Rows: \(blockDump())"
        )

        // Round 2: move the caret to the START of the document first (Cmd-Up), so only a click that really puts the caret at the
        // end of the document can make the second marker land after the first.
        let markerB = "BELOWB" + String(shortUUID().prefix(6))
        app.activateAndWaitForForeground()
        app.typeKey(.upArrow, modifierFlags: .command)
        try clickFarBelowTheText(lastLineMaxY: lastLineMaxY)
        typeAtTheCaret(markerB)
        let landedB = pollUntilTrue(timeout: 25) { self.blockFragments(ofType: "paragraph").last?.hasSuffix(markerA + markerB) == true }
        attachEvidenceScreenshot(app.screenshot(), name: "after-second-click-below-and-typing")
        XCTAssertTrue(
            landedB,
            "The SECOND click in the blank space (the caret had been moved to the start of the document) did not put the caret at the end: "
                + "\"\(markerB)\" is not right after \"\(markerA)\" at the end of the last paragraph. Rows: \(blockDump())"
        )
        XCTAssertEqual(
            blockFragments(ofType: "heading"), [Self.shortHeading],
            "The heading must be untouched (a marker that went to the start of the document would show here). Rows: \(blockDump())"
        )
        XCTAssertEqual(
            blockFragments(ofType: "paragraph"), [Self.shortParagraph + markerA + markerB],
            "The document's one paragraph must be the original line with both markers appended, in order. Rows: \(blockDump())"
        )
    }

    /// One click in the blank space of the editor: the middle of its width, 60 % of the way down. Guards that the point really is far
    /// below the last line of text (a document that grew to fill the editor would make the click an ordinary click on text).
    private func clickFarBelowTheText(lastLineMaxY: CGFloat) throws {
        let editor = app.editorArea.frame
        let clickY = editor.minY + editor.height * 0.6
        try require(
            clickY - lastLineMaxY >= 100,
            "TEST-SETUP: the click point (y=\(Int(clickY))) is not far enough below the last line of text (bottom at y=\(Int(lastLineMaxY))); "
                + "editor frame \(XCUIApplication.describeFrame(editor))"
        )
        app.activateAndWaitForForeground()
        app.editorArea.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).click()
    }

    // MARK: - 2. An empty project shows no section-break glyph (t-80a57748)

    func testEmptyProjectShowsNoSectionBreakGlyph() throws {
        // Phase 1, the control: the section sign must be observable in this app's accessibility tree at all, or "none shown" below
        // would pass for the wrong reason. A document with a REAL section break shows it.
        let controlPath = TestFixtureHelper.fixturePath
        FixtureDatabase.seedMarkdown(
            fixturePath: controlPath, markdown: "# Control Chapter\n\n<!-- ::break:: -->\n\nAfter the break."
        )
        app.launchForTesting(fixturePath: controlPath)
        try require(app.editorArea.waitForExistence(timeout: 15), "TEST-SETUP: the editor area did not appear (control document)")
        try require(
            app.editorStaticText(startingWith: "After the break.", exactLine: "After the break.", timeout: 30) != nil,
            "TEST-SETUP: the control document's paragraph never appeared in the editor"
        )
        let controlSeen = pollUntilTrue(timeout: 15) { self.editorShowsSectionSign() == true }
        attachEvidenceScreenshot(app.screenshot(), name: "control-document-with-a-real-section-break")
        XCTAssertTrue(
            controlSeen,
            "TEST-SETUP: a document with a real section break never showed the section sign anywhere under editor-area, so this test "
                + "cannot see the glyph it looks for and \"no glyph\" below would prove nothing.\n\(app.editorStaticTextsDump())"
        )

        // Phase 2: the empty project, on a fresh copy of the fixture (nothing of the control run is left in it).
        app.terminate()
        TestFixtureHelper.cleanupFixture()
        try TestFixtureHelper.setupFixture(from: self)
        let emptyPath = TestFixtureHelper.fixturePath
        FixtureDatabase.seedMarkdown(fixturePath: emptyPath, markdown: "")
        let seeded = FixtureDatabase.read(
            fixturePath: emptyPath, sql: "SELECT (SELECT count(*) FROM block) || '|' || (SELECT length(markdown) FROM content LIMIT 1);"
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        try require(seeded == "0|0", "TEST-SETUP: the empty project must have no blocks and no markdown, read \"\(seeded)\"")

        let logOffsets = DiagnosticLogReader.sizesNow()
        app.launchForTesting(fixturePath: emptyPath)
        try require(app.editorArea.waitForExistence(timeout: 15), "TEST-SETUP: the editor area did not appear (empty project)")
        let ready = pollUntilTrue(timeout: 30) {
            DiagnosticLogReader.text(since: logOffsets).contains("editor-ready gate satisfied")
        }
        attachEvidenceScreenshot(app.screenshot(), name: "empty-project-right-after-first-open")
        try require(
            ready,
            "TEST-SETUP: the app's \"editor-ready gate satisfied\" log line never appeared for the empty project; log:\n"
                + DiagnosticLogReader.text(since: logOffsets)
        )
        let atOpen = settledSectionSignReading(timeout: 10)
        XCTAssertEqual(
            atOpen, false,
            "The first open of an EMPTY project shows the section-break glyph (the section sign) instead of an empty page"
                + (atOpen == nil ? " -- or the accessibility tree could not be read at all" : "")
        )

        // Typing "hello" works: a click in the blank page, then the text is saved as a paragraph, with no section-break row.
        app.activateAndWaitForForeground()
        app.editorArea.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).click()
        typeAtTheCaret("hello")
        let saved = pollUntilTrue(timeout: 25) { self.blockFragments(ofType: "paragraph").contains { $0.contains("hello") } }
        let afterTyping = settledSectionSignReading(timeout: 10)
        attachEvidenceScreenshot(app.screenshot(), name: "empty-project-after-typing-hello")
        XCTAssertTrue(
            saved,
            "\"hello\", typed into the empty project after a click in the page, was not saved as a paragraph. Rows: \(blockDump())"
        )
        XCTAssertEqual(
            afterTyping, false,
            "After typing into the empty project the section-break glyph (the section sign) is showing"
                + (afterTyping == nil ? " -- or the accessibility tree could not be read at all" : "")
        )
        XCTAssertEqual(
            blockCount(ofType: "section_break"), 0,
            "The empty project's document must not contain a section break. Rows: \(blockDump())"
        )
    }

    /// Whether anything under editor-area shows the section sign, from ONE snapshot walked in-process (the label or the value of any
    /// node); nil when the snapshot could not be taken (never read as "absent": a caller that asserts absence needs a real reading).
    private func editorShowsSectionSign() -> Bool? {
        for attempt in 1...3 {
            do {
                return Self.snapshotShowsSectionSign(try app.editorArea.snapshot())
            } catch {
                print("[EditorBatchFixes] snapshot() of editor-area failed (attempt \(attempt)): \(error)")
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
            }
        }
        return nil
    }

    /// The first real reading (not nil) of `editorShowsSectionSign()` within `timeout`; nil when none was possible.
    private func settledSectionSignReading(timeout: TimeInterval) -> Bool? {
        var reading: Bool?
        _ = pollUntilTrue(timeout: timeout) {
            reading = self.editorShowsSectionSign()
            return reading != nil
        }
        return reading
    }

    private static func snapshotShowsSectionSign(_ snapshot: XCUIElementSnapshot) -> Bool {
        snapshot.children.contains { child in
            child.label.contains(sectionSign) || ((child.value as? String)?.contains(sectionSign) ?? false)
                || snapshotShowsSectionSign(child)
        }
    }

    // MARK: - 3. The caret in a repeated paragraph survives the switch to Markdown (t-7536ea39)

    func testDuplicateParagraphCaretSurvivesModeSwitch() throws {
        let path = TestFixtureHelper.fixturePath
        let text = Self.repeatedParagraph
        FixtureDatabase.seedMarkdown(
            fixturePath: path,
            markdown: "# One\n\n\(text)\n\n# Two\n\n\(text)\n\n# Three\n\n\(text)"
        )
        app.launchForTesting(fixturePath: path)
        try require(app.editorArea.waitForExistence(timeout: 15), "TEST-SETUP: the editor area did not appear")
        try require(
            app.buttons["status-bar-editor-mode"].waitForLabel("== 'Rich Text'", timeout: 15),
            "TEST-SETUP: the document must open in Rich Text mode"
        )

        // The caret goes to the end of the THIRD copy: the lowest of the three identical paragraphs on screen.
        try placeCaretAtEndOfLowestCopy(of: text)

        try switchMode(to: "Markdown")
        try require(
            app.waitForEditorText("# Three", timeout: 20),
            "TEST-SETUP: the Markdown editor never showed the document's raw text (\"# Three\")"
        )
        // The caret is put back a moment after the new editor shows its text: read it (select to the line start, collapse back)
        // until it sits at the end of a line of the repeated paragraph, then type. Best effort and bounded: the assertions below
        // decide the test, this only keeps the typing from racing the restore.
        var caretRestored = false
        for _ in 1...4 where !caretRestored {
            caretRestored = app.caretSelectionProbe(expectedWords: Self.repeatedParagraphWords, atEnd: true) == "ok"
        }

        let marker = "DUPCARET" + String(shortUUID().prefix(6))
        typeAtTheCaret(marker)

        try switchMode(to: "Rich Text")
        let landed = pollUntilTrue(timeout: 30) { self.blockFragments(ofType: "paragraph").contains { $0.contains(marker) } }
        let paragraphs = blockFragments(ofType: "paragraph")
        attachEvidenceScreenshot(app.screenshot(), name: "after-markdown-round-trip")
        attachText((app.editorStaticTextValues() ?? ["(no snapshot)"]).joined(separator: "\n"), name: "rich-text-static-texts-after-round-trip")
        XCTAssertTrue(
            landed,
            "The marker \"\(marker)\" typed in Markdown never reached the saved paragraphs (typing dropped, or not saved). Rows: \(blockDump())"
        )
        guard paragraphs.count == 3 else {
            XCTFail("Expected the three chapters' paragraphs, found \(paragraphs.count). Rows: \(blockDump())")
            return
        }
        let copiesWithMarker = paragraphs.enumerated().filter { $0.element.contains(marker) }.map { $0.offset + 1 }
        XCTAssertFalse(paragraphs[0].contains(marker), "The marker landed in the FIRST copy of the paragraph (copies with it: \(copiesWithMarker))")
        XCTAssertFalse(paragraphs[1].contains(marker), "The marker landed in the SECOND copy of the paragraph (copies with it: \(copiesWithMarker))")
        XCTAssertTrue(
            paragraphs[2].contains(marker),
            "The caret was in the THIRD copy, but the marker is not in it (copies with it: \(copiesWithMarker)). Rows: \(blockDump())"
        )
        // Nothing else changed: the marker is the only addition, wherever in the third line it landed.
        XCTAssertEqual(paragraphs[0], text, "The first copy must be unchanged")
        XCTAssertEqual(paragraphs[1], text, "The second copy must be unchanged")
        XCTAssertEqual(
            paragraphs[2].replacingOccurrences(of: marker, with: ""), text,
            "The third copy must be the original text plus the marker. Rows: \(blockDump())"
        )
    }

    /// Clicks the lowest on-screen copy of the identical paragraph `text` (the third chapter's) and leaves the caret at the END of it.
    /// The copies are told apart by their frames (the lowest one is the last in the document), read once the page has settled; the click
    /// is the project's own `clickParagraphLeaf`, and the placement is confirmed with the caret probe (it cannot say WHICH copy: equal
    /// lines read alike, so the frame choice is what picks the third). Never falls back to a blind coordinate.
    private func placeCaretAtEndOfLowestCopy(of text: String) throws {
        let copies = app.editorArea.staticTexts.matching(NSPredicate(format: "value == %@", text))
        let allThree = pollUntilTrue(timeout: 30) { copies.count == 3 }
        try require(allThree, "TEST-SETUP: expected three copies of \"\(text)\" in the editor, found \(copies.count)\n\(app.editorStaticTextsDump())")
        // The document is static here, so an index into this one filtered query is stable; the choice is by frame, not by index.
        let candidates = (0..<3).map { copies.element(boundBy: $0) }
        for candidate in candidates { app.waitForStableFrame(candidate) }
        let tops = candidates.map { $0.exists ? $0.frame.minY : -1 }
        try require(!tops.contains(-1), "TEST-SETUP: a copy of the paragraph left the accessibility tree while its frame settled")
        let sortedTops = tops.sorted()
        try require(
            sortedTops[1] - sortedTops[0] > 20 && sortedTops[2] - sortedTops[1] > 20,
            "TEST-SETUP: the three copies are not at three different heights (tops \(tops))"
        )
        guard let lowestIndex = tops.indices.max(by: { tops[$0] < tops[$1] }) else { throw BatchStop() }
        let lowest = candidates[lowestIndex]
        let editorFrame = app.editorArea.frame
        try require(
            lowest.frame.maxY <= editorFrame.maxY - 40,
            "TEST-SETUP: the third copy is not fully on screen (leaf \(XCUIApplication.describeFrame(lowest.frame)), "
                + "editor \(XCUIApplication.describeFrame(editorFrame)))"
        )

        var attempts: [String] = []
        for along: CGFloat in [0.5, 0.25] {
            var info: [String: Any] = [:]
            let clicked = app.clickParagraphLeaf(lowest, dx: along, into: &info)
            guard clicked else {
                attempts.append("no click was made: \(info)")
                continue
            }
            app.typeKey(.rightArrow, modifierFlags: .command)
            let probe = app.caretSelectionProbe(expectedWords: Self.repeatedParagraphWords, atEnd: true)
            attempts.append("dx=\(along): probe \(probe); \(info)")
            if probe == "ok" { return }
        }
        XCTFail("TEST-SETUP: the click did not put the caret at the end of the third copy's line.\n" + attempts.joined(separator: "\n"))
        throw BatchStop()
    }
}

// MARK: - Shared steps

extension EditorBatchFixesE2ETests {
    /// Cmd-/ until the app has received one and the editor-mode button reports `target` (never resends a received toggle).
    private func switchMode(to target: String) throws {
        let outcome = toggleEditorModeUntilReceived(app, to: target, maxPresses: 5, receiptWindow: 5)
        try require(outcome.received, "The app never received the Cmd-/ to \(target) after \(outcome.presses) press(es)")
        try require(outcome.flipped, "The editor-mode button never reported \(target) after the switch (\(outcome.presses) press(es))")
    }

    /// Types `text` at the caret. Raw `typeText`, on purpose: `typeTextVerifyingLanded` judges the landing from the accessibility tree, which
    /// cannot see a heading-less first paragraph (test 2) and splits text typed onto an existing line (tests 1 and 3), and its repair clears
    /// the whole current line. The landing check here is each caller's own database read-back, which prints the rows when a character drops.
    private func typeAtTheCaret(_ text: String) {
        app.activateAndWaitForForeground()
        // e2e-lint: allow raw-typetext -- the database read-back is the landing check; the helper's repair would delete the line.
        app.typeText(text)
    }

    private func require(
        _ condition: Bool, _ message: @autoclosure () -> String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        if condition { return }
        XCTFail(message(), file: file, line: line)
        throw BatchStop()
    }

    /// Polls `probe` every `pollInterval` until it returns true or `timeout` passes; returns the last answer.
    private func pollUntilTrue(timeout: TimeInterval, pollInterval: TimeInterval = 0.3, _ probe: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        repeat {
            if probe() { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: pollInterval))
        } while Date() < deadline
        return probe()
    }

    private func attachText(_ text: String, name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Reading the saved document

    /// `markdownFragment` of every block of `blockType`, in document order, trimmed. Each row is ended with a sentinel (a fragment can
    /// hold newlines). Safe while the app is open (WAL); callers poll, never read once.
    private func blockFragments(ofType blockType: String) -> [String] {
        let raw = FixtureDatabase.read(
            fixturePath: TestFixtureHelper.fixturePath,
            sql: "SELECT markdownFragment || '\(Self.rowEnd)' FROM block WHERE blockType = '\(FixtureDatabase.escape(blockType))' ORDER BY sortOrder;"
        )
        return rows(from: raw)
    }

    private func blockCount(ofType blockType: String) -> Int {
        let raw = FixtureDatabase.read(
            fixturePath: TestFixtureHelper.fixturePath,
            sql: "SELECT count(*) FROM block WHERE blockType = '\(FixtureDatabase.escape(blockType))';"
        )
        return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    /// Every block row as "type: fragment", for failure messages.
    private func blockDump() -> String {
        let raw = FixtureDatabase.read(
            fixturePath: TestFixtureHelper.fixturePath,
            sql: "SELECT blockType || ': ' || markdownFragment || '\(Self.rowEnd)' FROM block ORDER BY sortOrder;"
        )
        let lines = rows(from: raw)
        return lines.isEmpty ? "(no block rows)" : lines.joined(separator: " | ")
    }

    private func rows(from raw: String) -> [String] {
        raw.components(separatedBy: Self.rowEnd)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
