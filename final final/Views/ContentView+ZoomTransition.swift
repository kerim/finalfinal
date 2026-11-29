//
//  ContentView+ZoomTransition.swift
//  final final
//
//  Phase 5 job A7: the user zoom's entry checks and the carried zoom in's tail (the zoom itself is EditorViewState+ZoomTransition.swift).
//

import SwiftUI

extension ContentView {
    /// False (logged) when a close, quit or project switch is saving the project: a zoom pressed then is ignored, like the mode switch
    /// (the A4 note; the model's `P5_Abort_Switch_Zoom`). Checked first, before any wait or hold.
    @MainActor
    func zoomMayStart(direction: String) -> Bool {
        guard editorState.activeLifecycle == nil, !editorState.structuralGate.isClosedToNewWork else {
            DebugLog.log(.lifecycle, "[ZoomClick] zoom \(direction) ignored: the project is closing or switching")
            return false
        }
        return true
    }

    /// The start of a user zoom out's undo carry: nil (and the timeline untouched) when the editor is not zoomed, which is a second Exit Zoom
    /// press that was held behind the first and now runs on an editor already out of the zoom. Otherwise `carryAcrossZoomOut` keeps the entries
    /// on top of the two stacks, and the ids are put where the zoom out's page swap takes them from (`TransitionHoldState.zoomOutCarry`).
    @MainActor
    func beginZoomOutCarry(zoomedSectionId: String?, reason: String) -> (undo: UUID?, redo: UUID?)? {
        guard let carry = unifiedUndoService.carryAcrossZoomOut(reason: reason, zoomedSectionId: zoomedSectionId) else { return nil }
        editorState.transitionHolds.zoomOutCarry = carry
        editorState.transitionHolds.zoomOutCarried = nil
        return carry
    }

    /// The end of a user zoom out that carried the undo timeline (`UnifiedUndoService.carryAcrossZoomOut`): the page said, in the reply of its
    /// swap, which of the kept entries it re-anchored to the whole book (`TransitionHoldState.zoomOutCarried`). Every entry it did NOT carry
    /// (typing since the drag, a zoom out that took today's road or was abandoned) leaves the timeline, and the descriptor is pushed again
    /// (in EVERY case: that push is what ends the page's hold on Cmd-Z and Cmd-Shift-Z, `clearStructuralUndoRegistry(keep)`);
    /// the carried ones are noted on the controller, which routes them by the rules in `StructuralUndoController+ZoomedUndo.swift`. An
    /// editor that is still zoomed (the zoom out was abandoned) keeps its entries as they are: their saved copies are still the zoomed ones.
    @MainActor
    func settleZoomOutCarry(_ pending: (undo: UUID?, redo: UUID?)?) async {
        guard let carry = pending else { return }
        let holds = editorState.transitionHolds
        let reported = holds.zoomOutCarried
        holds.zoomOutCarry = nil
        holds.zoomOutCarried = nil
        if editorState.zoomedSectionId == nil {
            var carriedIds: [UUID] = []
            if let id = carry.undo {
                if reported?.undo == true { carriedIds.append(id) } else { unifiedUndoService.removeEntry(opId: id) }
            }
            if let id = carry.redo {
                if reported?.redo == true { carriedIds.append(id) } else { unifiedUndoService.removeEntry(opId: id) }
            }
            structuralUndoController.noteCarriedAcrossZoom(carriedIds)
            let asked = [carry.undo, carry.redo].compactMap { $0 }.count
            DebugLog.log(.undo, "[ZoomClick] zoom out carried \(carriedIds.count) of \(asked) undo entries")
        }
        // The page reset its descriptor when the carry began (a Cmd-Z during the zoom out is then a plain text undo): pushed again in every
        // case, an abandoned zoom out included.
        await structuralUndoController.pushDescriptor()
    }

    /// The carried zoom in and its tail. The zoom sets its own states (it stays `.idle` until its barrier has opened) and has set the
    /// ids already, so today's `pushBlockIds(for:)` is not repeated; the annotation sync stays. When the page could not begin, today's
    /// sequence runs unchanged.
    @MainActor
    func runCarriedZoomIn(_ sectionId: String, mode: ZoomMode, started: Date) {
        Task {
            // Feedback round 3, item 2: one working sign for the whole zoom in, the fallback included (the inner zooms add none).
            await editorState.withZoomWorkingSign { await runCarriedZoomInBody(sectionId, mode: mode, started: started) }
        }
    }

    @MainActor
    private func runCarriedZoomInBody(_ sectionId: String, mode: ZoomMode, started: Date) async {
        do {
            if await editorState.zoomToSectionCarried(sectionId, mode: mode) {
                // The zoom is already back to `.idle` (and a rebuild may have started since): the state is not touched here.
                await annotationSyncService.syncNow(editorState.content)
            } else if editorState.structuralPressPending {
                // t-1a8f1b2b (hold-zoom verdict): the page refused the begin because a Cmd-Z or Cmd-Shift-Z is latched there. The zoom is
                // held behind that press and decided again from the top when it has answered, never taken down the fallback beside it.
                performUserZoomIn(sectionId, mode: mode, reason: "user zoomed in")
            } else {
                editorState.contentState = .zoomTransition
                await editorState.zoomToSection(sectionId, mode: mode)
                await blockSyncService.pushBlockIds(for: editorState.zoomedBlockRange)
                await annotationSyncService.syncNow(editorState.content)
                editorState.contentState = .idle
            }
            DebugLog.log(.zoom, "[ZoomClick] performUserZoomIn tail complete in \(Date().timeIntervalSince(started))s")
        }
    }
}
