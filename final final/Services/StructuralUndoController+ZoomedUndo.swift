//
//  StructuralUndoController+ZoomedUndo.swift
//  final final
//
//  Undo across a zoom (docs/architecture/unified-undo.md, "Undo across a zoom"; board: the drag made while zoomed, then Cmd-Z).
//
//  TWO THINGS, one file, because both exist for the one entry kind that can be made while the editor is zoomed: the sidebar drag
//  (`.allowWhileZoomed`; every other structural command refuses or zooms out first, and a zoom IN wipes the timeline).
//
//  1. CMD-Z / CMD-SHIFT-Z WHILE STAYING ZOOMED. `performUndo` and `performRedo` used to zoom out first: the whole-project restore
//     (`SnapshotService.restoreEntireProject`) gives the rows new ids, so `zoomedSectionId`, `zoomedSectionIds` and `zoomedBlockRange`
//     would name rows that no longer exist. The press now keeps the chapter zoomed instead:
//       - BEFORE anything changes, `zoomedHeadingKeyForPress` works out whether the zoomed heading can be found again afterwards: by
//         level, text and occurrence (which of the equal headings it is, in document order), in the rows now and in the rows the restore
//         will write (the snapshot's, read once as the plan and its count passed to the press). A different number of equal headings
//         there makes the press zoom out first, as before. A drag that moves one of two equal headings past the other leaves the
//         occurrence pointing at the twin (the zoom stays on the twin chapter; nothing is lost).
//       - The page swaps its ZOOMED saved state in (`performStructuralSwap(opId, dir, true)`: the third argument keeps the scroll
//         position instead of scrolling the caret into view), the database is restored from the snapshot as always, and
//         `settleAfterDBRestoreZoomed` points the zoom state at the restored heading, rebuilds the zoomed chapter from the restored rows
//         exactly as a zoom in does (`pushZoomedPostOpContent`, the push the zoomed drag itself uses) and lets the page rebaseline.
//         No `scrollCursorToCenter`: the chapter stays where it was.
//       - The whole press holds the zoom state still: an Exit Zoom pressed meanwhile is held (`TransitionHoldState.zoomedUndoPresses`,
//         raised in `handleStructuralRequest` before the press waits at the gate), so the heading key can never be applied to a zoom state
//         that changed under it.
//
//  2. THE ENTRY CARRIED ACROSS A ZOOM OUT. A zoom out used to wipe the timeline, so a drag made zoomed could not be undone after leaving
//     the zoom. Now `UnifiedUndoService.carryAcrossZoomOut` keeps the entries on top of the two stacks and the zoom-out's own page swap
//     re-anchors the ones whose saved copy still equals the outgoing document (web `swapTransition`, given the ids as an argument). A
//     carried entry's saved editor states are ZOOMED ones, which must never be swapped into the whole-book editor, so:
//       - Rich Text: the page answers `noCheckpoint` (`zoomCarried`), and the existing slow route puts the snapshot's document in with the
//         whole replace (`queuedSnapshotUndo`, "noCheckpoint -- whole replace from the snapshot");
//       - Markdown: `markdownQueuedSnapshotUndo` hands a carried entry to the OLD body (it regenerates the text from the rows and reads no
//         saved state).
//     Neither road knows the entry's equality anchors afterwards (the replace runs under a fresh id; the old body swaps nothing), so
//     after the press `reanchorCarriedEntryAfterPress` points them at the document that is now on screen, through the page calls that
//     exist for exactly that: `beginStructuralOp` + `finalizeStructuralOpPostOpDoc` after an undo (the entry becomes a normal one whose
//     saved state is the whole pre-operation document, and its redo anchor is the live document), `finalizeStructuralOpPostOpDoc` after a
//     redo (its undo anchor is the live document).
//

import Foundation

extension StructuralUndoController {
    /// What identifies the zoomed heading across a restore that gives every row a new id: its level, its text, and WHICH heading with that
    /// level and text it is (the nth in document order, counting from 0: two chapters may both be "Introduction"). `restoredCount` is how
    /// many such headings the rows the restore will write hold: read ONCE, from the snapshot's plan, before the press changes anything, and
    /// passed to the press, whose settle checks the restored rows against it instead of reading the snapshot again.
    struct ZoomedHeadingKey: Equatable {
        let level: Int
        let text: String
        let occurrence: Int
        let restoredCount: Int
    }

    // MARK: - The key

    /// The ids of the heading rows of `rows` with this level and text, in document order.
    static func headingIds(level: Int, text: String, in rows: [Block]) -> [String] {
        rows.filter { $0.blockType == .heading && $0.headingLevel == level && $0.textContent == text }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.id)
    }

    /// Where the heading row `id` stands among the equal headings of `rows`: its level and text, which one it is (from 0, in document
    /// order) and how many equal headings `rows` hold.
    struct HeadingIdentity {
        let level: Int
        let text: String
        let occurrence: Int
        let count: Int
    }

    /// The identity of the heading row `id` in `rows`; nil when `id` is not a heading row of `rows`.
    static func headingIdentity(of id: String, in rows: [Block]) -> HeadingIdentity? {
        guard let row = rows.first(where: { $0.id == id }), row.blockType == .heading, let level = row.headingLevel else { return nil }
        let equal = headingIds(level: level, text: row.textContent, in: rows)
        guard let occurrence = equal.firstIndex(of: id) else { return nil }
        return HeadingIdentity(level: level, text: row.textContent, occurrence: occurrence, count: equal.count)
    }

    /// Whether this press can keep the editor zoomed, decided BEFORE anything changes: the zoomed heading's identity in the rows now and
    /// the same number of equal headings in the rows the restore from `snapshotId` will write (read here, once, as the plan: the count goes
    /// to the press in the key). Nil (logged): the press zooms out first, as it always did (the caller does that), because the heading
    /// could not be found again afterwards. A drag that moves one of two equal headings past the other leaves the occurrence number pointing
    /// at the twin: the zoom then stays on the twin chapter (nothing is lost; the database is restored whole). `kind` names the direction
    /// only for the log line the snapshot read writes.
    func zoomedHeadingKeyForPress(snapshotId: String, kind: EditorFirstOpKind, db: ProjectDatabase, pid: String) -> ZoomedHeadingKey? {
        guard let editorState, let zoomedId = editorState.zoomedSectionId,
              let current = try? db.fetchBlocks(projectId: pid),
              let identity = Self.headingIdentity(of: zoomedId, in: current) else {
            DebugLog.log(.undo, "[StructuralUndoController] zoomed press: the zoomed heading is not a heading row -- zooming out first")
            return nil
        }
        guard let plan = readSwapPlan(snapshotId: snapshotId, kind: kind, database: db, projectId: pid) else { return nil }
        let restored = Self.headingIds(level: identity.level, text: identity.text, in: plan.rows)
        guard restored.count == identity.count, identity.occurrence < restored.count else {
            DebugLog.log(
                .undo, "[StructuralUndoController] zoomed press: the restored rows hold a different number of equal headings -- zooming out first")
            return nil
        }
        return ZoomedHeadingKey(level: identity.level, text: identity.text, occurrence: identity.occurrence, restoredCount: restored.count)
    }

    // MARK: - The settle

    /// The zoomed counterpart of `settleAfterDBRestore`, for a press that kept the editor zoomed: the zoom state is pointed at the
    /// restored heading (found by `key`), the zoomed chapter is rebuilt from the restored rows and pushed (`pushZoomedPostOpContent`: the
    /// range, the descendant ids and the content are recomputed, only the zoomed rows go to the page, the diff push keeps the scroll), and
    /// Rich Text then lets the page rebaseline block-sync (`finishStructuralSwapSettle`; the page's swap paused it). Returns false when the
    /// heading cannot be found or the push failed; the database has been restored by then, so the caller answers `.failed`.
    func settleAfterDBRestoreZoomed(db: ProjectDatabase, pid: String, key: ZoomedHeadingKey, trace: StructTrace) async -> Bool {
        guard let editorState else { return false }
        // `getDescendantIds` reads `sections`, which still holds the ids from before the restore. One outline reading brings them up to date.
        await editorState.refreshSectionsAwaiting()
        // The editor must still be zoomed (the hold keeps an Exit Zoom out of the press; re-checked here all the same).
        guard editorState.zoomedSectionId != nil else {
            DebugLog.log(.undo, "[StructuralUndoController] settleAfterDBRestoreZoomed: the editor is not zoomed any more -- failing the settle")
            await resumeSyncAfterFailedZoomedSettle()
            return false
        }
        let restoredIds = ((try? db.fetchBlocks(projectId: pid)).map { Self.headingIds(level: key.level, text: key.text, in: $0) }) ?? []
        guard restoredIds.count == key.restoredCount, key.occurrence < restoredIds.count else {
            DebugLog.log(.undo, "[StructuralUndoController] settleAfterDBRestoreZoomed: the zoomed heading is not in the restored rows")
            await resumeSyncAfterFailedZoomedSettle()
            return false
        }
        editorState.zoomedSectionId = restoredIds[key.occurrence]
        editorState.zoomFrontRowIds = []
        guard await pushZoomedPostOpContent(db: db, pid: pid, trace: trace) else {
            DebugLog.log(.undo, "[StructuralUndoController] settleAfterDBRestoreZoomed: the zoomed chapter could not be pushed")
            await resumeSyncAfterFailedZoomedSettle()
            return false
        }
        var settleOk = true
        if editorState.editorMode == .wysiwyg {
            settleOk = await evalBool("window.FinalFinal.finishStructuralSwapSettle()")
            if !settleOk {
                DebugLog.log(
                    .undo,
                    "[StructuralUndoController] settleAfterDBRestoreZoomed: finishStructuralSwapSettle failed -- block-sync may still be paused")
            }
        }
        // 3c/3d of the whole-book settle: the content mirrors were set by the push; the section sync forgets its tracking.
        sectionSyncService?.cancelPendingSync()
        sectionSyncService?.resetSyncTracking()
        return settleOk
    }

    /// A failed zoomed settle must not leave block-sync paused (the page's swap paused it): resumed, as the whole-book settle does.
    private func resumeSyncAfterFailedZoomedSettle() async {
        if editorState?.editorMode == .wysiwyg { _ = await evalBool("window.FinalFinal.finishStructuralSwapSettle()") }
    }

    // MARK: - A carried entry

    /// Remembers the entries a user zoom out carried (`ContentView.settleZoomOutCarry`) and forgets the ones no longer on either stack.
    func noteCarriedAcrossZoom(_ ids: [UUID]) {
        zoomCarriedOpIds.formUnion(ids)
        guard let unifiedUndoService else { return }
        let live = Set(unifiedUndoService.undoStack.map(\.id) + unifiedUndoService.redoStack.map(\.id))
        zoomCarriedOpIds.formIntersection(live)
        zoomCarriedUndoAnchored.formIntersection(live)
    }

    /// After the undo or redo of an entry a zoom out carried: points the page's saved copies at the document that is on screen now (see
    /// the file header, item 2). Called on the two roads that do not swap the entry's own saved state: the queued route after a
    /// `noCheckpoint` whole replace, and the old body. A failure is logged and changes nothing the user can see: the entry then simply
    /// does not route the next press (the editor falls back to its own text undo), which is the fail-safe the routing is built on.
    ///
    /// The entry LEAVES `zoomCarriedOpIds` once it is a normal one again, so that these two roads are taken only while it is not. In Rich
    /// Text that is after a redo that follows an undo's re-anchor (`zoomCarriedUndoAnchored`): the undo's `beginStructuralOp` gave it a real
    /// saved state (the whole pre-operation document), the redo's `finalizeStructuralOpPostOpDoc` set its undo anchor, and from the next undo
    /// on it takes the ordinary swap, which captures the redo checkpoint that the ordinary redo then uses (nothing re-anchors it again and so
    /// overwrites that checkpoint). A Markdown entry never leaves: its redo (`swapRedoFromSavedCopy`) applies `postOpDoc`, which after the
    /// undo's re-anchor is the pre-operation document, so it stays on the old body for good.
    func reanchorCarriedEntryAfterPress(opId: UUID, direction: UndoDirection) async {
        guard zoomCarriedOpIds.contains(opId) else { return }
        let id = opId.uuidString
        let script: String
        switch direction {
        case .undo:
            // The entry becomes a normal one: saved state = the whole pre-operation document now on screen, anchors = that document.
            script = "window.FinalFinal.beginStructuralOp('\(id)') && window.FinalFinal.finalizeStructuralOpPostOpDoc('\(id)')"
        case .redo:
            // Its pre-operation anchor and saved state stay (they describe the document the undo put on screen); the undo anchor is now.
            script = "window.FinalFinal.finalizeStructuralOpPostOpDoc('\(id)')"
        }
        guard await evalBool(script) else {
            DebugLog.log(.undo, "[StructuralUndoController] reanchorCarriedEntryAfterPress \(direction): the page could not re-anchor \(opId)")
            return
        }
        DebugLog.log(.undo, "[StructuralUndoController] reanchorCarriedEntryAfterPress \(direction): \(opId) re-anchored to the live document")
        switch direction {
        case .undo:
            zoomCarriedUndoAnchored.insert(opId)
        case .redo:
            if zoomCarriedUndoAnchored.contains(opId), editorState?.editorMode == .wysiwyg {
                zoomCarriedOpIds.remove(opId)
                zoomCarriedUndoAnchored.remove(opId)
            }
        }
    }
}
