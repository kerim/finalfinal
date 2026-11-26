//
//  EditorViewState+RebuildMerge.swift
//  final final
//
//  t-ba597502 (fix B), redesigned as a narrow blacklist (judge verdicts of 2026-11-21): which text may the footnote check trust?
//
//  The problem (reproducer R3). A Notes or Bibliography rebuild reads the database, pushes it into the editor with the user's live blocks
//  merged in (`mergeManagedBlocks`, api-content.ts) and hands the merged text it gets back to `editorState.content`. When typing landed in
//  the rebuild's window that merge is not the editor's own text, and its references can be the ones from before a renumber that has since
//  reached the editor. The check of such a text matched a deleting write's undo checkpoint (it holds exactly those pre-renumber
//  references), started a restore of the old numbering underneath an editor already numbered 1..N and blanked Notes rows (a window of
//  about 12 ms in the real app), and, since fix A1, a renumber scheduled from it would be posted onto an editor already in order.
//
//  The rule. Swift marks the merged text where it assigns it (`markRebuildMerge`, on the line before `editorState.content = merged`, at
//  the four places a rebuild's merge is assigned and `contentState` is back to `.idle` before the content observer runs: the Bibliography
//  and Notes rebuilds and the footnote insertion in ContentView, and `repushManagedRegions`). `handleContentChange`
//  (ViewNotificationModifiers.swift) takes the marker once, as its first statement, and compares it with the text it is handed:
//
//    - not the marked text: an ordinary check of that text (a fresh open, a zoom, a switch, the editor's own report, every text that is not
//      a rebuild's merge behaves as it did before fix B);
//    - the marked text and `pageReportDroppedSinceAccepted` is set: the page reported something Swift refused (it was busy), so the merge
//      carries the page's live user blocks and is the only text that holds that edit: the check runs on it (the Cmd-Z of a deleted footnote
//      marker typed while a rebuild ran must still bring the note's text back);
//    - the marked text and nothing was dropped: the merge holds the database's Notes and Bibliography and user blocks the page already
//      reported (and was checked when it arrived, `.idle` then), so its check is skipped with one diagnostic line.
//
//  The dropped flag is set where the two coordinators refuse a page report that differs from the text Swift holds (Milkdown:
//  `notePushRefused`, called from `handleContentPush`; CodeMirror: its existing `onContentPushDropped`) and cleared by an accepted report
//  (both `onContentChange` closures, `noteEditorReport`), by the marked merge's own check (it accounted for the dropped edit) and by
//  `resetForProjectSwitch()`. Known and left to the board: Milkdown also drops a differing report inside its 200 ms push grace without
//  calling either closure or setting the flag; and a stale read and a dropped edit in the same window can still start the old wrong restore.
//
//  Round 3 (t-e5a271c1, diagnosis 1): `markRebuildMerge`, `noteEditorReport` (both editors' accepted reports), `adoptEditorText`,
//  `resetRebuildMergeState` and the zoom-out completion also tell the footnote service that Swift's copy of the text was replaced
//  (`noteSwiftCopyReplaced`), which ends its flag "a renumber was posted and Swift's copy has not been replaced since" (document-writer.md, fix A2).
//
//  `lastEditorSentContent` is the page's own last accepted report, kept for diagnostics and the tests. `bibliographyResyncOwedAtZoomOut`
//  and `footnoteRenumberOwedAtZoomOut` belong to fix A3 (a section drag made while zoomed skips its derived-content resync): the zoom-out
//  completion (`syncDerivedContentAfterZoomOut`, called by `handleDidZoomOut`) runs the bibliography resync and the footnote renumber the
//  drag owes and clears both flags.
//

import Foundation

extension EditorViewState {
    /// Marks `merged` as the text a rebuild's merge is about to assign to `content`. Called on the line before the assignment (no `await`
    /// between them), so the marker is in place when `handleContentChange` runs for it.
    func markRebuildMerge(_ merged: String) {
        rebuildMerge = merged
        noteSwiftCopyReplaced()   // round 3: the four places a rebuild's merge is assigned all come through here
    }

    /// Round 3 (diagnosis 1): Swift's copy of the text (`content`) is being replaced from the page or the database, so the footnote service
    /// clears `postedRenumberAwaitsCopy` (`FootnoteSyncService.noteSwiftCopyReplaced`): a later resync that reads this copy renumbers what it
    /// reads. Called explicitly beside the assignment (never from a `didSet` on `content`, which SwiftUI observes). A no-op before the
    /// services are wired and in tests that do not wire one.
    func noteSwiftCopyReplaced(_ function: StaticString = #function, file: StaticString = #fileID, line: UInt = #line) {
        footnoteSyncService?.noteSwiftCopyReplaced(function, file: file, line: line)   // the service logs the call site that cleared its flag
    }

    /// The page's own content report was accepted and `content` took it: record it and forget any refused report (the text just accepted is
    /// the page's newest, so it holds whatever the refused one carried). Also the one place both editors' accepted reports pass (the Milkdown
    /// coordinator's `handleContentPush` and CodeMirror's reach it through `onContentChange`): Swift's copy was replaced by the page's text
    /// (round 3, `noteSwiftCopyReplaced`).
    func noteEditorReport(_ text: String) {
        lastEditorSentContent = text
        pageReportDroppedSinceAccepted = false
        noteSwiftCopyReplaced()
    }

    /// A coordinator refused a page report whose text Swift does not hold (a rebuild or transition was running).
    func notePageReportDropped() {
        pageReportDroppedSinceAccepted = true
    }

    /// The body of the Rich Text editor's `onContentChange` closure (ContentView+EditorPresentation.swift), which runs after the Milkdown
    /// coordinator accepted a page report and assigned it to `content`: records it as the editor's own report (`noteEditorReport`, which
    /// also forgets a refused one), then refreshes the P3 §4d reconcile-suppression token. The closure is inline in a SwiftUI view body,
    /// which a unit test cannot build, so it only calls this.
    func richTextReportAccepted(_ newContent: String, wasUndo: Bool) {
        noteEditorReport(newContent)
        refreshReconcileSuppression(forReport: newContent, wasUndo: wasUndo)
    }

    /// The part of the Markdown editor's `onContentChange` closure that follows the stripping of anchors and the bibliography marker: the
    /// P3 §4d token first (it must be in place before `content` changes, because `.onChange(of: content)` consumes it), then `content`
    /// takes `strippedContent`, then it is recorded as the editor's own report (`noteEditorReport`). The closure only calls this.
    func sourceReportAccepted(_ strippedContent: String, wasUndo: Bool) {
        refreshReconcileSuppression(forReport: strippedContent, wasUndo: wasUndo)
        MdSpeed.timed("onContentChange.contentAssign") { content = strippedContent }
        noteEditorReport(strippedContent)
    }

    /// P3 §4d (undo-mode-switch-focus second timing gap, M1 design): an undo's report constructs the suppression token for its text; any
    /// other report invalidates a token that no longer matches the text. Moved here from the two `onContentChange` closures, which each
    /// held a copy.
    private func refreshReconcileSuppression(forReport text: String, wasUndo: Bool) {
        if wasUndo {
            reconcileSuppression = ReconcileSuppression(
                contentHash: text.hashValue, expiresAt: Date().addingTimeInterval(ReconcileSuppression.ttl))
        } else if let existing = reconcileSuppression, existing.contentHash != text.hashValue {
            reconcileSuppression = nil
        }
    }

    /// The zoom-out completion's bibliography step (`handleDidZoomOut`): the plain check of the whole document's citekeys, forced (past the
    /// "same citekey set" gate) when a section drag made while zoomed owes a resync (`bibliographyResyncOwedAtZoomOut`, set by
    /// `StructuralUndoController.forceResyncDerivedContent`'s zoomed branch, which skips both resyncs). A numeric-style bibliography is
    /// numbered by citation order, which the drag changed and the citekey set did not. The flag is consumed whichever way the check goes.
    func checkBibliographyAfterZoomOut(service: BibliographySyncService, projectId: String) {
        let owed = bibliographyResyncOwedAtZoomOut
        bibliographyResyncOwedAtZoomOut = false
        service.checkAndUpdateBibliography(
            currentCitekeys: BibliographySyncService.extractCitekeys(from: content), projectId: projectId, force: owed)
    }

    /// The zoom-out completion's derived-content step (`ContentView.handleDidZoomOut` calls it with the real services): the bibliography
    /// check (`checkBibliographyAfterZoomOut`) and then the footnote check of the whole text `content` now holds.
    ///
    /// t-e5a271c1 (round 2, G4): when a section drag made while zoomed owes its renumber (`footnoteRenumberOwedAtZoomOut`, set by
    /// `StructuralUndoController.forceResyncDerivedContent`'s zoomed branch), the flag is consumed and the footnotes are renumbered AT
    /// ONCE: `resyncNow` ends any waiting burst, reads the editor's references and text when it has its turn and writes, so the markers
    /// stand in reading order the moment the zoom-out ends, as after a drag made without a zoom. Without the flag the ordinary check
    /// runs (a burst, 3 s, only when the references differ from the committed ones). The resync does not run if the editor is zoomed
    /// again by the time it has its turn (its text would then be one section), the flag is already spent and the zoom-out after that one
    /// makes its ordinary check, whose burst the references still differ for.
    ///
    /// Returns the resync's task (nil when the ordinary check ran) so a test can wait for exactly it.
    @discardableResult
    func syncDerivedContentAfterZoomOut(
        bibliographyService: BibliographySyncService, footnoteService: FootnoteSyncService, projectId: String
    ) -> Task<Void, Never>? {
        footnoteService.noteSwiftCopyReplaced()   // round 3: the zoom-out has just replaced `content` with the whole document
        checkBibliographyAfterZoomOut(service: bibliographyService, projectId: projectId)
        guard footnoteRenumberOwedAtZoomOut else {
            // Updates `lastKnownRefs` too, which keeps the debounce from deleting definitions.
            footnoteService.checkAndUpdateFootnotes(
                footnoteRefs: FootnoteSyncService.extractFootnoteRefs(from: content), projectId: projectId, fullContent: content)
            return nil
        }
        footnoteRenumberOwedAtZoomOut = false
        let read = liveFootnoteRead(projectId: projectId)
        let now = read()
        return Task { @MainActor [weak self] in
            await footnoteService.resyncNow(
                footnoteRefs: now.refs, projectId: projectId, fullContent: now.content,
                stillWanted: { self?.zoomedSectionId == nil }, read: read)
        }
    }

    /// t-e5a271c1 (fix A2): what `FootnoteSyncService.resyncNow(read:)` calls once the resync has its turn (after its wait of up to 2 s for
    /// an earlier footnote write, no `await` before the write): the editor's text and its footnote references as they are THEN. A resync
    /// handed text read before the wait renumbers from references an earlier renumber has since changed in the editor, and undoes it. The
    /// references come from the scan memo (an unchanged text is a lookup, not a scan, on the main thread). Moved here from
    /// `StructuralUndoController` (which still offers it under its old name) so the zoom-out completion can use it too.
    func liveFootnoteRead(projectId pid: String) -> () -> (refs: [String], content: String) {
        { [self] in
            let live = content
            return (scanMemo.footnoteRefs(for: live, projectId: pid), live)
        }
    }

    /// A project switch or close: nothing of the old project's reports, merges or owed resyncs applies to the next one.
    func resetRebuildMergeState() {
        noteSwiftCopyReplaced()   // round 3: `content` was just emptied (`resetForProjectSwitch`); the service's own `reset()` follows at the close
        lastEditorSentContent = nil
        rebuildMerge = nil
        pageReportDroppedSinceAccepted = false
        bibliographyResyncOwedAtZoomOut = false
        footnoteRenumberOwedAtZoomOut = false
    }
}
