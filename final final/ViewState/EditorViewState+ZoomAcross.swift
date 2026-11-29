//
//  EditorViewState+ZoomAcross.swift
//  final final
//
//  Feedback round 4 (break-zoom-notes, 2026-11-28; t-1a8f1b2b): the Rich Text direct zoom-to-zoom. Zoomed into section A, a double-click on
//  another card (while zoomed the Outline lists only A's cards, so in practice a § card or a heading card inside A) used to run a whole
//  carried zoom OUT first (the whole book swapped into the page with no scroll target: painted and scrolled past, then the zoom-out's own
//  work) and only then a second transition into B. The user saw "random scrolling" before B appeared. Now ONE transition, A -> B:
//
//    1-3  the begin while zoomed: the page hands over its pending batch and holds; the batch is written through the queue while A's range,
//         ids and mode are still set (A's typing is saved under A's state), and the barrier waits for it;
//    4    A's mini-Notes as the page holds them, read before `.zoomTransition`; then the state leaves `.idle` and they are synced back;
//    5    the card found again (`resolveOutlineCardId`, after the barrier: a save can give a § row a new id), B built from the rows, and only
//         then B's range, ids, mode and footnote state set;
//    6    the page swapped straight from A to B (zoom mode, scrolled to the start); the typing held meanwhile is replayed on top, and the
//         typing in A outside B comes back as the `outside` batch, written after `.idle`;
//    7    `.idle`, logged as "[TRANS] swapped kind=zoom in from=zoomed". No zoom out runs and `.didZoomOut` is not posted, so the footnote
//         repair a zoomed drag owes the zoom-out and a waiting burst stay owed for the real zoom-out.
//
//  Failure paths: the begin failed -> the caller's road (today's zoom); the card or B cannot be found after the barrier -> the hold ends
//  and A stays zoomed and intact, with the notice; the swap refused -> the catch-up writes the held typing and A's mini-Notes under A's
//  state, then builds B again and pushes it the old way. Markdown keeps its two swaps (board t-14e8bae5). Model: FZZoomAcross
//  (docs/architecture/tla/DocSyncCurrent.tla, README "Revision 10").
//

import Foundation

/// A's zoom state, kept across the hop so a refused swap's catch-up writes A's typing under A's state (the model's ablation (c)).
private struct KeptZoomState {
    let sectionId: String?
    let sectionIds: Set<String>?
    let range: (start: Double, end: Double?)?
    let mode: ZoomMode
    let frontRowIds: Set<String>
}

extension EditorViewState {
    /// Zoomed into another section: straight to `sectionId`. Nil when the editor turned out not to be zoomed once the zoom had its turn (the
    /// caller then zooms in from the whole book as before); otherwise the carried zoom's answer (false = the page could not begin and nothing
    /// changed: today's road).
    func zoomAcrossCarried(_ blockSync: BlockSyncService, sectionId: String, mode: ZoomMode) async -> Bool? {
        await acquireZoomRestore()
        defer { releaseZoomRestore() }
        guard zoomedSectionId != nil else { return nil }
        guard zoomedSectionId != sectionId else { return true } // an earlier press already zoomed there
        guard let db = projectDatabase, let pid = currentProjectId else { return false }
        transitionHolds.zoomRunning = true
        defer { transitionHolds.zoomRunning = false }
        let token: Int
        switch await beginZoomTransition(blockSync, label: "zoom in") { // steps 1-3, A's state untouched
        case .ready(let began): token = began
        case .legacy: return false
        case .abandoned: return true
        }
        await swapZoomAcross(blockSync, token: token, cardId: sectionId, mode: mode, db: db, pid: pid)
        return true
    }

    /// Steps 4 to 7 of the hop, once the page holds and the barrier is open.
    private func swapZoomAcross( // swiftlint:disable:this function_parameter_count
        _ blockSync: BlockSyncService, token: Int, cardId: String, mode: ZoomMode, db: ProjectDatabase, pid: String
    ) async {
        let kept = KeptZoomState(
            sectionId: zoomedSectionId, sectionIds: zoomedSectionIds, range: zoomedBlockRange, mode: zoomedMode, frontRowIds: zoomFrontRowIds)
        // A's mini-Notes carry no ids: they reach the rows from the page's text, while A is still the zoom.
        let miniNotes = await liveMiniNotes(blockSync)
        contentState = .zoomTransition // step 4 (F8)
        if let miniNotes { sectionSyncService?.syncMiniNotesBackPublic(miniNotes, projectId: pid) }
        // Step 5: the card found again after the barrier (the save can have re-id'd a § row), then B from the rows.
        guard let sectionId = resolveOutlineCardId(cardId), let target = zoomAcrossTarget(sectionId: sectionId, mode: mode, db: db, pid: pid)
        else {
            await abandonZoomAcross(blockSync, token: token)
            return
        }
        zoomEpoch += 1
        let myEpoch = zoomEpoch
        markdownWriter.reset() // the editor text from here is another section: the Markdown writer's baseline describes nothing
        setZoomState(to: target, sectionId: sectionId, mode: mode)
        isZoomingContent = true
        isResettingContent = true
        let document = target.document
        let payload = TransitionSwapPayload(
            markdown: document.markdown, blockIds: document.blockIds, expected: document.expected, managedBlockIds: [],
            imageMeta: TransitionSwapPayload.images(document.imageMeta), zoomMode: true, scrollToStart: true, scrollToBlockId: nil)
        switch await blockSync.swapTransition(token: token, payload: payload) { // step 6
        case .swapped(let replayed, let outside):
            finishZoomAcross(blockSync, document: document, epoch: myEpoch, replayed: replayed, outside: outside)
        case .refused(let reason, let batch):
            isResettingContent = false
            await catchUpZoomAcross(blockSync, kept: kept, cardId: sectionId, mode: mode, reason: reason, batch: batch, db: db, pid: pid)
        }
    }

    /// Step 7 of the hop: the swapped-in text is the editor's, the state `.idle`, then the outside batch in the same main-actor turn.
    private func finishZoomAcross(
        _ blockSync: BlockSyncService, document: ZoomTargetDocument, epoch: Int, replayed: Int, outside: BlockChanges
    ) {
        isResettingContent = false
        guard zoomEpoch == epoch else { // a project switch completed during the swap: touch nothing of it
            isZoomingContent = false
            return
        }
        noteSwappedContent(document.markdown)
        content = document.markdown
        pendingImageMeta = document.imageMeta
        sourceContent = document.markdown
        DebugLog.alwaysPersisted(
            "[TRANS] swapped kind=zoom in from=zoomed replayed=\(replayed) outside u=\(outside.updates.count) i=\(outside.inserts.count) "
                + "d=\(outside.deletes.count)")
        isZoomingContent = false
        contentState = .idle
        blockSync.writeTransitionBatch(outside)
    }

    /// B's target from the rows, or nil (logged) when the rows cannot be read or B is not a heading or a section break.
    private func zoomAcrossTarget(sectionId: String, mode: ZoomMode, db: ProjectDatabase, pid: String) -> ZoomInTarget? {
        do {
            return try buildZoomInTarget(sectionId: sectionId, mode: mode, db: db, pid: pid)
        } catch {
            DebugLog.log(.zoom, "[EditorViewState] zoom across: the rows could not be read: \(error)")
            return nil
        }
    }

    /// B's range, ids, mode and footnote state; A's front rows belong to A.
    private func setZoomState(to target: ZoomInTarget, sectionId: String, mode: ZoomMode) {
        zoomedSectionIds = target.descendantIds
        zoomedBlockRange = target.range
        zoomFrontRowIds = []
        zoomedMode = mode
        NotificationCenter.default.post(name: .setZoomFootnoteState, object: nil, userInfo: ["zoomed": true, "maxLabel": target.maxLabel])
        zoomedSectionId = sectionId
    }

    private func restoreZoomState(_ kept: KeptZoomState) {
        zoomedSectionIds = kept.sectionIds
        zoomedBlockRange = kept.range
        zoomFrontRowIds = kept.frontRowIds
        zoomedMode = kept.mode
        zoomedSectionId = kept.sectionId
    }

    /// The card or B could not be found after the barrier: the hold ends (the typing goes out as the page's next report, under A's state, which
    /// was never changed) and A stays zoomed, with the notice today's zoom shows.
    private func abandonZoomAcross(_ blockSync: BlockSyncService, token: Int) async {
        await blockSync.endTransition(token: token)
        contentState = .idle
        toastCenter.show(ToastFactory.zoomSectionNotFound())
    }

    /// The page refused the swap and left A as the user had it, handing back the held typing. A's state comes back first: the typing and
    /// A's mini-Notes are written under it (never under B's range); then B is found and built again from the rows and pushed the old way.
    private func catchUpZoomAcross( // swiftlint:disable:this function_parameter_count
        _ blockSync: BlockSyncService, kept: KeptZoomState, cardId: String, mode: ZoomMode, reason: String, batch: BlockChanges,
        db: ProjectDatabase, pid: String
    ) async {
        DebugLog.alwaysPersisted("[TRANS] catchup=1 kind=zoom in from=zoomed reason=\(reason)")
        restoreZoomState(kept)
        if let seq = blockSync.writeTransitionBatch(batch) {
            _ = await blockSync.awaitTransitionBarrier(through: seq, timeout: BlockSyncService.transitionBarrierTimeout)
        }
        if let miniNotes = await liveMiniNotes(blockSync) { sectionSyncService?.syncMiniNotesBackPublic(miniNotes, projectId: pid) }
        guard let sectionId = resolveOutlineCardId(cardId), let target = zoomAcrossTarget(sectionId: sectionId, mode: mode, db: db, pid: pid)
        else {
            isZoomingContent = false
            contentState = .idle
            toastCenter.show(ToastFactory.zoomSectionNotFound())
            return
        }
        setZoomState(to: target, sectionId: sectionId, mode: mode)
        let document = target.document
        isResettingContent = true
        await blockSync.setContentWithBlockIds(
            markdown: document.markdown, blockIds: document.blockIds, scrollToStart: true, imageMeta: document.imageMeta,
            expectedBlocks: document.expected, zoomMode: true)
        content = document.markdown
        noteSwiftCopyReplaced()
        pendingImageMeta = document.imageMeta
        isResettingContent = false
        sourceContent = document.markdown
        await waitForContentAcknowledgement()
        isZoomingContent = false
        contentState = .idle
        await blockSync.pushBlockIds(for: zoomedBlockRange)
    }
}
