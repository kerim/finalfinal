//
//  ZoomHeldDuringRebuildTests.swift
//  final finalTests
//
//  F-C2 (break-zoom-notes, t-1a8f1b2b "zoom into a section does nothing"; plan v2, judge coder note 6): a zoom pressed while a Notes or
//  Bibliography rebuild (or a heading-level fix, an annotation edit, a structural undo) runs used to be dropped with nothing on screen.
//  It is now HELD (`EditorViewState.zoomBusyStates`, read by `zoomMustWaitForTransition`, `waitUntilZoomMayRun` and the heading Cmd-click
//  router) and runs once the editor is idle. A zoom asked of the Notes or Bibliography section is refused with a notice.
//
//  Every wait is bounded (`waitUntil`), so a broken build fails with its message, not the suite's time limit.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import Testing
@testable import final_final

@Suite("F-C2: a zoom pressed while an earlier change finishes is held, not dropped", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ZoomHeldDuringRebuildTests {

    /// Polls `condition` every 10 ms for up to `seconds`; the last answer.
    private func waitUntil(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
        let end = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while ContinuousClock.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("a zoom pressed during a Notes rebuild is held and runs once the rebuild is over")
    func zoomPressedDuringNotesRebuildIsHeld() async throws {
        let state = EditorViewState()
        state.toastCenter = ToastCenter()
        state.contentState = .bibliographyUpdate
        #expect(state.zoomMustWaitForTransition, "a zoom pressed during a Notes rebuild was not held")

        var ran = false
        state.holdZoomUntilTransitionEnds { ran = true }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!ran, "a zoom pressed during a Notes rebuild was not held: it ran while the rebuild was still running")

        state.contentState = .idle
        let didRun = await waitUntil { ran }
        #expect(didRun, "a zoom pressed during a Notes rebuild was not held: it never ran once the rebuild was over")
        #expect(state.transitionHolds.heldZoomTask == nil)
    }

    @Test("every busy state holds a zoom press; a project switch does not (the window is going away)")
    func busyStatesHoldAZoomPress() {
        let state = EditorViewState()
        for busy in [EditorContentState.bibliographyUpdate, .hierarchyEnforcement, .annotationEdit, .structuralUndo] {
            state.contentState = busy
            #expect(state.zoomMustWaitForTransition, "a zoom pressed in \(busy) is not held")
        }
        state.contentState = .projectSwitch
        #expect(!state.zoomMustWaitForTransition)
        state.contentState = .idle
        #expect(!state.zoomMustWaitForTransition)
    }

    // Judge coder note 6: the click itself, not only its classification. These are the steps ContentView.handleZoomHeadingClicked
    // takes (decide; on `.hold`, `holdZoomUntilTransitionEnds` and decide again from the top when the hold runs); the view is not built
    // here, so the decision on the second pass is what the click would do.
    @Test("note 6: a heading Cmd-click during a Notes rebuild goes through holdZoomUntilTransitionEnds and zooms once idle")
    func heldCmdClickZoomsOnceIdle() async throws {
        let state = EditorViewState()
        state.toastCenter = ToastCenter()
        state.contentState = .bibliographyUpdate
        let sections = [
            HeadingZoomClickSectionInfo(id: "h1", isBibliography: false, isNotes: false, isPseudoSection: false),
            HeadingZoomClickSectionInfo(id: "notes", isBibliography: false, isNotes: true, isPseudoSection: false)
        ]
        var outcomes: [HeadingZoomClickAction] = []
        func click() {
            let action = HeadingZoomClickRouter.decide(
                blockId: "h1", zoomedSectionId: state.zoomedSectionId, contentState: state.contentState,
                transitionRunning: state.zoomMustWaitForTransition, sections: sections)
            outcomes.append(action)
            if case .hold = action { state.holdZoomUntilTransitionEnds { click() } }
        }

        click()
        guard case .hold = outcomes.first else {
            Issue.record("a heading Cmd-click during a Notes rebuild was not held: \(outcomes)")
            return
        }
        #expect(state.transitionHolds.heldZoomTask != nil, "the Cmd-click did not go through holdZoomUntilTransitionEnds")
        try await Task.sleep(for: .milliseconds(200))
        #expect(outcomes.count == 1, "the held Cmd-click was decided again while the rebuild was still running: \(outcomes)")

        state.contentState = .idle
        let zoomed = await waitUntil { outcomes.last == .zoomIn(id: "h1", mode: .full) }
        #expect(zoomed, "a held Cmd-click did not zoom once idle: \(outcomes)")
    }

    @Test("a zoom refused for the Notes section shows the notice")
    func refusalShowsTheNotice() {
        let state = EditorViewState()
        let toasts = ToastCenter()
        state.toastCenter = toasts
        state.showZoomRefusedForManagedSection(isNotes: true)
        #expect(toasts.current?.message == "You can't zoom into Notes because it's built from your footnotes.")
    }

    // Review #29: the 15-second limit, on an injected (short) limit.
    @Test("a zoom held behind an earlier change that never ends gives up at the limit, with the agreed notice, and does not run")
    func heldZoomGivesUpAtTheLimit() async throws {
        let state = EditorViewState()
        let toasts = ToastCenter()
        state.toastCenter = toasts
        state.transitionHolds.busyWaitLimit = .milliseconds(200)
        state.contentState = .bibliographyUpdate
        var ran = false
        state.holdZoomUntilTransitionEnds { ran = true }
        let gaveUp = await waitUntil(3) { state.transitionHolds.heldZoomTask == nil }
        #expect(gaveUp, "the held zoom did not give up at its limit")
        #expect(!ran, "a zoom that gave up still ran")
        #expect(toasts.current?.message == "Couldn't change the zoom because an earlier change is still finishing.")
    }

    // Review #29: the Outline card's double-click (the decision its closure makes).
    @Test("a double-click on the Notes card is refused, on the zoomed card zooms out, on a pseudo-section zooms shallow")
    func cardDoubleClickDecisions() {
        #expect(OutlineSidebar.doubleClickAction(
            isNotes: true, isBibliography: false, isPseudoSection: false, isZoomedSection: false, receivedMode: .full)
            == .refuseManaged(isNotes: true), "a double-click on the Notes card did not ask for the refusal notice")
        #expect(OutlineSidebar.doubleClickAction(
            isNotes: false, isBibliography: true, isPseudoSection: false, isZoomedSection: false, receivedMode: .full)
            == .refuseManaged(isNotes: false))
        #expect(OutlineSidebar.doubleClickAction(
            isNotes: false, isBibliography: false, isPseudoSection: false, isZoomedSection: true, receivedMode: .full)
            == .zoomOut, "a double-click on the zoomed card did not zoom out")
        #expect(OutlineSidebar.doubleClickAction(
            isNotes: false, isBibliography: false, isPseudoSection: true, isZoomedSection: false, receivedMode: .full)
            == .zoomIn(.shallow))
    }

    // Review fix 8: the toast rules a refusal meets.
    @Test("a refusal notice never takes the slot from a standing warning")
    func refusalKeepsAStandingWarning() {
        let toasts = ToastCenter()
        toasts.show(Toast(style: .warning, message: "Couldn't save an automatic version."))
        toasts.show(ToastFactory.zoomRefusedManagedSection(isNotes: true, bibliographyHeading: "Bibliography"))
        #expect(toasts.current?.message == "Couldn't save an automatic version.", "the standing warning was replaced by the refusal")
    }

    @Test("a refusal notice never replaces a running progress toast; it shows once the progress toast is done")
    func refusalWaitsBehindProgress() {
        let toasts = ToastCenter()
        toasts.show(Toast(style: .progress, message: "Exporting to Word…"))
        toasts.show(ToastFactory.zoomRefusedManagedSection(isNotes: true, bibliographyHeading: "Bibliography"))
        #expect(toasts.current?.message == "Exporting to Word…", "the progress toast was replaced by the refusal")
        toasts.dismissCurrent()
        #expect(toasts.current?.message == "You can't zoom into Notes because it's built from your footnotes.")
    }

    @Test("a notice-only warning over a standing warning gives the slot back when it goes")
    func noticeOnlyWarningReturnsTheStandingWarning() {
        let toasts = ToastCenter()
        toasts.show(Toast(style: .warning, message: "Couldn't save an automatic version."))
        toasts.show(ToastFactory.zoomCancelledBehindEarlierChange())
        toasts.dismissCurrent()
        #expect(toasts.current?.message == "Couldn't save an automatic version.", "the standing warning did not come back")
    }
}
