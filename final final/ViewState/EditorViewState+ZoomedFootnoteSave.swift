//
//  EditorViewState+ZoomedFootnoteSave.swift
//  final final
//
//  Feedback round 4b, follow-up ruling (break-zoom-notes, t-d75f855f; fb4b-verdict.md, "Follow-up ruling: M1 gap"): Cmd-Shift-N while
//  zoomed in Rich Text (`ContentView.handleZoomedFootnoteInsertion`). Its first flush writes Swift's copy of the zoomed text over the
//  range and bumps the write epoch; then the definition row is committed and the page is read, two awaits during which the user goes on
//  typing. Those keys were reported under the old epoch, refused whole and acknowledged, and the ranged id push that followed reset the
//  page's baseline over them: they never reached the rows. Now the post-commit read is a recorded, zoomed whole-write read
//  (`fetchContentForWholeWrite`), the body range is written from it (it holds every key typed up to the read), and the push carries
//  `wholeDocumentWrite` and the read token, so the page re-tags against that read and re-reports every edit made since it.
//

import Foundation

/// The insertion's post-commit page read: the text, and whether it is a recorded whole-write read (a token the re-tag can align to).
struct ZoomedFootnoteRead {
    let text: String
    let recorded: Bool
    /// Round 4d: the reports the read holds (`getContentForWholeWrite` posted what was pending in its own page turn); covered right
    /// after the range is written from the read.
    var cover: WholeWriteReportCover?
}

extension EditorViewState {
    /// The page read after the definition row is committed: `fetchContentForWholeWrite` (bounded, 2 s; it falls back to the plain read with
    /// no token), else `content`.
    func zoomedFootnoteRead(_ blockSync: BlockSyncService) async -> ZoomedFootnoteRead {
        if let text = await blockSync.fetchContentForWholeWrite(timeout: .seconds(2)) {
            return ZoomedFootnoteRead(
                text: text, recorded: blockSync.lastWholeWriteReadToken != nil, cover: blockSync.takeWholeWriteReportCover())
        }
        return ZoomedFootnoteRead(text: content, recorded: false, cover: nil)
    }

    /// Writes the zoom range from `read` (when it is a recorded read) and then pushes the range's ids, carrying the re-tag when the range was
    /// written. With no recorded read nothing is written and the push keeps the ids, as before.
    func saveZoomedFootnoteBodyAndPushIds(_ blockSync: BlockSyncService, read: ZoomedFootnoteRead, projectId: String) async {
        var written = false
        if read.recorded, zoomedBlockRange != nil, let db = projectDatabase {
            do {
                try applyZoomedRangeWrite(text: read.text, db: db, pid: projectId)
                written = true
                // Round 4d: in the same stretch as the write, the reports the read holds are superseded by it (never applied again).
                blockSync.coverReportsTheReadHolds(read.cover)
            } catch {
                DebugLog.log(.footnotes, "[ContentView] handleZoomedFootnoteInsertion: the range write from the read failed: \(error)")
            }
        }
        await blockSync.pushBlockIds(for: zoomedBlockRange, wholeDocumentWrite: written)
    }

    /// Round 4c (fb4c-diag-E1.md item B; fb4b-verdict.md, second follow-up ruling): the Rich Text end of a zoomed footnote insertion, from
    /// its post-commit read on. It used to assign the read's body plus the rebuilt mini-Notes to `content`, and `MilkdownEditor.updateNSView`
    /// then replaced the whole page with that text after the push: the keys typed since the read left the screen and the caret jumped.
    /// Now nothing from the read is assigned to Swift's copy. The body range is written from the read and the range's ids pushed with the
    /// re-tag (`saveZoomedFootnoteBodyAndPushIds`); THEN only the page's mini-Notes tail is replaced, in one transaction
    /// (`window.FinalFinal.replaceZoomNotesTail`: the body and the caret are untouched, and the tail carries no ids, so the re-tag that ran
    /// before it reported none of it); then the state goes back to idle and Swift's copy takes the page's own text in one read
    /// (`adoptLiveEditorText`: assigned with nothing pushed back), because the page's content report of the tail change may have arrived
    /// while `contentState` was `.bibliographyUpdate` and been dropped. Returns whether the zoom still had its range (the caller scrolls
    /// to the new definition only then, as before).
    /// `thenScroll` (only when the zoom still had its range, as before) runs as soon as the state is idle, before the page read, so the
    /// caret's move into the new note (t-d337ab4d) is not held behind that read.
    @discardableResult
    func finishZoomedFootnoteInsertionRichText(
        _ blockSync: BlockSyncService, read: ZoomedFootnoteRead, miniNotes: String, projectId: String,
        thenScroll: @MainActor () async -> Void = {}
    ) async -> Bool {
        let ranged = zoomedBlockRange != nil
        if ranged { await saveZoomedFootnoteBodyAndPushIds(blockSync, read: read, projectId: projectId) }
        if await !blockSync.replaceZoomNotesTail(miniNotes) {
            DebugLog.alwaysPersisted("[ContentView] handleZoomedFootnoteInsertion: the page did not take the new mini-Notes tail")
        }
        contentState = .idle
        if ranged { await thenScroll() }
        await adoptLiveEditorText(blockSync: blockSync, why: "zoomed footnote insertion")
        return ranged
    }
}

extension BlockSyncService {
    /// Round 4c (fix B): replaces the zoomed page's mini-Notes tail with `miniNotes` (which holds the zoom-notes marker) in one transaction
    /// (web api-zoom-notes.ts). False when there is no page or it did not take it.
    func replaceZoomNotesTail(_ miniNotes: String) async -> Bool {
        guard let webView, let data = try? JSONEncoder().encode(miniNotes), let literal = String(data: data, encoding: .utf8) else {
            return false
        }
        return ((try? await evaluateJS("window.FinalFinal.replaceZoomNotesTail(\(literal))", in: webView)) as? Bool) ?? false
    }
}
