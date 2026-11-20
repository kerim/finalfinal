//
//  MarkdownRefusedPressRearmTests.swift
//  final finalTests
//
//  t-25733b48: a Markdown Delete or drag-reorder click that gives the press to the old body must re-arm the debounced re-parse, as the
//  Duplicate click does (`testADuplicateThatFallsBackAndIsRefusedByTheOldBodyStillSavesTheTypingMadeJustBefore`, MarkdownEditorFirst
//  DuplicateTests+Hold.swift, S2). The click cancels the pending re-parse (`prepareMarkdownPageForStructuralCommand`); when it then
//  returns nil and the old body refuses before it flushes, nothing would save the typing made just before, so it would sit only in the
//  page until the next keystroke or a close. The click's wrapper schedules the re-parse again from the content record
//  (`rearmMarkdownReparseAfterRefusedPress`).
//
//  Real page, real rows, real writer (`MarkdownClickRig`). The rig has no ContentView: nothing schedules a re-parse by itself when the
//  page reports typing, so a re-parse that reaches the rows here was scheduled by the click's wrapper and by nothing else. Needs
//  `cd web && pnpm build` first.
//
//  Break patches (a one-line change in production code that must make the test fail), and the failure each shows:
//
//   testADeleteThatFallsBackAndIsRefusedByTheOldBodyStillSavesTheTypingMadeJustBefore
//        BREAK: delete the `rearmMarkdownReparseAfterRefusedPress()` line in `performMarkdownEditorFirstDelete`
//               (StructuralUndoController+MarkdownEditorFirst.swift).
//        FAILS: "the re-parse was not re-armed"
//   testADragThatFallsBackStillSavesTheTypingMadeJustBefore
//        BREAK: delete the `rearmMarkdownReparseAfterRefusedPress()` line in `performMarkdownEditorFirstReorder`
//               (StructuralUndoController+MarkdownEditorFirstReorder.swift).
//        FAILS: "the re-parse was not re-armed"
//

import Foundation
import XCTest
@testable import final_final

@MainActor
final class MarkdownRefusedPressRearmTests: XCTestCase {

    private var rig: MarkdownClickRig!

    override func tearDown() async throws {
        rig?.restore()
        rig = nil
        try await super.tearDown()
    }

    private struct StuckError: Error {}

    /// The Notes heading is a root the Outline never offers a Delete or a drag for. The old Delete body refuses it before it flushes
    /// (its precheck), the same refusal the Duplicate's S2 uses.
    private static let book =
        "# Chapter 1\n\nFirst chapter text.[^1]\n\n# Chapter 2\n\nSecond chapter text.\n\n## Notes\n\n[^1]: Note one."

    /// Runs `work` and gives up after 20 s: the test fails and stops (a bug is a red test, never a stuck run).
    private func within<T>(_ what: String, _ work: @escaping @MainActor () async -> T) async throws -> T {
        guard let value = await runWithin(20, work) else {
            XCTFail("stuck for 20 s: \(what)")
            throw StuckError()
        }
        return value
    }

    /// A rig on `book` with the real debounced re-parse behind the lifecycle host and the user's typing in the page and the content
    /// record but not yet in the rows. Returns the Notes heading's row.
    private func startRigWithTypingNotYetSaved() async throws -> Block {
        rig = try await MarkdownClickRig(markdown: Self.book, observesPage: true)
        rig.installReparseHost()
        rig.editorState.sourceReparseDebounce = .milliseconds(5)
        let notes = try XCTUnwrap(
            try rig.writerRig.rows().first { $0.isNotes && $0.blockType == .heading }, "premise: the document has a Notes heading")
        try await rig.userTypes(" zq7", after: "Second chapter text.")
        let reported = await rig.waitUntil { self.rig.editorState.content.contains("zq7") }
        XCTAssertTrue(reported, "premise: the typing reached the content record")
        XCTAssertFalse(try rig.writerRig.storedText().contains("zq7"), "premise: nothing has saved the typing yet")
        return notes
    }

    private func assertTypingReachedTheRows(_ press: String) async throws {
        let saved = await rig.waitUntil(8) { (try? self.rig.writerRig.storedText().contains("Second chapter text. zq7")) == true }
        XCTAssertTrue(saved, "typing made just before the \(press) never reached the rows (the re-parse was not re-armed)")
        let page = try await rig.pageText()
        XCTAssertTrue(page.contains("zq7"), "the typing is gone from the page")
    }

    // MARK: - Delete

    // CLAIM: Delete on the Notes heading returns nil from the click (a root the editor-first path does not take) and the old body refuses
    // it before it flushes. The click's wrapper re-arms the re-parse, so the typing made just before reaches the rows with no further
    // keystroke.
    func testADeleteThatFallsBackAndIsRefusedByTheOldBodyStillSavesTheTypingMadeJustBefore() async throws {
        let notes = try await startRigWithTypingNotYetSaved()
        let controller = rig.controller

        let outcome = try await within("the Delete click (a hold that is never released?)") {
            await controller.performSectionDelete(rootId: notes.id)
        }

        XCTAssertEqual(outcome, .refused, "the old body must refuse a Delete of the Notes")
        XCTAssertTrue(controller.efEditorKind.isEmpty, "an editor-first entry was made for a Notes root")
        try await assertTypingReachedTheRows("refused Delete")
    }

    // MARK: - Drag

    // CLAIM: a drag whose click gives the press to the old body must re-arm the re-parse as well. The click is called directly (the old
    // body is not part of what is pinned here: the old reorder body flushes the editor itself, so only the wrapper can be shown to
    // re-arm). The root is the Notes heading, for which the page is not asked at all (`reorderRequest` builds no request for a managed
    // root), so the click, having cancelled the pending re-parse in its prepare step, returns nil.
    func testADragThatFallsBackStillSavesTheTypingMadeJustBefore() async throws {
        let notes = try await startRigWithTypingNotYetSaved()
        let controller = rig.controller
        let plan = rig.editorState.sections

        let outcome = try await within("the drag click (a hold that is never released?)") {
            await controller.performMarkdownEditorFirstReorder(plan: plan, changedLevels: [:], rootId: notes.id)
        }

        XCTAssertNil(outcome, "premise: the click must give the press to the old body (outcome \(String(describing: outcome)))")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the click kept the hold")
        XCTAssertEqual(rig.editorState.pendingEditorFirstJobs, 0, "the click left its pending count up")
        try await assertTypingReachedTheRows("refused drag")
    }
}
