//
//  StructuralUndoControllerReorderTests.swift
//  final finalTests
//
//  Split out of StructuralUndoControllerTests.swift to keep that file's struct body under
//  SwiftLint's type_body_length limit -- see the header comment there for the full Tier 1 /
//  Phase 3 unified-undo background. This file covers Phase 7's sidebar drag-reorder tests
//  (undo/redo/chronological-order interplay) plus the MF-1 zoomed-reorder regressions, using
//  the shared `makeReorderFixture()` / `swapSections()` helpers defined in
//  StructuralUndoControllerTests.swift. The must-fix 3/4/5 restore-replace, annotation-sync,
//  and cancelPendingInsertions tests that used to live in this file moved to
//  StructuralUndoControllerSourceModeAndAnnotationSyncTests.swift.
//

import Testing
import Foundation
import GRDB
@testable import final_final

extension StructuralUndoControllerTests {

    @Test("performSectionReorder undo reverts the section order to pre-reorder")
    func performSectionReorderUndoRevertsOrder() async throws {
        let fixture = try makeReorderFixture()
        let swapped = try swapSections(fixture.editorState.sections, "Methodology", "Results and Discussion")

        let outcome = await fixture.controller.performSectionReorder(sections: swapped)
        #expect(outcome == .performed)
        let entry = try #require(fixture.unifiedUndoService.undoStack.last)

        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)
        #expect(fixture.unifiedUndoService.redoStack.last?.id == entry.id, "a successful undo moves the entry to the redo stack")
        #expect(fixture.unifiedUndoService.undoStack.isEmpty)

        let afterUndoTitles = try fixture.db.fetchOutlineBlocks(projectId: fixture.pid).map(\.outlineTitle)
        let methodologyIdx = try #require(afterUndoTitles.firstIndex(of: "Methodology"))
        let resultsIdx = try #require(afterUndoTitles.firstIndex(of: "Results and Discussion"))
        #expect(methodologyIdx < resultsIdx, "undo must restore Methodology before Results and Discussion (pre-reorder order)")
    }

    @Test("Combined scenario: restore then reorder then undo twice undoes both, in correct chronological order (plan §7's motivating gap)")
    func restoreThenReorderThenUndoTwiceInChronologicalOrder() async throws {
        let fixture = try makeReorderFixture()
        let snapshotService = SnapshotService(database: fixture.db, projectId: fixture.pid)
        let pristineSnapshot = try snapshotService.createManualSnapshot(name: "Pristine")

        // Mutate the live document (simulating an edit made after the snapshot) so the
        // upcoming restore is actually detectable -- mirrors makeFixture()'s reasoning for the
        // other restore tests. performStructuralOp's step 2 (modeAwareFlush) reparses
        // editorState.content into the DB in WYSIWYG mode (the fixture default) BEFORE the
        // restore's own DB read, so setting editorState.content here (rather than poking the
        // Block table directly) is what actually lands this as "the current DB state" at the
        // moment the restore runs -- see performSectionDeleteRefusesBibliography's matching
        // comment for the same mechanism.
        let mutatedContent = TestFixtureFactory.richTestContent.replacingOccurrences(
            of: "This study employs a mixed-methods approach",
            with: "MUTATED body -- if this text survives the restore, the restore is broken"
        )
        fixture.editorState.content = mutatedContent

        // 1. Restore -- reverts the mutation, records a .restoreProject entry.
        let restoreOk = await fixture.controller.performRestoreProject(
            snapshotId: pristineSnapshot.id, requestingProjectId: fixture.pid
        )
        #expect(restoreOk == .performed)
        let restoreEntry = try #require(fixture.unifiedUndoService.undoStack.last)
        #expect(restoreEntry.kind == .restoreProject)

        let afterRestoreBlocks = try fixture.db.fetchBlocks(projectId: fixture.pid)
        #expect(!afterRestoreBlocks.contains { $0.markdownFragment.contains("MUTATED body") })
        #expect(afterRestoreBlocks.contains { $0.markdownFragment.contains("This study employs a mixed-methods approach") })

        // 2. Reorder -- the natural follow-up to a restore landing a section in the wrong
        // place (the exact combined workflow this phase exists to support). Restoring a whole
        // project mints fresh block ids (SnapshotService.restoreEntireProject deletes/reinserts
        // everything), so the sections to swap must be re-read AFTER the restore, not reused
        // from before it.
        let postRestoreSections = fixture.editorState.sections
        let swapped = try swapSections(postRestoreSections, "Methodology", "Results and Discussion")
        let reorderOk = await fixture.controller.performSectionReorder(sections: swapped)
        #expect(reorderOk == .performed)
        let reorderEntry = try #require(fixture.unifiedUndoService.undoStack.last)
        #expect(reorderEntry.kind == .sectionReorder)
        #expect(fixture.unifiedUndoService.undoStack.map(\.id) == [restoreEntry.id, reorderEntry.id],
                "both ops must be on the undo stack, oldest first")

        // 3. Undo #1 -- must undo the REORDER (last-in, first-out), not the restore.
        await fixture.controller.handleStructuralRequest(opId: reorderEntry.id.uuidString, direction: .undo)
        #expect(fixture.unifiedUndoService.undoStack.map(\.id) == [restoreEntry.id],
                "after one undo, only the restore entry remains on the undo stack")
        #expect(fixture.unifiedUndoService.redoStack.map(\.id) == [reorderEntry.id])

        let afterFirstUndoTitles = try fixture.db.fetchOutlineBlocks(projectId: fixture.pid).map(\.outlineTitle)
        let methodologyIdx = try #require(afterFirstUndoTitles.firstIndex(of: "Methodology"))
        let resultsIdx = try #require(afterFirstUndoTitles.firstIndex(of: "Results and Discussion"))
        #expect(methodologyIdx < resultsIdx, "undoing the reorder must restore the post-restore (pre-reorder) order")

        // 4. Undo #2 -- must undo the RESTORE, bringing the mutated text back.
        await fixture.controller.handleStructuralRequest(opId: restoreEntry.id.uuidString, direction: .undo)
        #expect(fixture.unifiedUndoService.undoStack.isEmpty, "both entries now undone")
        #expect(fixture.unifiedUndoService.redoStack.map(\.id) == [reorderEntry.id, restoreEntry.id],
                "redo stack holds both entries, most-recently-undone (the restore) on top")

        let afterSecondUndoBlocks = try fixture.db.fetchBlocks(projectId: fixture.pid)
        #expect(afterSecondUndoBlocks.contains { $0.markdownFragment.contains("MUTATED body") },
                "undoing the restore must bring back the pre-restore mutation")
    }

    @Test(
        """
        MF-1 (review round): performSectionReorder succeeds while zoomed instead of refusing (zoomed reorder is \
        a deliberately shipped feature, git history 12cef025 -- not an accident)
        """
    )
    func performSectionReorderSucceedsWhileZoomed() async throws {
        let fixture = try makeReorderFixture()
        let before = fixture.editorState.sections
        let methodologySection = try #require(before.first { $0.title == "Methodology" })
        fixture.editorState.zoomedSectionId = methodologySection.id
        fixture.editorState.zoomedSectionIds = [methodologySection.id]

        let swapped = try swapSections(before, "Methodology", "Results and Discussion")

        let outcome = await fixture.controller.performSectionReorder(sections: swapped)
        #expect(outcome == .performed, "a reorder while zoomed must succeed under .allowWhileZoomed, not refuse under .refuseIfZoomed")

        let entry = try #require(fixture.unifiedUndoService.undoStack.last)
        #expect(entry.kind == .sectionReorder)

        let afterTitles = try fixture.db.fetchOutlineBlocks(projectId: fixture.pid).map(\.outlineTitle)
        let methodologyIdx = try #require(afterTitles.firstIndex(of: "Methodology"))
        let resultsIdx = try #require(afterTitles.firstIndex(of: "Results and Discussion"))
        #expect(resultsIdx < methodologyIdx, "Results and Discussion must now sort before Methodology, even though the reorder ran while zoomed")
    }

    // Undo across a zoom (docs/architecture/unified-undo.md, "Undo across a zoom"). This test used to be
    // `undoingReorderRecordedWhileZoomedZoomsOut` (MF-1, Phase 7 review round): Cmd-Z zoomed the user out because the whole-project restore
    // mints new ids and would strand `zoomedSectionId`. The press now keeps the chapter zoomed: it finds the zoomed heading again by level
    // and text in the restored rows, points the zoom state at it, rebuilds the zoomed chapter from the restored rows and pushes that.
    // The old expectation is CHANGED, not weakened: the invariant it protected (the zoom state names rows that exist after a restore) is
    // asserted below, now as "stays zoomed on the NEW row".

    /// Zooms the fixture into "Methodology", drags it below "Results and Discussion" (a drag made while zoomed), and returns the entry.
    private func zoomedDrag(_ fixture: ReorderFixture) async throws -> StructuralEntry {
        let before = fixture.editorState.sections
        let methodologySection = try #require(before.first { $0.title == "Methodology" })
        fixture.editorState.zoomedSectionId = methodologySection.id
        fixture.editorState.zoomedSectionIds = [methodologySection.id]
        let swapped = try swapSections(before, "Methodology", "Results and Discussion")
        let outcome = await fixture.controller.performSectionReorder(sections: swapped)
        #expect(outcome == .performed)
        #expect(
            fixture.editorState.zoomedSectionId != nil,
            "fixture precondition: .allowWhileZoomed does not zoom out on its own, unlike .autoZoomOut"
        )
        return try #require(fixture.unifiedUndoService.undoStack.last)
    }

    /// The assertions every zoomed press shares: still zoomed, on the Methodology heading row that exists NOW, the range starting at that
    /// row, the editor holding that chapter alone.
    private func expectStillZoomedOnMethodology(_ fixture: ReorderFixture, step: String) throws {
        let rows = try fixture.db.fetchBlocks(projectId: fixture.pid)
        let heading = try #require(
            rows.first { $0.blockType == .heading && $0.textContent == "Methodology" }, Comment(rawValue: "\(step): no Methodology row"))
        #expect(
            fixture.editorState.zoomedSectionId == heading.id,
            Comment(rawValue: "\(step): the zoom must stay on Methodology's row as the database holds it now "
                + "(\(String(describing: fixture.editorState.zoomedSectionId)) vs \(heading.id))"))
        #expect(fixture.editorState.zoomedBlockRange?.start == heading.sortOrder, Comment(rawValue: "\(step): the range must start at its row"))
        let content = fixture.editorState.content
        #expect(content.contains("This study employs a mixed-methods approach"), Comment(rawValue: "\(step): the zoomed text lost the chapter"))
        #expect(
            !content.contains("Preliminary results indicate") && !content.contains("The study of endangered languages"),
            Comment(rawValue: "\(step): the zoomed editor holds another chapter's text"))
        #expect(
            fixture.editorState.zoomedSectionIds?.contains(heading.id) == true,
            Comment(rawValue: "\(step): the zoomed ids must name the restored rows"))
    }

    @Test("Undo across a zoom: undoing a reorder recorded while zoomed keeps the chapter zoomed, on its restored row")
    func undoingReorderRecordedWhileZoomedStaysZoomed() async throws {
        let fixture = try makeReorderFixture()
        var scripts: [String] = []
        fixture.controller.testEvalBoolOverride = { js in
            scripts.append(js)
            return Self.realisticEvalBoolDefault(js)
        }
        let entry = try await zoomedDrag(fixture)
        scripts.removeAll()

        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)

        try expectStillZoomedOnMethodology(fixture, step: "after the undo")
        #expect(fixture.unifiedUndoService.redoStack.last?.id == entry.id, "the entry is on the redo stack")
        let titles = try fixture.db.fetchOutlineBlocks(projectId: fixture.pid).map(\.outlineTitle)
        let methodologyIdx = try #require(titles.firstIndex(of: "Methodology"))
        let resultsIdx = try #require(titles.firstIndex(of: "Results and Discussion"))
        #expect(methodologyIdx < resultsIdx, "the book is back in its pre-drag order")
        #expect(
            scripts.contains { $0.contains("performStructuralSwap('\(entry.id.uuidString)', 'undo', true)") },
            "the page swap must be asked to keep the scroll position (third argument true): \(scripts)")
    }

    @Test("Undo across a zoom: redoing it while still zoomed keeps the chapter zoomed too")
    func redoOfReorderRecordedWhileZoomedStaysZoomed() async throws {
        let fixture = try makeReorderFixture()
        let entry = try await zoomedDrag(fixture)
        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)
        try #require(fixture.editorState.zoomedSectionId != nil, "set-up: the undo kept the zoom")

        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .redo)

        try expectStillZoomedOnMethodology(fixture, step: "after the redo")
        #expect(fixture.unifiedUndoService.undoStack.last?.id == entry.id, "the entry is back on the undo stack")
        let titles = try fixture.db.fetchOutlineBlocks(projectId: fixture.pid).map(\.outlineTitle)
        let methodologyIdx = try #require(titles.firstIndex(of: "Methodology"))
        let resultsIdx = try #require(titles.firstIndex(of: "Results and Discussion"))
        #expect(resultsIdx < methodologyIdx, "the drag is redone: Results and Discussion sorts before Methodology again")
    }

    @Test("Undo across a zoom, Markdown mode: undoing a zoomed drag keeps the chapter zoomed and swaps no editor state in")
    func undoingZoomedReorderInMarkdownModeStaysZoomed() async throws {
        let fixture = try makeReorderFixture()
        fixture.editorState.editorMode = .source
        var scripts: [String] = []
        fixture.controller.testEvalBoolOverride = { js in
            scripts.append(js)
            return Self.realisticEvalBoolDefault(js)
        }
        let entry = try await zoomedDrag(fixture)
        scripts.removeAll()

        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)

        try expectStillZoomedOnMethodology(fixture, step: "after the Markdown undo")
        #expect(fixture.unifiedUndoService.redoStack.last?.id == entry.id)
        #expect(!scripts.contains { $0.contains("performStructuralSwap") }, "Markdown never swaps a saved editor state in")
        #expect(
            scripts.contains { $0.contains("window.FinalFinal.setContent(") },
            "the zoomed chapter is pushed to the Markdown page as text: \(scripts)")
    }

    @Test("Undo across a zoom: an Exit Zoom pressed while a zoomed Cmd-Z is under way is held, from the press's first line to its answer")
    func zoomOutPressedDuringAStructuralUndoIsHeld() async throws {
        let fixture = try makeReorderFixture()
        let entry = try await zoomedDrag(fixture)
        let editorState = fixture.editorState
        #expect(!editorState.zoomMustWaitForTransition, "set-up: no zoom is held before the press")
        var heldAtTheEarlyWindow: Bool?
        // The early window: after the press has resolved its snapshot, before it sets `.structuralUndo` (the old check saw nothing here).
        fixture.controller.testAfterUndoSnapshotResolved = {
            heldAtTheEarlyWindow = editorState.zoomMustWaitForTransition && editorState.contentState == .idle
        }

        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)

        #expect(heldAtTheEarlyWindow == true, "an Exit Zoom in the early window (contentState still .idle) must be held")
        #expect(editorState.transitionHolds.zoomedUndoPresses == 0, "the hold is released when the press has answered")
        #expect(!editorState.zoomMustWaitForTransition, "and the zoom may run again")
    }

    // Two chapters both called "Introduction" at the same level: the key is level + text + occurrence, so zoomed into the SECOND one the
    // undo keeps the zoom on the second one (it used to treat a repeated heading as ambiguous and zoom out). Hand-worked expectation: the
    // drag swaps "Middle" and "Ending" and does not touch either Introduction, so after the undo the second Introduction is still the
    // second heading of that title in document order, and the zoomed editor holds "Intro of part two." and nothing of part one.
    @Test("Undo across a zoom: with a repeated heading the zoom stays on the same occurrence of it")
    func undoingWhileZoomedIntoARepeatedHeadingStaysOnThatOccurrence() async throws {
        let book = """
        # Book

        ## Introduction

        Intro of part one.

        ## Middle

        Middle body.

        ## Introduction

        Intro of part two.

        ## Ending

        Ending body.
        """
        let fixture = try makeReorderFixture(content: book)
        let sections = fixture.editorState.sections
        let introductions = sections.filter { $0.title == "Introduction" }.sorted { $0.sortOrder < $1.sortOrder }
        try #require(introductions.count == 2, "set-up: the book has two Introduction headings")
        fixture.editorState.zoomedSectionId = introductions[1].id
        fixture.editorState.zoomedSectionIds = [introductions[1].id]
        let swapped = try swapSections(sections, "Middle", "Ending")
        #expect(await fixture.controller.performSectionReorder(sections: swapped) == .performed)
        let entry = try #require(fixture.unifiedUndoService.undoStack.last)
        try #require(fixture.editorState.zoomedSectionId != nil, "set-up: the drag leaves the editor zoomed")

        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)

        let rows = try fixture.db.fetchBlocks(projectId: fixture.pid)
        let introductionRows = rows.filter { $0.blockType == .heading && $0.textContent == "Introduction" }.sorted { $0.sortOrder < $1.sortOrder }
        try #require(introductionRows.count == 2)
        #expect(
            fixture.editorState.zoomedSectionId == introductionRows[1].id,
            Comment(rawValue: "the zoom must stay on the SECOND Introduction as the database holds it now "
                + "(\(String(describing: fixture.editorState.zoomedSectionId)) vs \(introductionRows[1].id))"))
        let content = fixture.editorState.content
        #expect(content.contains("Intro of part two."), "the zoomed editor lost the zoomed chapter")
        #expect(!content.contains("Intro of part one."), "the zoom moved to the other Introduction")
        #expect(fixture.unifiedUndoService.redoStack.last?.id == entry.id, "the entry is on the redo stack")
    }

    @Test("Undo across a zoom: a press made while NOT zoomed raises no zoom hold")
    func unzoomedPressRaisesNoZoomHold() async throws {
        let fixture = try makeReorderFixture()
        let swapped = try swapSections(fixture.editorState.sections, "Methodology", "Results and Discussion")
        #expect(await fixture.controller.performSectionReorder(sections: swapped) == .performed)
        let entry = try #require(fixture.unifiedUndoService.undoStack.last)
        let editorState = fixture.editorState
        var heldDuringPress: Bool?
        fixture.controller.testAfterUndoSnapshotResolved = { heldDuringPress = editorState.zoomedUndoPressRunning }

        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)

        #expect(heldDuringPress == false, "only a zoomed press holds the zoom state still")
    }

    // MARK: - Hold-zoom verdict (t-1a8f1b2b): a zoom pressed while a Cmd-Z is pending is held and runs once after it

    // A zoom pressed (an Outline double-click, a heading ⌘-click, Exit Zoom) while ANY Cmd-Z is pending, here an unzoomed one on the
    // slow route (a drag's undo), is held, not dropped, and runs exactly once after the press has answered; the press itself does not
    // wait on the held zoom (no cycle). Before the verdict only a ZOOMED press held a zoom: a zoom pressed straight after an unzoomed
    // Cmd-Z found the page latched and took the fallback zoom beside the press.
    @Test("hold-zoom: a zoom pressed during a pending structural undo is held and runs once after it (Rich Text)")
    func zoomPressedDuringAPendingUndoIsHeldRichText() async throws {
        try await expectZoomHeldDuringAPendingUndo(markdown: false)
    }

    @Test("hold-zoom: a zoom pressed during a pending structural undo is held and runs once after it (Markdown)")
    func zoomPressedDuringAPendingUndoIsHeldMarkdown() async throws {
        try await expectZoomHeldDuringAPendingUndo(markdown: true)
    }

    private func expectZoomHeldDuringAPendingUndo(markdown: Bool) async throws {
        let fixture = try makeReorderFixture()
        if markdown { fixture.editorState.editorMode = .source }
        let swapped = try swapSections(fixture.editorState.sections, "Methodology", "Results and Discussion")
        #expect(await fixture.controller.performSectionReorder(sections: swapped) == .performed)
        let entry = try #require(fixture.unifiedUndoService.undoStack.last)
        let editorState = fixture.editorState
        try #require(!editorState.zoomMustWaitForTransition, "set-up: no zoom is held before the press")
        var heldWhilePending: Bool?
        var runs = 0
        // While the press is pending (its snapshot resolved, `contentState` still `.idle`): a zoom is pressed. The Outline's double-click
        // asks `zoomMustWaitForTransition` and, when it holds, hands the zoom to `holdZoomUntilTransitionEnds` (`performUserZoomIn`).
        fixture.controller.testAfterUndoSnapshotResolved = {
            heldWhilePending = editorState.zoomMustWaitForTransition
            if editorState.zoomMustWaitForTransition { editorState.holdZoomUntilTransitionEnds { runs += 1 } }
        }

        let started = ContinuousClock.now
        await fixture.controller.handleStructuralRequest(opId: entry.id.uuidString, direction: .undo)
        let pressTook = ContinuousClock.now - started

        #expect(heldWhilePending == true, "zoom pressed during a pending structural undo was not held")
        #expect(runs == 0, "the held zoom ran beside the press")
        #expect(fixture.unifiedUndoService.redoStack.last?.id == entry.id, "the press did not finish")
        #expect(pressTook < .seconds(10), "the press waited on the held zoom (it took \(pressTook))")
        let deadline = ContinuousClock.now + .seconds(3)
        while runs == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(runs == 1, "the held zoom did not run after the press answered")
        try await Task.sleep(for: .milliseconds(300))
        #expect(runs == 1, "the held zoom ran more than once")
        #expect(!editorState.zoomMustWaitForTransition, "a zoom is still held after the press answered")
    }

    // The page's own report, before the press's request has reached Swift: a zoom's begin refused with "pressLatched" (Rich Text) or
    // "latched" (Markdown) counts as a pending press for a short grace, so the zoom is held, not taken down the fallback.
    @Test("hold-zoom: the page's latched-press refusal counts as a pending press, briefly")
    func pageLatchedRefusalCountsAsPending() async throws {
        let editorState = EditorViewState()
        #expect(!editorState.structuralPressPending)
        #expect(!editorState.notePageLatchedPress(reason: "noEditor"), "another refusal is not a latched press")
        #expect(!editorState.structuralPressPending)
        #expect(editorState.notePageLatchedPress(reason: "pressLatched"))
        #expect(editorState.zoomMustWaitForTransition, "zoom pressed during a pending structural undo was not held")
        try await Task.sleep(for: EditorViewState.pageLatchGrace + .milliseconds(100))
        #expect(!editorState.structuralPressPending, "the report outlived its grace")
        #expect(editorState.notePageLatchedPress(reason: "latched"), "Markdown's refusal reason")
        #expect(editorState.structuralPressPending)
    }

}
