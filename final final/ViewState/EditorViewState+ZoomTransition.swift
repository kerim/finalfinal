//
//  EditorViewState+ZoomTransition.swift
//  final final
//
//  Phase 5 job A7 (design: docs/architecture/write-queue-plan/phase5/a7-a10-design.md, sections 0 and 1): zoom in and zoom out in Rich
//  Text with the typing carried across. Today's `zoomToSection` / `zoomOut` (EditorViewState+Zoom.swift) write the 50 ms-late copy of the
//  text (`flushContentToDatabase`), read the rows and push the whole document over the editor; keys typed meanwhile are lost (the sync
//  model's W1 and W2). The carried path, in the model's names (docs/architecture/tla/README.md, "Phase 5 step T"):
//
//    1-2  TransBegin + TransLiveRead  the page hands over its pending batch and starts holding and recording, in one turn; the batch
//                                     goes through the ordered queue (BlockSyncService+Transition.swift, `beginTransition`).
//    3    TransBarrier                `awaitSettled` through that batch. `contentState` is still `.idle`, so nothing is refused.
//    4    (F8)                        only now `.zoomTransition` (which bumps `contentGeneration`); nothing is pending: the page holds.
//    5                                the rows are read and assembled exactly as today (EditorViewState+ZoomTargets.swift).
//    6    TransPushFrom + TransReplay `swapTransition`: one page turn swaps the text in and puts the recorded typing back on top.
//    7                                `.idle`, then (same main-actor turn) the zoom in's `outside` batch through the queue.
//
//  Failure paths fall back to today's behaviour (section 0): the begin failed (nothing held) -> the caller runs today's path; the barrier
//  timed out (a stuck writer) -> the hold ends, the zoom is abandoned with a notice; the swap refused -> the held typing is written, the
//  rows re-read and pushed the old way (the one catch-up).
//
//  Rich Text here; Markdown (job A8) is EditorViewState+ZoomTransitionMarkdown.swift, reached from the two entry points below.
//

import Foundation

/// Per-window state of a zoom transition and of the zoom held behind a transition (Phase 5 job A7). A class held by `EditorViewState`
/// (one stored line there) because that class body is at its size limit.
@MainActor
final class TransitionHoldState {
    /// True from a carried zoom's start until it has ended: `contentState` stays `.idle` during steps 1 to 3, so the holds (Cmd-/ during a
    /// zoom, a zoom during a zoom) read this as well.
    var zoomRunning = false
    /// Phase 5 job A9/A10: true from a carried switch's start (Cmd-/) until it has ended (EditorViewState+SwitchTransition.swift). A zoom
    /// pressed meanwhile is held; the content-state watchdog leaves the switch's own `.editorTransition` alone.
    var switchRunning = false
    /// Phase 5 job A10: set by a carried switch to Rich Text just before the flip; the Rich Text `onWebViewReady` closure then knows the page
    /// it is handed already holds its text and ids, and skips its own push (ContentView+EditorPresentation.swift). Cleared there.
    var preparedRichTextPage = false
    /// Phase 5 jobs A9/A10: set at a carried switch's flip; the switch then consumes the saved caret when it ends (a switch that fell back to
    /// today's path leaves it to today's mount).
    var switchCarriedToEnd = false
    /// The one zoom held behind a transition (the newest press replaces an older one: the last wish wins), and the task waiting to run it.
    var heldZoom: (@MainActor () -> Void)?
    var heldZoomTask: Task<Void, Never>?
    /// Review #29 (t-c51215b8): how long a held zoom waits while the editor is in one of `zoomBusyStates` before it gives up. The
    /// production value is `EditorViewState.transitionIdleWaitTimeout` (15 s); a unit test sets a short one.
    var busyWaitLimit: Duration = EditorViewState.transitionIdleWaitTimeout
    /// Undo across a zoom (docs/architecture/unified-undo.md): the number of Cmd-Z / Cmd-Shift-Z presses that were made while the editor was
    /// ZOOMED and have not finished (raised in `StructuralUndoController.handleStructuralRequest`, before the press waits at the gate, and
    /// lowered when it has answered). A zoom pressed meanwhile is held (`zoomMustWaitForTransition`), so the press never meets a zoom state
    /// that changes under it: an Exit Zoom there would zoom the user out in the middle of the press, or a re-zoom would undo it.
    var zoomedUndoPresses = 0
    /// Feedback round 3, item B: every § card an Outline reading has shown, by id: where it was and what it was called
    /// (`EditorViewState.rememberBreakCards`). A § card pressed just before its row was replaced (a zoomed save gives the § rows in its
    /// range new ids) is found again from this, even after a newer reading has dropped the card (`resolveOutlineCardId`).
    var knownBreakCards: [String: OutlineCardIdentity] = [:]
    /// Feedback round 3, item 2: how many user zooms are running (a zoom in can run a zoom out first); only the outermost shows the
    /// working sign (`withZoomWorkingSign`).
    var zoomWorkingSignDepth = 0
    /// t-1a8f1b2b (hold-zoom verdict): every Cmd-Z / Cmd-Shift-Z press that has reached Swift and not yet been answered, zoomed or not,
    /// on the quick and the slow route, in both editors (raised in `StructuralUndoController.handleStructuralRequest` before the press
    /// waits at the gate, lowered after its answer has reached the page, which is when the page's undo latch lets go). Read through
    /// `EditorViewState.structuralPressPending`.
    var structuralPresses = 0
    /// When the page last refused a zoom's begin because a press is latched there (`pressLatched` in Rich Text, `latched` in Markdown):
    /// the press was made and its request has not reached Swift yet. Counts as pending for `EditorViewState.pageLatchGrace`.
    var pageLatchedPressSeenAt: ContinuousClock.Instant?
    /// Undo across a zoom: the ids `UnifiedUndoService.carryAcrossZoomOut` kept for the zoom OUT now under way (set by `performUserZoomOut`,
    /// consumed by the page swap, which hands them to the page as an argument of that one call).
    var zoomOutCarry: (undo: UUID?, redo: UUID?)?
    /// What the page reported it carried in that swap; nil when no swap carried anything (the legacy or catch-up road, an abandoned zoom).
    var zoomOutCarried: (undo: Bool, redo: Bool)?
    /// Phase 5 job A8: the text a carried Markdown zoom made the content record (`adoptMarkdownPageText`) when nothing was replayed. Today's
    /// zoom assigns its text while the state is not idle, so the content observer ignores it; the carried zoom is idle at once, so the
    /// observer skips exactly this text once instead (`consumeSettledContent`). Any other text clears it.
    var settledContent: String?
    #if DEBUG
    /// Test seam (unit tests only): answers the Markdown page's transition calls in place of the window's web view.
    var testMarkdownPage: ((String) async -> String?)?
    #endif

    /// True (and cleared) when `text` is the text a carried zoom settled; any other text just clears it.
    func consumeSettledContent(_ text: String) -> Bool {
        guard let settled = settledContent else { return false }
        settledContent = nil
        return settled == text
    }
}

/// What steps 1 to 3 came to.
enum ZoomTransitionStart: Equatable {
    /// The page holds and records; the batch is written and the barrier is open.
    case ready(token: Int)
    /// Nothing is held: the caller takes today's path.
    case legacy
    /// The transition was abandoned (a stuck writer, a close or switch started); the hold is ended and nothing else is to be done.
    case abandoned
}

extension EditorViewState {
    /// The bound of the two waits for `.idle` around the barrier (a rebuild in progress ends in well under a second).
    nonisolated static let transitionIdleWaitTimeout: Duration = .seconds(15)

    /// Whether a user zoom takes the carried path: Rich Text, a configured editor, and not the UI tests' legacy switch.
    var usesCarriedZoom: Bool {
        // Phase 5 job A8: Markdown too (EditorViewState+ZoomTransitionMarkdown.swift).
        guard !TestMode.isUITestingLegacyTransition(for: .zoom), blockSyncService != nil else { return false }
        return editorMode == .wysiwyg || editorMode == .source
    }

    /// Waits until `contentState` is `.idle` (bounded). True when it is.
    func waitForIdleContentState(timeout: Duration = EditorViewState.transitionIdleWaitTimeout) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while contentState != .idle {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    /// Steps 1 to 3 (TransBegin + TransLiveRead, the batch, TransBarrier), then the UI tests' hold, then `.idle` again. Never leaves `.idle`.
    func beginZoomTransition(_ blockSync: BlockSyncService, label: String) async -> ZoomTransitionStart {
        // The page call is made only while `.idle` (a rebuild that is pushing into the page would be a change the replay cannot carry).
        guard await waitForIdleContentState() else {
            DebugLog.alwaysPersisted("[TRANS] fallback=notIdle kind=\(label) contentState=\(contentState)")
            return .legacy
        }
        switch await blockSync.beginTransition() {
        case .notStarted(let reason):
            DebugLog.alwaysPersisted("[TRANS] fallback=beginFailed kind=\(label) reason=\(reason)")
            notePageLatchedPress(reason: reason) // a Cmd-Z the page has latched: the zoom's caller holds it instead (hold-zoom verdict)
            return .legacy
        case .barrierTimedOut:
            toastCenter.show(ToastFactory.zoomCancelledBehindEarlierChange())
            return .abandoned
        case .ready(let token):
            // UI-test seam: the window in which typing used to be lost, widened on purpose. The page holds and records throughout.
            await TestMode.holdTransition(label)
            // A rebuild may have started while the barrier was awaited (the state stayed `.idle`); it ends in `.idle`.
            let idle = await waitForIdleContentState()
            // A close, quit or project switch that started meanwhile: the window is going away; its save already released the hold.
            guard activeLifecycle == nil, !structuralGate.isClosedToNewWork else {
                DebugLog.alwaysPersisted("[TRANS] abandoned kind=\(label): a close, quit or switch started")
                await blockSync.endTransition(token: token)
                return .abandoned
            }
            guard idle else {
                DebugLog.alwaysPersisted("[TRANS] abandoned kind=\(label): the editor never became idle")
                await blockSync.endTransition(token: token)
                toastCenter.show(ToastFactory.zoomCancelledBehindEarlierChange())
                return .abandoned
            }
            return .ready(token: token)
        }
    }

    /// Zoom OUT with the typing carried across (Rich Text). Returns false, having changed nothing, when the page could not begin (the
    /// caller then runs today's `zoomOut`); true when the zoom out ran or was abandoned.
    func zoomOutCarried(restoreScrollToSectionId: String?) async -> Bool {
        // Feedback round 3, item 2: a zoom out that runs past a second shows the working sign until it is done.
        await withZoomWorkingSign { await zoomOutCarriedUnsigned(restoreScrollToSectionId: restoreScrollToSectionId) }
    }

    private func zoomOutCarriedUnsigned(restoreScrollToSectionId: String?) async -> Bool {
        if editorMode == .source { return await zoomOutCarriedMarkdown() } // Phase 5 job A8
        await awaitPendingStructuralJobs()
        guard zoomedSectionId != nil else { return true }
        guard let blockSync = blockSyncService else { return false }
        await acquireZoomRestore()
        defer { releaseZoomRestore() }
        guard zoomedSectionId != nil else { return true }
        guard let db = projectDatabase, let pid = currentProjectId else {
            zoomedSectionId = nil
            return true
        }
        transitionHolds.zoomRunning = true
        defer { transitionHolds.zoomRunning = false }
        let token: Int
        switch await beginZoomTransition(blockSync, label: "zoom out") {
        case .ready(let began): token = began
        case .legacy: return false
        case .abandoned: return true
        }
        await swapZoomOut(blockSync, token: token, db: db, pid: pid, restoreScrollTo: restoreScrollToSectionId)
        return true
    }

    /// Steps 4 to 7 of the zoom out, once the page holds and the barrier is open.
    private func swapZoomOut(
        _ blockSync: BlockSyncService, token: Int, db: ProjectDatabase, pid: String, restoreScrollTo restoreScrollToSectionId: String?
    ) async {
        // The mini-Notes carry no ids, so they reach the rows from the text: the page's own (the cached `content` is up to 50 ms late).
        // Typing in them after the begin makes the swap refuse, and the catch-up reads the page again.
        let miniNotes = await liveMiniNotes(blockSync)

        contentState = .zoomTransition // step 4 (F8): after the barrier; nothing is pending, the page holds
        zoomEpoch += 1
        let myEpoch = zoomEpoch
        if let miniNotes { sectionSyncService?.syncMiniNotesBackPublic(miniNotes, projectId: pid) }
        let target: ZoomTargetDocument
        do {
            target = Self.fullDocumentTarget(from: try db.fetchBlocks(projectId: pid)) // step 5
        } catch {
            DebugLog.log(.zoom, "[EditorViewState] carried zoom out: the rows could not be read: \(error)")
            await blockSync.endTransition(token: token)
            contentState = .idle
            clearZoomFlagsSafely()
            return
        }
        NotificationCenter.default.post(name: .setZoomFootnoteState, object: nil, userInfo: ["zoomed": false, "maxLabel": 0])
        isZoomingContent = true
        isResettingContent = true
        var payload = TransitionSwapPayload(
            markdown: target.markdown, blockIds: target.blockIds, expected: target.expected,
            managedBlockIds: Array(target.managedBlockIds), imageMeta: TransitionSwapPayload.images(target.imageMeta),
            zoomMode: false, scrollToStart: false, scrollToBlockId: restoreScrollToSectionId)
        // Undo across a zoom: the entries a user zoom out keeps are handed to the page as an argument of this one swap.
        let holds = transitionHolds
        if let carry = holds.zoomOutCarry {
            holds.zoomOutCarry = nil
            payload.carryUndoOpId = carry.undo?.uuidString
            payload.carryRedoOpId = carry.redo?.uuidString
        }
        let swap = await blockSync.swapTransition(token: token, payload: payload) { undo, redo in
            holds.zoomOutCarried = (undo, redo)
        }
        switch swap { // step 6: TransPushFrom + TransReplay
        case .swapped(let replayed, let outside):
            isResettingContent = false
            guard zoomEpoch == myEpoch else { // a project switch completed during the swap: touch nothing of it
                isZoomingContent = false
                return
            }
            noteSwappedContent(target.markdown)
            content = target.markdown
            pendingImageMeta = target.imageMeta
            sourceContent = target.markdown
            zoomedSectionIds = nil
            zoomedSectionId = nil
            zoomedBlockRange = nil
            zoomedMode = .full
            DebugLog.alwaysPersisted("[TRANS] swapped kind=zoom out replayed=\(replayed)")
            isZoomingContent = false
            contentState = .idle // step 7
            blockSync.writeTransitionBatch(outside) // nothing outside a whole document; written all the same if the page says so
        case .refused(let reason, let batch):
            isResettingContent = false
            await catchUpZoomOut(blockSync, reason: reason, batch: batch, restoreScrollTo: restoreScrollToSectionId, epoch: myEpoch)
        }
    }

    /// Zoom IN with the typing carried across (Rich Text). Typing in blocks outside the zoomed range comes back from the page as an
    /// ordinary batch, written after the state is `.idle` again. Returns false, having changed nothing, when the page could not begin
    /// (the caller then runs today's `zoomToSection`); true when the zoom ran or was abandoned.
    func zoomToSectionCarried(_ cardId: String, mode: ZoomMode) async -> Bool {
        // Feedback round 3, item 2: a zoom that runs past a second shows the working sign until it is done.
        await withZoomWorkingSign { await zoomToSectionCarriedUnsigned(cardId, mode: mode) }
    }

    private func zoomToSectionCarriedUnsigned(_ cardId: String, mode: ZoomMode) async -> Bool {
        if editorMode == .source { return await zoomToSectionCarriedMarkdown(cardId, mode: mode) } // Phase 5 job A8
        await awaitPendingStructuralJobs()
        guard let blockSync = blockSyncService, projectDatabase != nil, currentProjectId != nil else { return false }
        // Feedback round 3, item B: the card's section, found again when the card is stale (a zoomed save gave its § row a new id).
        // Unknown: today's path shows the notice.
        guard var sectionId = resolveOutlineCardId(cardId) else { return false }
        // Feedback round 4: zoomed into another section, straight there in ONE transition, never through the whole book
        // (EditorViewState+ZoomAcross.swift). Nil: the editor was no longer zoomed when the hop had its turn: a zoom in from the whole book.
        if zoomedSectionId != nil && zoomedSectionId != sectionId {
            if let outcome = await zoomAcrossCarried(blockSync, sectionId: sectionId, mode: mode) { return outcome }
            guard let again = resolveOutlineCardId(sectionId) else { return false }
            sectionId = again
        }
        // Anything today's path handles by aborting (an unknown section) is left to it. A section found again from a stale card is in
        // the rows, not yet in `sections` (the Outline's next reading).
        guard sections.contains(where: { $0.id == sectionId }) || outlineRowExists(sectionId) else { return false }
        return await zoomInCarriedFromWholeBook(blockSync, sectionId: sectionId, mode: mode)
    }

    /// Steps 1 to 7 of a zoom in from the whole book (the editor is not zoomed).
    private func zoomInCarriedFromWholeBook(_ blockSync: BlockSyncService, sectionId: String, mode: ZoomMode) async -> Bool {
        transitionHolds.zoomRunning = true
        defer { transitionHolds.zoomRunning = false }
        let token: Int
        switch await beginZoomTransition(blockSync, label: "zoom in") {
        case .ready(let began): token = began
        case .legacy: return false
        case .abandoned: return true
        }
        guard let db = projectDatabase, let pid = currentProjectId else {
            await blockSync.endTransition(token: token)
            return true
        }
        await swapZoomIn(blockSync, token: token, sectionId: sectionId, mode: mode, db: db, pid: pid)
        return true
    }

    /// Steps 4 to 7 of the zoom in, once the page holds and the barrier is open.
    private func swapZoomIn( // swiftlint:disable:this function_parameter_count
        _ blockSync: BlockSyncService, token: Int, sectionId: String, mode: ZoomMode, db: ProjectDatabase, pid: String
    ) async {
        contentState = .zoomTransition // step 4 (F8)
        zoomEpoch += 1
        // Phase 4a: the editor text from here is a section of the document, so the Markdown writer's baseline describes nothing.
        markdownWriter.reset()
        let target: ZoomInTarget
        do {
            guard let built = try buildZoomInTarget(sectionId: sectionId, mode: mode, db: db, pid: pid) else { // step 5
                await abandonZoomIn(blockSync, token: token)
                toastCenter.show(ToastFactory.zoomSectionNotFound()) // t-1a8f1b2b: never a silent "zoom does nothing"
                return
            }
            target = built
        } catch {
            DebugLog.log(.zoom, "[EditorViewState] carried zoom in: the rows could not be read: \(error)")
            await abandonZoomIn(blockSync, token: token)
            return
        }
        zoomedSectionIds = target.descendantIds
        zoomedBlockRange = target.range
        zoomedMode = mode
        NotificationCenter.default.post(name: .setZoomFootnoteState, object: nil, userInfo: ["zoomed": true, "maxLabel": target.maxLabel])
        zoomedSectionId = sectionId
        isZoomingContent = true
        isResettingContent = true
        let document = target.document
        let payload = TransitionSwapPayload(
            markdown: document.markdown, blockIds: document.blockIds, expected: document.expected, managedBlockIds: [],
            imageMeta: TransitionSwapPayload.images(document.imageMeta), zoomMode: true, scrollToStart: true, scrollToBlockId: nil)
        switch await blockSync.swapTransition(token: token, payload: payload) { // step 6: TransPushFrom + TransReplay
        case .swapped(let replayed, let outside):
            noteSwappedContent(document.markdown)
            content = document.markdown
            pendingImageMeta = document.imageMeta
            isResettingContent = false
            sourceContent = document.markdown
            DebugLog.alwaysPersisted(
                "[TRANS] swapped kind=zoom in replayed=\(replayed) outside u=\(outside.updates.count) i=\(outside.inserts.count) "
                    + "d=\(outside.deletes.count)")
            isZoomingContent = false
            contentState = .idle // step 7, then the outside batch in the same main-actor turn: no report takes a writer turn between
            blockSync.writeTransitionBatch(outside)
        case .refused(let reason, let batch):
            isResettingContent = false
            await catchUpZoomIn(blockSync, sectionId: sectionId, mode: mode, reason: reason, batch: batch)
        }
    }

    /// Today's zoom assigns the new text to `content` while its state is not `.idle` (it waits for the page's paint first), so the
    /// assignment reaches the content observers as a transition and starts no section sync of its own; only later typing does. The
    /// carried zoom is `.idle` again at once, so it tells the section sync that this text is the one the section rows already describe
    /// (they are read from the same rows). Without it every carried zoom set off a section sync today's path never ran; in the first A/B
    /// runs that showed as the zoomed chapter's section rows swept at the next switch to Markdown. Waiting for the paint instead, as
    /// today's path does, cost 100 to 700 ms per zoom in the A/B runs (the acknowledgement often came before the wait began).
    func noteSwappedContent(_ markdown: String) {
        sectionSyncService?.noteContentAlreadySynced(markdown)
        noteSwiftCopyReplaced()   // round 3: called on the line before each swap's `content = ...` (both zoom swaps): the copy is replaced
    }

    /// The zoom in could not read its target after the barrier: the hold ends (the typing goes out as the page's next report) and the zoom is
    /// abandoned as today's abort branches abandon it.
    private func abandonZoomIn(_ blockSync: BlockSyncService, token: Int) async {
        await blockSync.endTransition(token: token)
        isZoomingContent = false
        clearZoomFlagsSafely()
        contentState = .idle
    }
}
