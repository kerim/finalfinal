//
//  MarkdownRetryFlushGuardTests.swift
//  final finalTests
//
//  t-1cefd8b3: the Markdown retry flush (`StructuralUndoController.flushTypingForMarkdownRetry`, used by the Delete, Duplicate, drag and
//  Version History restore clicks when the page answers `leadersMismatch`) reads the page's live text, takes it into the content record
//  (`adoptMarkdownPageText`: `sourceContent`, `content` and the coordinator's `lastPushedContent`) and writes it through the queue.
//  The write has a guard set (no close or switch armed, the editor idle and in Markdown mode, NOT ZOOMED, the same project). The
//  function used to adopt first and check the guards only inside the write, so a zoom that began while the page was being read left
//  the content record holding the page's text with nothing written for it. The guards are now checked before the adopt.
//
//  Real page, real rows, real writer (`MarkdownClickRig`, `observesPage: true`: a real coordinator is the adopt's observer and the page's
//  `contentChanged` handler). The retry flush is called directly, the same call the clicks' retry routes make. The page's text is set
//  with the rig's `type(_:)`; the page reports it to the coordinator about 50 ms later, so the rig waits for that report to land and
//  THEN puts the content record back to the book, which makes the record and the page differ and leaves nothing in flight that could
//  move the record. Needs `cd web && pnpm build` first.
//
//  Break patch (a change in production code that must make the test fail), and the failure it shows:
//
//   testTheRetryFlushDoesNotAdoptThePagesTextWhileAZoomIsActive
//        BREAK: in `flushTypingForMarkdownRetry` (StructuralUndoController+MarkdownEditorFirst.swift) take the page's text into the record
//               before the guard check: move the `editorState.adoptMarkdownPageText(raw)` line above `guard guardsHold() else {`.
//        FAILS: "the retry flush adopted the page's text into the content record while a zoom was active"
//   testTheRetryFlushStillAdoptsAndSavesThePagesTextWhenNoGuardFails
//        A guard test, no break patch: it stays green with the fix and with the old order, and fails if the guard check is made to
//        refuse a flush whose guards hold.
//

import Foundation
import XCTest
@testable import final_final

@MainActor
final class MarkdownRetryFlushGuardTests: XCTestCase {

    private var rig: MarkdownClickRig!

    override func tearDown() async throws {
        rig?.editorState.zoomedSectionId = nil
        rig?.restore()
        rig = nil
        try await super.tearDown()
    }

    private struct StuckError: Error {}

    private static let book =
        "# Chapter 1\n\nFirst chapter text.\n\n# Chapter 2\n\nSecond chapter text.\n\n# Chapter 3\n\nThird chapter text."

    /// What the page holds while Chapter 2 is zoomed: that chapter alone.
    private static let zoomedChapter2 = "# Chapter 2\n\nSecond chapter text."

    /// The whole book with a word typed at the end of Chapter 2's paragraph.
    private static let bookWithTyping = book.replacingOccurrences(of: "Second chapter text.", with: "Second chapter text. zq7")

    /// Runs `work` and gives up after 20 s: the test fails and stops (a bug is a red test, never a stuck run).
    private func within<T>(_ what: String, _ work: @escaping @MainActor () async -> T) async throws -> T {
        guard let value = await runWithin(20, work) else {
            XCTFail("stuck for 20 s: \(what)")
            throw StuckError()
        }
        return value
    }

    /// A rig on `book` whose page then holds `pageText` while the content record is the book again (and the rows are the book): the
    /// page and the record differ, and the page's own report of the change has already landed, so nothing is in flight that could move
    /// the record. Returns the page's raw text.
    @discardableResult
    private func startRig(pageHolds pageText: String) async throws -> String {
        rig = try await MarkdownClickRig(markdown: Self.book, observesPage: true)
        try await rig.type(pageText)
        let page = try await rig.pageText()
        // A bounded wait for the page's report, with no verdict on it: if it ever lands it has by now, and if it never does there is
        // nothing to wait for. Either way the record is set explicitly below.
        _ = await rig.waitUntil(2) { self.rig.editorState.sourceContent == page }
        rig.editorState.content = Self.book
        rig.editorState.sourceContent = Self.book
        XCTAssertNotEqual(page, Self.book, "premise: the page's text differs from the content record")
        return page
    }

    // CLAIM: a zoom is active when the retry flush has read the page (the page holds the zoomed chapter alone). The flush must leave
    // the content record exactly as it was: `content` and `sourceContent` are NOT replaced by the page's text, nothing is written, and
    // the answer is false (the text is not in the rows). Before t-1cefd8b3 the text was adopted first, and `writeNow`'s own guard check
    // then abandoned the write, so the record kept the zoomed text with no write behind it.
    func testTheRetryFlushDoesNotAdoptThePagesTextWhileAZoomIsActive() async throws {
        let page = try await startRig(pageHolds: Self.zoomedChapter2)
        let chapter2 = try rig.section("Chapter 2")
        let rowsBefore = try rig.writerRig.storedText()
        rig.editorState.zoomedSectionId = chapter2.id
        let controller = rig.controller
        let pid = rig.pid

        let flushed = try await within("the retry flush") { await controller.flushTypingForMarkdownRetry(projectId: pid) }

        XCTAssertFalse(flushed, "a retry flush while a zoom is active reported that the page's text is in the rows")
        XCTAssertEqual(
            rig.editorState.content, Self.book,
            "the retry flush adopted the page's text into the content record while a zoom was active (page: \(page.debugDescription))")
        XCTAssertEqual(
            rig.editorState.sourceContent, Self.book,
            "the retry flush adopted the page's text into the source copy while a zoom was active")
        XCTAssertEqual(try rig.writerRig.storedText(), rowsBefore, "the retry flush wrote the rows while a zoom was active")
    }

    // CLAIM (guard test): with no zoom and every other guard holding, the retry flush still does its whole job: it adopts the page's text
    // into the content record and writes it, so the typing is in the rows and the answer is true.
    func testTheRetryFlushStillAdoptsAndSavesThePagesTextWhenNoGuardFails() async throws {
        let page = try await startRig(pageHolds: Self.bookWithTyping)
        XCTAssertFalse(try rig.writerRig.storedText().contains("zq7"), "premise: the typing is not in the rows yet")
        XCTAssertNil(rig.editorState.zoomedSectionId, "premise: no zoom")
        let controller = rig.controller
        let pid = rig.pid

        let flushed = try await within("the retry flush") { await controller.flushTypingForMarkdownRetry(projectId: pid) }

        XCTAssertTrue(flushed, "the retry flush did not report the page's text as saved")
        XCTAssertEqual(rig.editorState.sourceContent, page, "the retry flush did not adopt the page's text into the source copy")
        XCTAssertEqual(
            rig.editorState.content,
            SectionSyncService.stripBibliographyMarker(from: rig.sectionSync.stripSectionAnchors(from: page)),
            "the retry flush did not adopt the page's text into the content record")
        XCTAssertTrue(
            try rig.writerRig.storedText().contains("Second chapter text. zq7"), "the typing never reached the rows through the retry flush")
    }
}
