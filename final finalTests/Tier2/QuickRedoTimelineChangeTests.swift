//
//  QuickRedoTimelineChangeTests.swift
//  final finalTests/Tier2
//
//  Tier 2 (t-a8de5f18 "the redo fails with no notice and the Edit menu is not refreshed", t-0f9935e3 "a timeline mismatch during a close
//  returns failed instead of cancelled"): what the Rich Text quick REDO of a Duplicate Section and of a Version History restore answers
//  when the undo history was cleared between its job's reservation and its stack move (a zoom, a mode switch, a project switch or a
//  close landing in the same moment). The Delete Section quick redo's twin of these tests is U-Q33 (redo) in
//  QuickUndoRefusalAndHygieneTests, and the Markdown editor's is DR-6 in MarkdownQuickUndoTests+Refusals.
//
//  The rule, the same for all three (the quick undo's own exit, `performQuickUndo`, answers a barrier the same way):
//    - the history changed with the gate OPEN: the press is a refusal. The editor is answered `failed`, the descriptor is pushed (the
//      Edit menu stops offering the redo of an entry that is no longer on the timeline) and the existing notice is shown;
//    - the gate is CLOSED to new work (a close, quit or project switch has begun): the press is a barrier, not a refusal. The editor is
//      answered `cancelled`, the descriptor is pushed all the same, and no notice is shown (the window is going away).
//  The barrier lands once the redo's job holds its place (the `quickRedoJobReserved` step), just before the redo's stack move.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import GRDB
import Testing
@testable import final_final

extension EditorFirstRig {
    /// How many `setUndoDescriptor` scripts the controller has sent to the editor so far.
    func descriptorPushCount() -> Int {
        scripts(containing: "setUndoDescriptor").count
    }

    /// After a quick redo whose undo history was cleared mid-press: the Edit menu was told. A descriptor was pushed since `before`, and
    /// the last one names no entry (the barrier emptied both stacks), so the menu stops offering a redo that is no longer there.
    func expectDescriptorPushedAfterHistoryReset(since before: Int, _ context: String) {
        let pushed = scripts(containing: "setUndoDescriptor")
        #expect(pushed.count > before, "\(context): expected the descriptor pushed once the undo history changed, none was")
        let last = pushed.last ?? ""
        #expect(
            !last.contains("redoTopOpId") && !last.contains("undoTopOpId"),
            "\(context): expected the last descriptor to name no entry (the history was cleared), got \(last)")
    }
}

@Suite("Quick redo: the undo history changes mid-press (t-a8de5f18, t-0f9935e3, Tier 2)", .serialized, .timeLimit(.minutes(4)))
@MainActor
struct QuickRedoTimelineChangeTests: QuickUndoFixtures {

    private var droppedNotice: String { ToastFactory.undoQueueDropped().message }

    /// Cmd-Shift-Z for the entry on top of the redo stack, with the undo history cleared at the moment the redo's job is reserved (and,
    /// when `closing`, the gate closed to new work first: a close, quit or project switch has begun). Returns how many descriptors had
    /// been pushed before the press. The caller reopens the gate (`defer`).
    private func pressRedoWhoseHistoryChanges(_ rig: EditorFirstRig, closing: Bool) async throws -> Int {
        let entry = try #require(rig.unifiedUndo.redoStack.last, "precondition: the quick-undone entry waits on the redo stack")
        let pushesBefore = rig.descriptorPushCount()
        rig.controller.testOrderingSpy = { [weak rig] step in
            guard step == "quickRedoJobReserved" else { return }
            if closing { rig?.editorState.structuralGate.isClosedToNewWork = true }
            rig?.unifiedUndo.invalidateAll(reason: "a barrier mid quick redo")
        }
        let redo = rig.startPress(entry, .redo)
        #expect(await rig.awaitRuns([redo]), "the redo did not end")
        return pushesBefore
    }

    // MARK: - Duplicate Section

    /// A Duplicate Section on "Section C", quick-undone and settled: the copy's redo is on the redo stack.
    private func makeRigWithQuickUndoneDuplicate() async throws -> EditorFirstRig {
        let rig = try EditorFirstRig(markdown: Self.fourSections)
        let outcome = await rig.controller.performSectionDuplicate(rootId: try rig.heading("Section C").id)
        #expect(outcome == .performed, "precondition: the duplicate ended \(outcome)")
        _ = await rig.waitUntilSettled()
        let entry = try #require(rig.unifiedUndo.undoStack.last)
        #expect(await rig.pressAndSettle(entry, .undo), "precondition: the quick undo ran and everything settled")
        return rig
    }

    @Test("Duplicate Section, quick redo, history changed with the gate open: reply failed, the descriptor pushed, the notice shown")
    func testTimelineChangeMidQuickRedoOfDuplicateWithTheGateOpenRepliesFailedWithNotice() async throws {
        let rig = try await makeRigWithQuickUndoneDuplicate()

        let before = try await pressRedoWhoseHistoryChanges(rig, closing: false)

        #expect(rig.replyWords() == ["undo performed", "redo failed"], "got \(rig.replyWords())")
        rig.expectDescriptorPushedAfterHistoryReset(since: before, "the duplicate's quick redo")
        #expect(
            rig.toasts.current?.message == droppedNotice,
            "expected the notice \"\(droppedNotice)\" for a refused redo, got \(rig.toasts.current?.message ?? "none")")
        _ = await rig.waitUntilSettled()
    }

    @Test("Duplicate Section, quick redo, a barrier with the gate closed: reply cancelled, the descriptor pushed, no notice")
    func testBarrierMidQuickRedoOfDuplicateRepliesCancelledWithNoNotice() async throws {
        let rig = try await makeRigWithQuickUndoneDuplicate()
        defer { rig.editorState.structuralGate.isClosedToNewWork = false }

        let before = try await pressRedoWhoseHistoryChanges(rig, closing: true)

        #expect(
            rig.replyWords() == ["undo performed", "redo cancelled"],
            "expected the redo's reply .cancelled when the structural gate is closed to new work, got \(rig.replyWords())")
        rig.expectDescriptorPushedAfterHistoryReset(since: before, "the duplicate's quick redo")
        #expect(rig.toasts.current?.message != droppedNotice, "a barrier is not a refusal: no notice")
        _ = await rig.waitUntilSettled()
    }

    // MARK: - Version History restore

    /// A whole-project restore, quick-undone and settled: its redo is on the redo stack. (A section replace and a restore as duplicate
    /// share `performQuickRedoOfRestore`, so the exit under test is the same one.)
    private func makeRigWithQuickUndoneRestore() async throws -> EditorFirstRig {
        let (rig, version) = try makeRigWithEditedBody()
        #expect(await rig.performRestore("project", from: version) == .performed, "precondition: the restore ran")
        _ = await rig.waitUntilSettled()
        try await restorePress(rig, .undo)
        return rig
    }

    @Test("Version History restore, quick redo, history changed with the gate open: reply failed, the descriptor pushed, the notice shown")
    func testTimelineChangeMidQuickRedoOfRestoreWithTheGateOpenRepliesFailedWithNotice() async throws {
        let rig = try await makeRigWithQuickUndoneRestore()

        let before = try await pressRedoWhoseHistoryChanges(rig, closing: false)

        #expect(rig.replyWords() == ["undo performed", "redo failed"], "got \(rig.replyWords())")
        rig.expectDescriptorPushedAfterHistoryReset(since: before, "the restore's quick redo")
        #expect(
            rig.toasts.current?.message == droppedNotice,
            "expected the notice \"\(droppedNotice)\" for a refused redo, got \(rig.toasts.current?.message ?? "none")")
        _ = await rig.waitUntilSettled()
    }

    @Test("Version History restore, quick redo, a barrier with the gate closed: reply cancelled, the descriptor pushed, no notice")
    func testBarrierMidQuickRedoOfRestoreRepliesCancelledWithNoNotice() async throws {
        let rig = try await makeRigWithQuickUndoneRestore()
        defer { rig.editorState.structuralGate.isClosedToNewWork = false }

        let before = try await pressRedoWhoseHistoryChanges(rig, closing: true)

        #expect(
            rig.replyWords() == ["undo performed", "redo cancelled"],
            "expected the redo's reply .cancelled when the structural gate is closed to new work, got \(rig.replyWords())")
        rig.expectDescriptorPushedAfterHistoryReset(since: before, "the restore's quick redo")
        #expect(rig.toasts.current?.message != droppedNotice, "a barrier is not a refusal: no notice")
        _ = await rig.waitUntilSettled()
    }
}
