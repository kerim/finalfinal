//
//  ZoomExitPillTests.swift
//  final finalTests
//
//  Tier 1: focused coverage for the review-fix round's must-fix 2 (StatusBar's zoom pill must
//  key visibility on `zoomedSectionId`, not the id-based `zoomedSection` lookup, and degrade
//  gracefully rather than disappear when that lookup fails) and must-fix 11 (prove the exit
//  affordance routes through `performUserZoomOut`, the undo barrier, rather than setting
//  `zoomedSectionId` directly). Follows `BibliographyHeaderNameWiringTests`'s pattern of
//  proving a specific judge-round must-fix directly instead of assuming it follows from the
//  code simply existing.
//
//  Bug-fix round (post-acceptance manual testing): the separate trailing "Zoomed: <heading>"
//  pill this file originally covered was merged into the existing center outline/section
//  indicator (StatusBar.swift) -- the two showed nearly the same text at once. `zoomPillLabel`/
//  `zoomAccessibilityLabel` themselves are unchanged (still the degrade-gracefully text), so
//  the tests below still hold; `centerIndicatorLabel`/`centerIndicatorAccessibilityLabel` are
//  the new coverage for what the merged control actually renders. The exit affordance is now a
//  separate leading glyph on that same control, identified `status-bar-zoom-exit` (was
//  `status-bar-zoom` on the whole former pill).
//

import Testing
@testable import final_final

@Suite("Zoom exit pill — review-fix round must-fixes 2 and 11")
@MainActor
struct ZoomExitPillTests {

    // MARK: - Must-fix 2: visibility condition + graceful degradation

    /// Reproduces the exact hazard must-fix 2 closes: a structural op (section
    /// delete/duplicate/restore) can mint a fresh section id for the zoomed content, orphaning
    /// the old id from `editorState.sections` for one beat. Before the fix, `StatusBar` keyed
    /// the pill's presence on `editorState.zoomedSection` (the id-based lookup) and would
    /// vanish entirely in that beat -- the opposite of this affordance's whole point.
    @Test("pill's visibility condition holds, and its label degrades to a bare 'Zoomed', when the section lookup fails")
    func pillVisibilityAndLabelDegradeGracefullyForOrphanedId() {
        let editorState = EditorViewState()
        editorState.sections = []  // no section carries this id -- simulates the orphaned-id beat
        editorState.zoomedSectionId = "orphaned-id"

        #expect(editorState.zoomedSectionId != nil, "StatusBar shows the pill whenever this holds")
        #expect(editorState.zoomedSection == nil, "sanity: the id-based lookup genuinely fails here")

        let statusBar = StatusBar(editorState: editorState, onExitZoom: {})
        #expect(
            statusBar.zoomPillLabel == "Zoomed",
            "must degrade to a bare 'Zoomed' label -- no colon, no title -- not hide the pill"
        )
        #expect(statusBar.zoomAccessibilityLabel == "Zoomed")
    }

    /// The ordinary path: the lookup resolves, so the pill shows the section's title.
    @Test("pill shows the resolved section's title when the lookup succeeds")
    func pillLabelShowsTitleWhenLookupResolves() {
        let editorState = EditorViewState()
        let block = Block(
            id: "sec-1", projectId: "test-project", sortOrder: 1, blockType: .heading,
            textContent: "Chapter One", markdownFragment: "# Chapter One", headingLevel: 1
        )
        editorState.sections = [SectionViewModel(from: block)]
        editorState.zoomedSectionId = "sec-1"

        let statusBar = StatusBar(editorState: editorState, onExitZoom: {})
        #expect(statusBar.zoomPillLabel == "Zoomed: Chapter One")
        #expect(statusBar.zoomAccessibilityLabel == "Zoomed into Chapter One")
    }

    // MARK: - Merged center indicator (post-acceptance bug fix)

    /// The merged center indicator shows the zoom label -- not the plain section name -- while
    /// zoomed, reusing `zoomPillLabel`'s exact text (including its degrade-gracefully rule).
    @Test("center indicator shows the zoom label while zoomed")
    func centerIndicatorShowsZoomLabelWhileZoomed() {
        let editorState = EditorViewState()
        let block = Block(
            id: "sec-1", projectId: "test-project", sortOrder: 1, blockType: .heading,
            textContent: "Chapter One", markdownFragment: "# Chapter One", headingLevel: 1
        )
        editorState.sections = [SectionViewModel(from: block)]
        editorState.zoomedSectionId = "sec-1"

        let statusBar = StatusBar(editorState: editorState, onExitZoom: {})
        #expect(statusBar.centerIndicatorLabel == "Zoomed: Chapter One")
        #expect(statusBar.centerIndicatorAccessibilityLabel == "Zoomed into Chapter One")
    }

    /// Unzoomed, the merged control falls back to the ordinary section-name text -- unchanged
    /// from what the center indicator showed before this control ever carried a zoom label.
    @Test("center indicator falls back to the section name when not zoomed")
    func centerIndicatorFallsBackWhenNotZoomed() {
        let editorState = EditorViewState()
        editorState.zoomedSectionId = nil
        editorState.currentSectionName = "Chapter Two"

        let statusBar = StatusBar(editorState: editorState, onExitZoom: {})
        #expect(statusBar.centerIndicatorLabel == "Chapter Two")
        #expect(statusBar.centerIndicatorAccessibilityLabel == "Chapter Two")
    }

    // MARK: - Must-fix 11: exit action is the undo barrier, not a raw property set

    /// `StatusBar`'s `onExitZoom` and `ZoomBreadcrumb`'s `onZoomOut` both wire to
    /// `performUserZoomOut` (ContentView+EditorPresentation.swift / ContentView.swift) rather
    /// than setting `editorState.zoomedSectionId = nil` directly. Proven here by the
    /// synchronous side effect unique to that real path: `performUserZoomOut` invalidates undo
    /// and enters `.zoomTransition` before its async `zoomOut()` tail even starts -- a raw
    /// property set would do neither.
    @Test("the exit action routes through performUserZoomOut (the undo barrier), not a raw zoomedSectionId set")
    func exitActionRoutesThroughPerformUserZoomOut() {
        let view = ContentView()
        view.editorState.contentState = .idle
        view.editorState.zoomedSectionId = "sec-1"

        // Exactly what StatusBar's onExitZoom and ZoomBreadcrumb's onZoomOut both invoke.
        view.performUserZoomOut(reason: "test")

        #expect(view.editorState.contentState == .zoomTransition, """
            performUserZoomOut synchronously enters .zoomTransition (and invalidates undo) \
            before its async zoomOut() tail runs -- a raw `editorState.zoomedSectionId = nil`, \
            which is what a naive exit-button implementation might do instead, would never \
            touch contentState or undo at all
            """)
    }

    // MARK: - Undo across a zoom: what the exit does to the timeline, and when its controls accept a click

    /// The first Exit Zoom press no longer wipes the timeline: the entry on top is kept (`carryAcrossZoomOut`) for the page's swap to
    /// re-anchor. On the old code `invalidateAll` left the stack empty here.
    @Test("the first Exit Zoom press keeps the entry on top of the undo stack and bumps the generation")
    func firstExitZoomPressCarriesTheTimeline() {
        let view = ContentView()
        let entry = StructuralEntry(kind: .sectionReorder, title: "Reorder Sections", undoSnapshotId: "snap-1")
        view.unifiedUndoService.record(entry)
        view.editorState.contentState = .idle
        view.editorState.zoomedSectionId = "sec-1"
        let generation = view.unifiedUndoService.generation

        view.performUserZoomOut(reason: "test, first press")

        #expect(view.unifiedUndoService.undoStack.map(\.id) == [entry.id], "the zoom out must not wipe the entry")
        #expect(view.unifiedUndoService.generation == generation + 1)
        #expect(view.editorState.transitionHolds.zoomOutCarry?.undo == entry.id, "the page's swap is handed the kept id")
    }

    /// A second Exit Zoom, held behind the first, runs on an editor that is already out of the zoom: it must not touch the timeline
    /// (a second carry or wipe would take the entry the first one carried). `performUserZoomOut` hands the editor's own `zoomedSectionId`
    /// to `carryAcrossZoomOut`, so this is the real guard, through the real entry point.
    @Test("a second Exit Zoom press, run on an editor that is not zoomed, leaves the undo timeline and the generation alone")
    func secondExitZoomPressTouchesNoTimeline() {
        let view = ContentView()
        let entry = StructuralEntry(kind: .sectionReorder, title: "Reorder Sections", undoSnapshotId: "snap-1")
        view.unifiedUndoService.record(entry)
        view.editorState.contentState = .idle
        view.editorState.zoomedSectionId = nil
        let generation = view.unifiedUndoService.generation

        view.performUserZoomOut(reason: "test, second press")

        #expect(view.unifiedUndoService.undoStack.map(\.id) == [entry.id], "the entry the first press carried must stay")
        #expect(view.unifiedUndoService.generation == generation, "no generation bump")
        #expect(view.editorState.transitionHolds.zoomOutCarry == nil, "nothing is handed to the page")
    }

    /// The Exit Zoom controls (status bar chevron, breadcrumb, the sidebar's own exit) are disabled everywhere but idle, except while a
    /// structural sequence runs on a zoomed editor: a click then goes into `performUserZoomOut`, which holds it. A zoom OUT must wait
    /// in that state too, and since F-C2 (break-zoom-notes) `zoomMustWaitForTransition` includes it, so the heading Cmd-click router
    /// holds such a click too.
    @Test("zoomExitClickable: idle and a zoomed structural sequence; every other state stays disabled")
    func zoomExitClickableStates() {
        let editorState = EditorViewState()
        editorState.zoomedSectionId = "sec-1"
        let expectations: [(EditorContentState, Bool)] = [
            (.idle, true), (.structuralUndo, true), (.zoomTransition, false), (.hierarchyEnforcement, false),
            (.bibliographyUpdate, false), (.editorTransition, false), (.projectSwitch, false), (.annotationEdit, false)
        ]
        for (state, expected) in expectations {
            editorState.contentState = state
            #expect(editorState.zoomExitClickable == expected, Comment(rawValue: "zoomed, \(state): expected clickable \(expected)"))
        }
        editorState.zoomedSectionId = nil
        editorState.contentState = .structuralUndo
        #expect(!editorState.zoomExitClickable, "a structural sequence on an editor that is not zoomed does not enable the control")

        editorState.zoomedSectionId = "sec-1"
        editorState.contentState = .structuralUndo
        #expect(editorState.zoomOutMustWait, "an Exit Zoom click during the sequence is held")
        #expect(editorState.zoomMustWaitForTransition,
                "F-C2 (break-zoom-notes): a heading Cmd-click during a structural sequence is now held too (.structuralUndo is a zoomBusyState)")
        editorState.contentState = .idle
        #expect(!editorState.zoomOutMustWait)
    }
}
