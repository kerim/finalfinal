//
//  MarkdownClickGenerationReadTests.swift
//  final finalTests
//
//  t-5a8fa7d6: the Markdown editor-first Delete Section, Duplicate Section and sidebar drag clicks read the undo timeline's generation
//  (`UnifiedUndoService.generation`, their "epoch") right after `beginStructuralHold()`, as the Rich Text clicks do and the Markdown restore
//  click does (MarkdownEditorFirstRestoreTests+Review.swift, U19). They used to read it only AFTER the hold wait, the prepare step and the
//  page call, so a barrier (`invalidateAll`: an Outline status or tag edit, an annotation toggle, a hierarchy fix) that landed while the
//  click was still working was older than the epoch the entry was recorded against: the entry went on the timeline although the barrier had
//  cleared the page's checkpoint, and its Cmd-Z answered "could not be carried out".
//
//  THE TRIGGER is the restore test's: `testBeforeMarkdownPagePrepare`, which runs inside the click's own prepare step (after the hold is
//  up and the epoch is read, before the page call), fires ONE barrier. That is a moment a person can reach: the click awaits the page there
//  (the main actor is free), so a click on an Outline card's status or tags lands in it. Real page, real rows, real writer
//  (`MarkdownClickRig`). Needs `cd web && pnpm build` first. NOT RUN by the coder: the driver builds and runs every Swift test.
//
//  Break patch (the old code; the same for each command): move the epoch read back to just before the reply turn, that is
//  `let epoch = unifiedUndoService.generation` right in front of `markdownDeleteReplyTurn` (Delete, StructuralUndoController+
//  MarkdownEditorFirst.swift), `markdownDuplicateReplyTurn` (Duplicate, +MarkdownEditorFirstDuplicate.swift) or `markdownReorderReplyTurn`
//  (the drag, +MarkdownEditorFirstReorder.swift), and delete the read after `beginStructuralHold()`.
//
//   G1  testABarrierThatLandsDuringTheDeleteClickIsNotRecorded
//       FAILS: "the Delete click returned performed" (the barrier is older than the epoch, so the entry is recorded)
//   G2  testABarrierThatLandsDuringTheDuplicateClickIsNotRecorded
//       FAILS: "the Duplicate click returned performed"
//   G3  testABarrierThatLandsDuringTheDragClickIsNotRecorded
//       FAILS: "the drag click returned performed"
//
//  WHAT THE CODE DOES WHEN THE BARRIER IS NOTICED (read from the click's step 7, asserted below): the command itself still happened and is
//  saved (the page shows it at once, the queued job runs and the rows follow, as in U19 for the restore); the click returns
//  `.failedAfterCommit`; NO entry for the operation is on the undo or redo stack; the Swift-side state of the operation is cleaned.
//

import Foundation
import XCTest
@testable import final_final

@MainActor
final class MarkdownClickGenerationReadTests: XCTestCase {

    private var rig: MarkdownClickRig!

    private struct Stuck: Error {}

    override func setUp() async throws {
        try await super.setUp()
        executionTimeAllowance = 120   // honoured when the run enables test timeouts; the bounded waits below do not depend on it
    }

    override func tearDown() async throws {
        rig?.controller.testBeforeMarkdownPagePrepare = nil
        rig?.restore()
        rig = nil
        try await super.tearDown()
    }

    private static let book = "# Chapter 1\n\nFirst chapter text.\n\n# Chapter 2\n\nSecond chapter text.\n\n# Chapter 3\n\nThird chapter text."
    private static let book3 = "# Alpha\n\nAlpha body.\n\n# Bravo\n\nBravo body.\n\n# Charlie\n\nCharlie body."

    // MARK: - Helpers

    /// Runs `work` and gives up after `seconds`: a bug is a red "stuck" test, never a stuck run.
    private func bounded<T>(_ what: String, seconds: Double = 20, _ work: @escaping @MainActor () async -> T) async throws -> T {
        guard let value = await runWithin(seconds, work) else {
            XCTFail("stuck for \(Int(seconds)) s: \(what)")
            throw Stuck()
        }
        return value
    }

    /// Arms ONE barrier that lands inside the click's own prepare step: after the hold is up and the click's epoch is read, before the
    /// page call. It is what an Outline status or tag edit or an annotation toggle does to the timeline (`invalidateAll`).
    private func armBarrierDuringTheClick() {
        let unifiedUndo = rig.unifiedUndo
        let controller = rig.controller
        controller.testBeforeMarkdownPagePrepare = {
            controller.testBeforeMarkdownPagePrepare = nil   // one-shot
            unifiedUndo.invalidateAll(reason: "test: a barrier lands during the Markdown click")
        }
    }

    /// Everything the click started has finished: its job, the writer's hold and the writer's last write. The entry was forgotten, so the
    /// registry no longer tracks the job: the pending count and the hold are what say it is over (a state wait, bounded, not a pause).
    private func settleTheCommand() async throws {
        try await bounded("settling what the command started (a job or a hold that never ends?)", seconds: 25) {
            await self.rig.settleEverything()
            _ = await self.rig.waitUntil(10) {
                self.rig.editorState.pendingEditorFirstJobs == 0 && !self.rig.markdownWriter.isHeldForStructuralWork
            }
        }
    }

    /// What a click that noticed the barrier leaves behind: no entry on the timeline and nothing kept for the operation.
    private func assertNotRecorded(
        _ outcome: StructuralUndoController.StructuralOpOutcome, generationBefore: Int, command: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertGreaterThan(
            rig.unifiedUndo.generation, generationBefore, "premise: the barrier ran during the \(command) click", file: file, line: line)
        XCTAssertEqual(
            outcome, .failedAfterCommit,
            "the \(command) click returned \(outcome): the barrier landed during the click, but the entry was recorded against the new generation",
            file: file, line: line)
        XCTAssertTrue(
            rig.unifiedUndo.undoStack.isEmpty && rig.unifiedUndo.redoStack.isEmpty, "an entry for the \(command) is on the timeline",
            file: file, line: line)
        XCTAssertTrue(rig.controller.efRecordedGeneration.isEmpty, "the \(command) entry's recorded generation was kept", file: file, line: line)
        XCTAssertTrue(rig.controller.efEditorKind.isEmpty, "the \(command) entry's editor kind was kept", file: file, line: line)
        XCTAssertTrue(rig.controller.efHolders.isEmpty, "the \(command) entry's payload holder was kept", file: file, line: line)
    }

    // MARK: - G1: Delete

    // CLAIM: a barrier that lands while the Markdown Delete click is working (here inside its prepare step) is noticed when the entry is
    // recorded: the click returns `.failedAfterCommit`, nothing is on the undo stack, and the delete itself stands on the page and in the
    // rows. With the epoch read after the page call the barrier was older than the epoch: the click returned `.performed` and an entry
    // whose checkpoint the barrier had cleared sat on the stack.
    func testABarrierThatLandsDuringTheDeleteClickIsNotRecorded() async throws {
        rig = try await MarkdownClickRig(markdown: Self.book, observesPage: true)
        let chapter3 = try rig.section("Chapter 3")
        let generationBefore = rig.unifiedUndo.generation
        armBarrierDuringTheClick()

        let outcome = try await bounded("the Delete click (a hold that is never released?)") {
            await self.rig.controller.performSectionDelete(rootId: chapter3.id)
        }

        assertNotRecorded(outcome, generationBefore: generationBefore, command: "Delete")
        let pageAtOnce = try await rig.pageText()
        XCTAssertFalse(pageAtOnce.contains("Chapter 3"), "the page still shows the deleted chapter")
        try await settleTheCommand()
        XCTAssertFalse(try rig.writerRig.storedText().contains("Chapter 3"), "the delete did not reach the rows")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the writer is still held after the click")
    }

    // MARK: - G2: Duplicate

    // CLAIM: the same for the Markdown Duplicate click: the copy is on the page and in the rows, the click returns `.failedAfterCommit`, and
    // no entry is on the timeline.
    func testABarrierThatLandsDuringTheDuplicateClickIsNotRecorded() async throws {
        rig = try await MarkdownClickRig(markdown: Self.book, observesPage: true)
        let chapter3 = try rig.section("Chapter 3")
        let generationBefore = rig.unifiedUndo.generation
        armBarrierDuringTheClick()

        let outcome = try await bounded("the Duplicate click (a hold that is never released?)") {
            await self.rig.controller.performSectionDuplicate(rootId: chapter3.id)
        }

        assertNotRecorded(outcome, generationBefore: generationBefore, command: "Duplicate")
        let pageAtOnce = try await rig.pageText()
        XCTAssertTrue(pageAtOnce.contains("Chapter 3 copy"), "the page does not show the copy")
        try await settleTheCommand()
        XCTAssertTrue(try rig.writerRig.storedText().contains("Chapter 3 copy"), "the copy did not reach the rows")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the writer is still held after the click")
    }

    // MARK: - G3: the sidebar drag

    // CLAIM: the same for the Markdown drag click (a reorder): the page and the rows are in the dragged order, the click returns
    // `.failedAfterCommit` (through the editor-first road), and no entry is on the timeline.
    func testABarrierThatLandsDuringTheDragClickIsNotRecorded() async throws {
        rig = try await MarkdownClickRig(markdown: Self.book3, observesPage: true)
        rig.installReparseHost()
        let cards = rig.editorState.sections
        let moved = try XCTUnwrap(cards.first { $0.title == "Alpha" }, "no card titled Alpha: \(cards.map(\.title))")
        let target = try XCTUnwrap(cards.first { $0.title == "Bravo" }, "no card titled Bravo: \(cards.map(\.title))")
        let request = SectionReorderRequest(
            sectionId: moved.id, targetSectionId: target.id, newLevel: moved.headerLevel, newParentId: target.parentId)
        var plan = cards
        if case .plan(let planned) = SectionReorderPlanner.plan(request: request, in: cards, syncService: rig.sectionSync) { plan = planned }
        let generationBefore = rig.unifiedUndo.generation
        armBarrierDuringTheClick()

        let drag = try await bounded("the drag click (a hold that is never released?)") { [plan] in
            await self.rig.controller.performSectionReorderDetailed(sections: plan, request: request)
        }

        XCTAssertTrue(drag.editorFirst, "the drag took the old body")
        assertNotRecorded(drag.outcome, generationBefore: generationBefore, command: "drag")
        let wantedLines = ["# Bravo", "Bravo body.", "# Alpha", "Alpha body.", "# Charlie", "Charlie body."]
        func contentLines(_ text: String) -> [String] {
            text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        let pageAtOnce = try await rig.pageText()
        XCTAssertEqual(contentLines(MarkdownLeaderMap.recordText(fromRaw: pageAtOnce)), wantedLines, "the page is not in the dragged order")
        try await settleTheCommand()
        XCTAssertEqual(contentLines(try rig.writerRig.storedText()), wantedLines, "the dragged order did not reach the rows")
        XCTAssertFalse(rig.markdownWriter.isHeldForStructuralWork, "the writer is still held after the click")
    }
}
