//
//  FootnoteSyncService+Deadline.swift
//  final final
//
//  t-94369a83 Phase 3a-2 Step 5 (fixed-deadline round): how long a footnote change waits before it is written.
//
//  Before: every change to the set of references RESTARTED a 3 second timer, so a chain of deletes each within 3 s of
//  the previous one kept postponing every removal (the user's log: the first deleted number's text vanished 6.15 s
//  after its delete, because a second delete restarted the timer 2.98 s in).
//
//  Now: a BURST starts with the first change of the references (nothing waiting, references differ from
//  `lastKnownRefs`). It fixes ONE deadline, `debounceInterval` later on a monotonic clock, and starts ONE timer task
//  that sleeps until it. Later changes inside the burst only REPLACE the waiting snapshot (`pendingUpdate`: latest
//  references, content and generation); they never cancel the timer and never move the deadline. When the timer
//  wakes it reads `pendingUpdate` at that moment, clears it, and runs `performFootnoteUpdate` once: one write and one
//  undo checkpoint per burst. The first change after that starts a new burst with its own deadline.
//
//  A burst ends early, with `pendingUpdate` cleared and the timer cancelled, in exactly these places: the equal-refs
//  branch of `checkAndUpdateFootnotes` (the references are back to the committed set), `handleUndoCheckpoints` (an
//  undo restore), `beginImmediateInsertion` (`/footnote`), `flushPendingSync` / `resyncNow` (which run the latest
//  snapshot at once), `suspendForLifecycle` (the snapshot moves to `deferredCheck`, replayed on resume as an ordinary
//  check, i.e. a new burst) and `reset()`.
//
//  Same transitions as before (schedule, cancel, fire); only the rule for WHEN the timer starts counting changed.
//

import Foundation

/// t-f1a22aa7 (Phase 4c): what the burst timer's stand-aside needs, kept in ONE stored property of the service (`standAside`) because
/// `FootnoteSyncService.swift` sits at SwiftLint's file-length limit; the service exposes the three fields under their own names (below).
struct FootnoteStandAside {
    /// Asked when a burst's deadline arrives; true while a section command still has work to do (nil: nothing to ask, the old behaviour).
    var workPending: (@MainActor () -> Bool)?
    /// How long a burst that stood aside waits before it asks again.
    var recheck: TimeInterval = 0.25
    #if DEBUG
    /// Every deadline that arrived while `workPending` said true (see `testBurstDueDuringStructuralWorkCount`).
    var dueCount = 0
    #endif
}

extension FootnoteSyncService {
    /// t-f1a22aa7 (Phase 4c): asked when a burst's deadline arrives. True while a section command (Delete, drag, Duplicate, Version
    /// History restore, or the undo of one) still has work to do, so the burst must NOT write: the command's own settle renumbers the
    /// references inside the editor's settle flag (one Cmd-Z step, Notes sorted), and a timer renumber arriving first is a Cmd-Z step of
    /// its own that also skips the sort. While it is true the timer stands aside and asks again `standAsideRecheck` later, keeping the
    /// waiting snapshot (`fireBurst`). Wired in `StructuralUndoController.configure`; nil (a service built without a controller, most
    /// unit tests) keeps the old behaviour.
    ///
    /// t-e5a271c1 (round 2, G3): the wired closure also says true while the editor is ZOOMED. A burst that was waiting when the user
    /// zoomed in (the zoom-out's own check can arm one, and the next Cmd-click comes within its 3 s) holds the whole book's text and
    /// the page holds one section, so its renumber would reach only that section's markers while the Notes rows are renamed for the
    /// whole book. It stands aside like it does for a section command; the zoom-out's check then replaces the snapshot.
    var structuralWorkPending: (@MainActor () -> Bool)? {
        get { standAside.workPending }
        set { standAside.workPending = newValue }
    }

    /// How long a burst that stood aside waits before it asks `structuralWorkPending` again. Fixed at a quarter of a second (a renumber
    /// that no settle took lands within this long of the command's work ending: a background update no user action waits on). Tests
    /// shorten it.
    var standAsideRecheck: TimeInterval {
        get { standAside.recheck }
        set { standAside.recheck = newValue }
    }

    #if DEBUG
    /// Test-only: how many times a burst's deadline arrived while `structuralWorkPending` said a section command was unfinished (every
    /// re-check counts, unlike the persisted `[FN-STANDASIDE]` line, which is written once per burst). Tests wait on it instead of
    /// sleeping. Incremented even when the burst then goes on to write (a break patch that switches the stand-aside off).
    var testBurstDueDuringStructuralWorkCount: Int {
        get { standAside.dueCount }
        set { standAside.dueCount = newValue }
    }
    #endif
}

extension FootnoteSyncService {
    /// Round 3 (diagnosis 1): Swift's copy of the document text (`EditorViewState.content`) was just replaced from the page or the database.
    /// `postedRenumberAwaitsCopy` says "a renumber was posted and the copy has not been replaced since": the page carries the renumber and the
    /// copy does not, so a resync that reads the copy must not renumber it again. A replacement AFTER the post ends that: the copy is the
    /// page's own text again (new typing, or the same text back after a redo), so the next resync renumbers what it reads. A replacement
    /// BEFORE the post (a page report accepted while the resync waited for its turn in the writer) is simply overwritten by the post, which
    /// sets the flag at post time: that report predates the post, its text is pre-renumber, and the page already carries the renumber.
    /// Called explicitly beside each assignment of `content`, never from a `didSet` on it (SwiftUI observes it);
    /// `EditorViewState.noteSwiftCopyReplaced()` forwards here. The sites that call it: `noteEditorReport` (both editors' accepted page
    /// reports), `markRebuildMerge` (the Bibliography and Notes rebuilds, the footnote insertion, the managed-region re-push),
    /// `adoptEditorText`, `resetRebuildMergeState`, `syncDerivedContentAfterZoomOut`, the Notes, Bibliography and footnote-insertion
    /// rebuilds themselves, the zoom swaps (`EditorViewState+Zoom.swift`, `+ZoomTransition.swift`, `+ZoomTransitionCatchUp.swift`),
    /// `ContentView+ContentRebuilding.swift`, the Rich Text switch, the structural swap, put-back, zoomed and closing pushes in
    /// `StructuralUndoController*.swift`, the hierarchy fix, the project open and re-open and the created project's seed. Every assignment of
    /// `content` in `ViewState/`, `Views/` and `Services/` is one of these; the two writes through a coordinator's content binding are not
    /// (`CodeMirrorCoordinator+Handlers.swift` save-and-notify fetch, Markdown only; `MilkdownCoordinator+MessageDispatch.swift`
    /// `syncContentAfterFootnoteInsert`, followed at once by the footnote-insertion rebuild, which clears it). The service itself also clears
    /// the flag in `reset()`, `forgetCommittedNotesState()` and Recovery R's inverse.
    func noteSwiftCopyReplaced(_ function: StaticString = #function, file: StaticString = #fileID, line: UInt = #line) {
        guard postedRenumberAwaitsCopy else { return }   // the common case (every accepted report): nothing to change, nothing to log
        setPostedRenumberAwaitsCopy(false, "noteSwiftCopyReplaced from \(file):\(line) \(function)")
    }

    /// Swift's copy was replaced by a RESTORE (a structural undo or redo swap, the put-back of a failed job): the text can land exactly on
    /// the one the last post was computed from (a redo of a drag), and then the page is no longer carrying that renumber. Like
    /// `noteSwiftCopyReplaced`, plus it forgets `lastPostedRenumberContent` (the ordinary replacements deliberately do not: a replacement
    /// that leaves the same stale text is the case the text guard exists for).
    func noteSwiftCopyRestored(_ function: StaticString = #function, file: StaticString = #fileID, line: UInt = #line) {
        setPostedRenumberAwaitsCopy(false, "noteSwiftCopyRestored from \(file):\(line) \(function)")
        lastPostedRenumberContent = nil
    }

    /// Called for a change of the references that nothing else consumed. Starts a burst (fixing its deadline and
    /// starting the one timer) or, inside a burst, replaces the waiting snapshot.
    func scheduleBurst(refs: [String], projectId: String, fullContent: String) {
        // Slice 2b (code review C-M2): a quick undo's checkpoint hold withholds writes scheduled AT OR BELOW the generation it captured.
        // A burst scheduled after the quick undo must therefore carry a higher one (`state == .idle` here, so no write is in flight).
        if let hold = undoCheckpointHold, syncGeneration <= hold.belowOrAt { syncGeneration += 1 }
        let snapshot = PendingFootnoteUpdate(
            refs: refs, projectId: projectId, fullContent: fullContent, generation: syncGeneration)
        // A burst is waiting while there is a snapshot and a live (not cancelled) timer for it.
        let burstWaiting = pendingUpdate != nil && debounceTask?.isCancelled == false
        noteChangedRefsCheck(content: fullContent, refs: refs, newBurst: !burstWaiting)   // Step 6: the undo states of the burst
        if burstWaiting {
            fnDiagBurstReplaced(refs: refs, generation: snapshot.generation)
            pendingUpdate = snapshot
            return
        }
        let deadline = ContinuousClock.now + .seconds(debounceInterval)
        fnDiagDeadlineFixed(refs: refs, generation: snapshot.generation, deadline: deadline)
        pendingUpdate = snapshot
        startBurstTimer(deadline: deadline)
    }

    /// Cancels the burst's current timer (if any) and starts the one that wakes at `deadline`. Holds ONLY that: the diagnostics that
    /// belong to a burst's START (`fnDiagDeadlineFixed`, `noteChangedRefsCheck`, the waiting-burst test) stay in `scheduleBurst` and are
    /// not re-run when a burst that stood aside is re-armed (t-f1a22aa7).
    func startBurstTimer(deadline: ContinuousClock.Instant) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.fireBurst(deadline: deadline)
        }
    }

    /// The deadline arrived: runs the LATEST snapshot of the burst (read now, not captured when the burst began). Does
    /// nothing if the burst was ended in the meantime (the snapshot is gone).
    ///
    /// t-f1a22aa7 (Phase 4c): if a section command still has work to do (`structuralWorkPending`), the burst STANDS ASIDE: it writes
    /// nothing, keeps its waiting snapshot (`pendingUpdate`; later changes keep riding along, the burst stays "waiting") and re-arms the
    /// timer `standAsideRecheck` later. The command's own settle then renumbers the references inside the editor's settle flag (one
    /// Cmd-Z step, the Notes sorted) and its `resyncNow` ends this burst (cancels the timer, clears the snapshot); if nothing takes the
    /// burst, it writes on the first re-check after the command's work has ended. The write's `stillWanted` asks the same question again,
    /// but `fireBurst`'s check, the writer's step-2 `stillWanted` and, for a write that carries a rename map, its `prepare` post all run in
    /// one main-actor turn (assumed: nothing suspends between the check and the reserve), so it can change the answer only for a write
    /// without a rename (`prepare == nil`), which the writer re-checks after its wait for a turn (`BlockSyncService`, step 7). A refusal
    /// posts nothing to the page and leaves no wedge: the next change of the references starts a fresh burst. U-SA4 reaches the refusal
    /// arm only through the DEBUG `testInFlightHook`, which runs in that gap (between `fireBurst`'s check and the writer's step 2).
    ///
    /// t-e5a271c1 (round 2, G3): "unfinished work" includes a zoomed editor (see `structuralWorkPending`). The stand-aside is the ONLY
    /// way a burst may wait through a zoom: it must go through this re-arm, because a returned timer that is neither cancelled nor
    /// running would leave `pendingUpdate` set and make `scheduleBurst` think a burst is still waiting, so no later change would ever
    /// start a timer. While zoomed with a burst waiting, the check repeats every `standAsideRecheck` (a main-actor look at one flag).
    func fireBurst(deadline: ContinuousClock.Instant) async {
        guard let latest = pendingUpdate else { return }
        let workUnfinished = structuralWorkPending?() == true
        noteBurstDueDuringStructuralWork(latest, unfinished: workUnfinished)   // a plain call: only the line below is the stand-aside
        if workUnfinished {
            // Cancels the very task that is running this method; safe because this branch returns at once.
            startBurstTimer(deadline: ContinuousClock.now + .seconds(standAsideRecheck))
            return
        }
        fnDiagBurstFired(deadline: deadline, generation: latest.generation)
        pendingUpdate = nil
        await performFootnoteUpdate(
            refs: latest.refs, projectId: latest.projectId, fullContent: latest.fullContent,
            scheduledGeneration: latest.generation,
            stillWanted: { [weak self] in self?.structuralWorkPending?() != true })
    }

    /// Phase 2 (t-94369a83), §2.5: forces the write to run directly, right now, bypassing
    /// the debounce and any `pendingUpdate` entirely -- used by an audited structural
    /// operation (`StructuralUndoController.forceResyncDerivedContent`) that needs the
    /// write to complete INSIDE its own `isPerforming` window. Same judgment call as
    /// `BibliographySyncService.resyncNow` -- see that function's doc comment and this
    /// dispatch's report: the full `currentRun`/`deferredCheck` machinery from §2.0
    /// wasn't built this round, so this reuses the existing `state == .syncing` wait
    /// `flushPendingSync` above already uses.
    /// Review fix (finding #5): after the wait, this used to UNCONDITIONALLY cancel
    /// the debounce, clear `pendingUpdate`, and bump `syncGeneration` even if `state`
    /// was STILL `.syncing` -- discarding a pending debounced update with nothing
    /// replacing it, AND (via the generation bump) causing the still-in-flight run's
    /// own `stillWanted` check to fail, superseding ITS write too. Mirrors
    /// `flushPendingSync`'s own correct pattern instead: touch
    /// `debounceTask`/`pendingUpdate`/`syncGeneration` only once `state == .idle`. If
    /// it's still `.syncing` after the wait, log it and return rather than forcing
    /// state out from under an in-flight run.
    ///
    /// Phase 3a-1b (C3b): `allowRenumber: false` is the save sequence's refresh (step 7): references are kept
    /// as written and the WHOLE composed rename map is empty (E2) -- see `performFootnoteUpdate`.
    /// Slice 2b: `stillWanted` is asked after the idle wait (no: nothing touched) and is ANDed into the write's own `stillWanted`.
    /// t-f1a22aa7 (FIX-G): `forgetCommittedHash` clears the committed Notes hash just before the write, no `await` between it and the write.
    /// t-e5a271c1 (fix A2): `read`, when given, is called after the idle wait and the `stillWanted` check, immediately before the
    /// committed state is forgotten and the write starts (no `await` between), and ITS references and text replace `footnoteRefs`/
    /// `fullContent`. A caller that read the editor's text before this call would otherwise hand a wait of up to 2 s a stale list: an
    /// earlier renumber can reach the editor meanwhile, and renumbering from the old list undoes it. Callers that pass `read: nil` (the
    /// lifecycle save's refresh, the tests) keep using the values they passed. Moved here from FootnoteSyncService.swift (file-length limit).
    ///
    /// Round 3 (diagnosis 1, the article run): the text `read` returns is Swift's copy, which in Rich Text LAGS the page after a post (the
    /// page applies the mapping without sending a content push; Swift's copy catches up only when the Notes rebuild the post's write
    /// starts assigns the database's text, about 600 ms later, and that rebuild can itself be deferred). A second command's resync that
    /// waited for the first one's post therefore read the very text the first one had read and renumbered it again: the mapping was
    /// applied to the page twice (references [1,2,3,4,6,7,5] read as [1,2,3,4,7,5,6]). The post sets `postedRenumberAwaitsCopy` at post
    /// time; a `read` made while it is set is skipped (see the check after the read), whatever text it returns: a page report accepted
    /// while the first resync waited in the writer changes the text but not the fact that the page already carries the renumber. Every
    /// place that replaces Swift's copy AFTER the post calls `noteSwiftCopyReplaced()`, which clears the flag, so a text that is really new
    /// (or the same text again after the page moved away from it and back) is renumbered as before. The 2 s wait above stays: the skip is
    /// decided only after it.
    ///
    /// A second guard does not depend on the clear sites (the VM run that failed again, settles in the reverse order, flag already false): the
    /// post also records `lastPostedRenumberContent`, the text its mapping was computed from, and a `read` of exactly that text is skipped too.
    /// Only a restore (`noteSwiftCopyRestored`, `forgetCommittedNotesState`) and `reset()` forget it. Every set and clear of the flag and every
    /// read here is logged (`[FN-DIAG] posted-renumber flag ...`, `resyncNow read: ...`).
    func resyncNow(
        footnoteRefs: [String], projectId: String, fullContent: String, allowRenumber: Bool = true,
        stillWanted: (() -> Bool)? = nil, forgetCommittedHash: Bool = false,
        read: (() -> (refs: [String], content: String))? = nil
    ) async {
        if state == .syncing {
            let deadline = Date().addingTimeInterval(2.0)
            while state == .syncing, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        guard stillWanted?() ?? true else { DebugLog.log(.undo, "[FootnoteSyncService] resyncNow: superseded by a quick undo"); return }
        guard state == .idle else {
            DebugLog.alwaysPersisted(
                "[FootnoteSyncService] resyncNow: could not run -- a write was still in flight after the " +
                "2s wait; leaving it and any pending debounced update untouched rather than superseding them")
            return
        }
        debounceTask?.cancel()
        debounceTask = nil
        pendingUpdate = nil
        syncGeneration += 1
        // Fix A2: read the editor's current references and text only now, after every wait above and with no `await` before the write.
        let fresh = read?()
        let refs = fresh?.refs ?? footnoteRefs
        let content = fresh?.content ?? fullContent
        // Round 3 (diagnosis 1): a renumber was posted and Swift's copy has not been replaced since (`postedRenumberAwaitsCopy`), so what `read`
        // returned is text the page has ALREADY renumbered (in Rich Text the post never reaches Swift's copy until a rebuild or a report
        // replaces it): renumbering these references again would apply the mapping twice. Nothing to post or write; the earlier write
        // already stored the Notes for them. Only for a `read` (Swift's lagging copy); a caller that hands over its own text (`read: nil`)
        // always renumbers what it hands over.
        // Two guards that do not depend on each other: the flag (cleared by every replacement of Swift's copy) and the text of the last post
        // (cleared only by a restore, a forget and `reset()`): a replacement that leaves the SAME stale text clears the first but not the second.
        let textMatches = lastPostedRenumberContent.map { $0 == content } ?? false
        fnDiagResyncRead(refs: refs, content: content, hasRead: fresh != nil, allowRenumber: allowRenumber, textMatches: textMatches)
        if allowRenumber, fresh != nil, postedRenumberAwaitsCopy || textMatches {
            fnDiagPerformSkipped("read predates the renumber already posted", refs: refs)
            return
        }
        // t-8dc76a0b (review F4): an explicit resync (a structural command's settle, the close refresh) always renumbers what it reads: only
        // the repeated debounced bursts are bounded by `lastPostedRenumberRefs`. A command is one post, and the user asked for it.
        lastPostedRenumberRefs = nil
        if forgetCommittedHash { forgetCommittedNotesState() }   // FIX-G: the last statement before the write, no await between
        await performFootnoteUpdate(
            refs: refs, projectId: projectId, fullContent: content,
            scheduledGeneration: syncGeneration, allowRenumber: allowRenumber, stillWanted: stillWanted)
    }
}
