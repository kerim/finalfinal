//
//  ZoomedUndoAcrossZoomTests.swift
//  final finalTests
//
//  Tier 2: undo across a zoom (docs/architecture/unified-undo.md, "Undo across a zoom"). An extension of ZoomedDragThreeLevelTests, split out
//  to keep that struct under SwiftLint's type_body_length limit; it uses that suite's book, rig and helpers.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import Testing
@testable import final_final

extension ZoomedDragThreeLevelTests {

    // MARK: - Undo across a zoom (docs/architecture/unified-undo.md, "Undo across a zoom")

    // The hand test: zoomed into Chapter Two, Section 2.3 dropped above Section 2.1, then Cmd-Z. The chapter must STAY zoomed (it used to
    // zoom the user out and show the whole book at the top), Section 2.3 must be back as the chapter's LAST sub-section in the rows, the
    // zoom state must name the rows the restore wrote (their ids are new), and the zoomed editor must hold Chapter Two alone, as seeded.
    // Fails on the code before the change at the first check: the press zoomed out (`zoomedSectionId == nil`).
    @Test("zoomedDragUndoKeepsTheChapterZoomedOnThreeLevelBook")
    func zoomedDragUndoKeepsTheChapterZoomedOnThreeLevelBook() async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterTwo = try card(reorder, "Chapter Two")
        await rig.editorState.zoomToSection(chapterTwo.id)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")
        let request = try dropRequest(reorder, moving: "Section 2.3", at: .insertBefore(index: 1, level: 2))
        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        try #require(result.outcome == .performed, "set-up: the zoomed drag must succeed: \(result)")
        let entry = try #require(rig.unifiedUndo.undoStack.last, "set-up: the drag is on the undo stack")

        await rig.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)

        let saved = try reorder.databaseHeadingTitles()
        #expect(saved == Self.originalTitles, "the undo must bring the book back as seeded: \(saved)")
        let rows = try rig.db.fetchBlocks(projectId: rig.pid)
        let newChapterTwo = try #require(rows.first { $0.blockType == .heading && $0.textContent == "Chapter Two" }, "no Chapter Two row")
        #expect(rig.editorState.zoomedSectionId == newChapterTwo.id, "the editor must stay zoomed into Chapter Two, on the row the restore wrote")
        let subtree = Set(["Chapter Two", "Section 2.1", "Subsection 2.1.1", "Subsection 2.1.2", "Section 2.2", "Subsection 2.2.1",
                           "Subsection 2.2.2", "Section 2.3"])
        let expectedIds = Set(rig.editorState.sections.filter { subtree.contains($0.title) }.map(\.id))
        #expect(expectedIds.count == subtree.count, "set-up: the sidebar must list the whole subtree: \(rig.editorState.sections.map(\.title))")
        #expect(rig.editorState.zoomedSectionIds == expectedIds, "the zoomed ids must be exactly Chapter Two's subtree, by the new ids")
        let shown = zoomedHeadings(reorder)
        #expect(
            shown == ["Chapter Two", "Section 2.1", "Subsection 2.1.1", "Subsection 2.1.2", "Section 2.2", "Subsection 2.2.1",
                      "Subsection 2.2.2", "Section 2.3"],
            "the zoomed editor must hold Chapter Two alone, Section 2.3 last again: \(shown)")
        try expectRange(reorder, startTitle: "Chapter Two", endTitle: "Chapter Three", step: "after the undo")
        #expect(rig.unifiedUndo.redoStack.last?.id == entry.id, "the entry is on the redo stack")
    }

    // The same drag, then Exit Zoom, then Cmd-Z: the book must come back as seeded. The zoom out goes through the carry
    // (`UnifiedUndoService.carryAcrossZoomOut`, which keeps the entry; the page re-anchors it in its swap, so the unit rig has nothing to do
    // but note it on the controller as `ContentView.settleZoomOutCarry` does). The entry's saved editor states are ZOOMED ones, so the
    // press must not use them; the rows come back from the snapshot, and the entry is re-anchored to the live document afterwards.
    // Fails on the code before the change at the first check: the zoom out wiped the timeline (there is no entry to undo).
    @Test("undoOfAZoomedDragAfterTheZoomOutPutsTheBookBack")
    func undoOfAZoomedDragAfterTheZoomOutPutsTheBookBack() async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterTwo = try card(reorder, "Chapter Two")
        await rig.editorState.zoomToSection(chapterTwo.id)
        let request = try dropRequest(reorder, moving: "Section 2.3", at: .insertBefore(index: 1, level: 2))
        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        try #require(result.outcome == .performed, "set-up: the zoomed drag must succeed: \(result)")
        let entry = try #require(rig.unifiedUndo.undoStack.last, "set-up: the drag is on the undo stack")

        // Exit Zoom: the carry keeps the entry; today's zoom out puts the whole book in; the settle notes the entry on the controller.
        let carried = try #require(
            rig.unifiedUndo.carryAcrossZoomOut(reason: "test zoom out", zoomedSectionId: rig.editorState.zoomedSectionId),
            "set-up: the editor is zoomed, so the carry runs")
        let carriedId = try #require(carried.undo, "set-up: the carry must keep the entry")
        try #require(carriedId == entry.id, "set-up: the kept entry is the drag's")
        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        rig.controller.noteCarriedAcrossZoom([carriedId])   // what `ContentView.settleZoomOutCarry` does with the id the page carried
        try #require(rig.unifiedUndo.undoStack.last?.id == entry.id, "the entry must survive the zoom out")
        var scripts: [String] = []
        let previous = rig.controller.testEvalBoolOverride
        rig.controller.testEvalBoolOverride = { js in
            scripts.append(js)
            return previous?(js) ?? true
        }

        // The page, for a carried entry, answers `noCheckpoint` (its saved states are zoomed ones, `zoomCarried`): Swift then puts the snapshot's
        // document in with the whole replace. That is the Rich Text slow route, whose database write is a QUEUED job that applies after the
        // press has replied, so the press is waited for AND settled before the rows are read (as every slow-undo test does).
        rig.swapAnswerNoCheckpoint = true
        let undone = await rig.pressAndSettle(entry, .undo)
        #expect(undone, "the undo press or its job did not finish")
        #expect(!rig.scripts(containing: "replaceRangeEditorFirst").isEmpty, "the whole replace from the snapshot did not run")
        #expect(rig.scripts(containing: "performStructuralSwap").isEmpty, "a carried entry's zoomed saved state was swapped into the whole book")

        let saved = try reorder.databaseHeadingTitles()
        #expect(saved == Self.originalTitles, "the undo after the zoom out must bring the whole book back as seeded: \(saved)")
        #expect(rig.editorState.zoomedSectionId == nil, "the editor is not zoomed: nothing may zoom it in")
        #expect(rig.unifiedUndo.redoStack.last?.id == entry.id, "the entry is on the redo stack")
        #expect(
            scripts.contains { $0.contains("beginStructuralOp('\(entry.id.uuidString)')") && $0.contains("finalizeStructuralOpPostOpDoc") },
            "the carried entry must be re-anchored to the document now on screen after its undo: \(scripts)")

        rig.swapAnswerNoCheckpoint = true   // no redo checkpoint either: the whole replace from the redo snapshot
        let redoneOk = await rig.pressAndSettle(entry, .redo)
        #expect(redoneOk, "the redo press or its job did not finish")
        let redone = try reorder.databaseHeadingTitles()
        #expect(redone == Self.titles(moving: "Section 2.3", after: "Chapter Two"), "the redo brings the drag back: \(redone)")
        #expect(rig.unifiedUndo.undoStack.last?.id == entry.id, "the entry is back on the undo stack")
    }

    // An Exit Zoom clicked while a zoomed Cmd-Z is under way: the click is HELD (never run beside the press), it runs after the press, and
    // the editor ends unzoomed with the book as the undo restored it. The click goes through the decision `performUserZoomOut` makes
    // (`holdUserZoomOutIfNeeded`, which hands the closure to `holdZoomUntilTransitionEnds`), at two moments of the press: in the early
    // window (the snapshot is resolved, `contentState` is still `.idle`; the old check saw nothing there) and while `.structuralUndo` is set
    // (the page swap). Fails on the code before the change: the early click is not held (`zoomedUndoPressRunning` does not exist, compile
    // failure) and a click during `.structuralUndo` was disabled in the UI and ran beside the sequence when sent.
    @MainActor
    private final class ExitZoomProbe {
        var held = false
        var ranDuringPress = false
        var ran = false
        var pressEnded = false
        var zoomedOut = false
    }

    private func exitZoomHeldDuringAZoomedUndo(at moment: String) async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterTwo = try card(reorder, "Chapter Two")
        await rig.editorState.zoomToSection(chapterTwo.id)
        let request = try dropRequest(reorder, moving: "Section 2.3", at: .insertBefore(index: 1, level: 2))
        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        try #require(result.outcome == .performed, "set-up: the zoomed drag must succeed: \(result)")
        let entry = try #require(rig.unifiedUndo.undoStack.last, "set-up: the drag is on the undo stack")
        let editorState = rig.editorState
        let probe = ExitZoomProbe()

        /// What the Exit Zoom button does once `performUserZoomOut` has decided to run: the zoom out itself, after the press.
        @MainActor func clickExitZoom() {
            probe.held = editorState.holdUserZoomOutIfNeeded {
                probe.ran = true
                probe.ranDuringPress = !probe.pressEnded
                Task { @MainActor in
                    await editorState.zoomOut()
                    probe.zoomedOut = true
                }
            }
        }
        switch moment {
        case "early":
            rig.controller.testAfterUndoSnapshotResolved = {
                #expect(editorState.contentState == .idle, "set-up: the early window has contentState .idle")
                clickExitZoom()
            }
        default:
            let previous = rig.controller.testEvalBoolOverride
            var clicked = false
            rig.controller.testEvalBoolOverride = { js in
                if js.contains("performStructuralSwap"), !clicked {
                    clicked = true
                    clickExitZoom()
                }
                return previous?(js) ?? true
            }
        }

        await rig.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)
        probe.pressEnded = true

        #expect(probe.held, "the Exit Zoom click during the press must be held, not run")
        #expect(!probe.ranDuringPress, "the held click ran before the press had ended")
        let finished = await gateWaitUntil({ probe.zoomedOut }, iterations: 400)
        #expect(finished && probe.ran, "the held Exit Zoom never ran after the press")
        #expect(editorState.zoomedSectionId == nil, "the editor must end unzoomed")
        let saved = try reorder.databaseHeadingTitles()
        #expect(saved == Self.originalTitles, "the book must be as the undo restored it: \(saved)")
        #expect(rig.unifiedUndo.redoStack.last?.id == entry.id, "the undone entry is on the redo stack")
    }

    @Test("zoomOutPressedDuringAZoomedUndoIsHeldInTheEarlyWindowAndRunsAfter")
    func zoomOutPressedDuringAZoomedUndoIsHeldInTheEarlyWindowAndRunsAfter() async throws {
        try await exitZoomHeldDuringAZoomedUndo(at: "early")
    }

    @Test("zoomOutPressedWhileAZoomedUndoSwapsIsHeldAndRunsAfter")
    func zoomOutPressedWhileAZoomedUndoSwapsIsHeldAndRunsAfter() async throws {
        try await exitZoomHeldDuringAZoomedUndo(at: "swap")
    }

    // A carried entry becomes a normal one again: zoomed drag, Exit Zoom, undo, redo, undo, redo. The first undo and redo take the two roads
    // that swap no saved state (the page answers `noCheckpoint`) and re-anchor the entry (`beginStructuralOp` + `finalize...` after the undo,
    // `finalize...` after the redo); after that redo the entry leaves `zoomCarriedOpIds`, so the second undo and redo take the ordinary swap
    // (the page answers normally) and are NOT re-anchored again, which would overwrite the redo checkpoint the second undo captured.
    // Fails on the code before the change: the id stays in `zoomCarriedOpIds` for good and every later press is re-anchored.
    @Test("carriedEntryTakesTheOrdinarySwapAfterTheFirstUndoAndRedo")
    func carriedEntryTakesTheOrdinarySwapAfterTheFirstUndoAndRedo() async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterTwo = try card(reorder, "Chapter Two")
        await rig.editorState.zoomToSection(chapterTwo.id)
        let request = try dropRequest(reorder, moving: "Section 2.3", at: .insertBefore(index: 1, level: 2))
        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        try #require(result.outcome == .performed, "set-up: the zoomed drag must succeed: \(result)")
        let entry = try #require(rig.unifiedUndo.undoStack.last, "set-up: the drag is on the undo stack")
        let carried = try #require(
            rig.unifiedUndo.carryAcrossZoomOut(reason: "test zoom out", zoomedSectionId: rig.editorState.zoomedSectionId),
            "set-up: the editor is zoomed, so the carry runs")
        let carriedId = try #require(carried.undo, "set-up: the carry must keep the entry")
        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        rig.controller.noteCarriedAcrossZoom([carriedId])
        let id = entry.id.uuidString
        let moved = Self.titles(moving: "Section 2.3", after: "Chapter Two")
        // The drag's own forward sequence called `beginStructuralOp` and `finalizeStructuralOpPostOpDoc` for this same id (it opened the
        // entry and captured its post-op copy), and the rig's log keeps them. The re-anchors are counted from here, as deltas.
        let beginsAtTheDrag = rig.scripts(containing: "beginStructuralOp('\(id)')").count
        let finalizesAtTheDrag = rig.scripts(containing: "finalizeStructuralOpPostOpDoc('\(id)')").count
        try #require(beginsAtTheDrag == 1 && finalizesAtTheDrag == 1, "set-up: the drag opened and finalized the entry once each")

        // 1. Undo: the page has no saved state for a carried entry.
        rig.swapAnswerNoCheckpoint = true
        #expect(await rig.pressAndSettle(entry, .undo))
        #expect(try reorder.databaseHeadingTitles() == Self.originalTitles, "the first undo must bring the book back")
        #expect(rig.controller.zoomCarriedOpIds.contains(entry.id), "still carried: its redo has not been re-anchored yet")
        // 2. Redo: no redo checkpoint either. After it the entry is a normal one again.
        rig.swapAnswerNoCheckpoint = true
        #expect(await rig.pressAndSettle(entry, .redo))
        #expect(try reorder.databaseHeadingTitles() == moved, "the first redo must bring the drag back")
        #expect(rig.controller.zoomCarriedOpIds.isEmpty, "the entry is a normal one again after the redo that followed an undo")
        let beginsAfterTheFirstPair = rig.scripts(containing: "beginStructuralOp('\(id)')").count
        let finalizesAfterTheFirstPair = rig.scripts(containing: "finalizeStructuralOpPostOpDoc('\(id)')").count
        #expect(beginsAfterTheFirstPair - beginsAtTheDrag == 1, "the first undo re-anchored the entry once (begin + finalize), the redo not at all")
        #expect(finalizesAfterTheFirstPair - finalizesAtTheDrag == 2, "the first undo and the first redo each finalized once")

        // 3. and 4. Undo and redo again: the page answers normally (it holds a saved state), and nothing re-anchors the entry.
        #expect(await rig.pressAndSettle(entry, .undo))
        #expect(try reorder.databaseHeadingTitles() == Self.originalTitles, "the second undo must bring the book back")
        #expect(await rig.pressAndSettle(entry, .redo))
        #expect(try reorder.databaseHeadingTitles() == moved, "the second redo must bring the drag back")
        #expect(
            rig.scripts(containing: "beginStructuralOp('\(id)')").count == beginsAfterTheFirstPair,
            "the second undo must not re-anchor the entry again (it would overwrite the redo checkpoint)")
        #expect(
            rig.scripts(containing: "finalizeStructuralOpPostOpDoc('\(id)')").count == finalizesAfterTheFirstPair,
            "the second redo must not re-anchor the entry again")
        #expect(rig.unifiedUndo.undoStack.last?.id == entry.id, "the entry is back on the undo stack")
    }
}
