//
//  StructuralUndoController+ZoomedPush.swift
//  final final
//
//  t-8dc76a0b: step 7 of the shared audited sequence (`performStructuralOp`, StructuralUndoController.swift) for a ZOOMED editor, and the
//  tail it shares with the whole-document push. Only the sidebar drag (`.allowWhileZoomed`) reaches step 7 zoomed. Pure move out of
//  StructuralUndoController.swift (file-length limit); the two functions lost their `private` so the sequence can still call them.
//

import Foundation

extension StructuralUndoController {
    /// t-8dc76a0b: step 7's push for a ZOOMED editor. The old push (the whole book, `fetchFullBlocksWithIds`) put every chapter into an
    /// editor that shows one and left `zoomedBlockRange` at the numbers from before the reorder: `reorderAllBlocks` renumbers every row
    /// 1, 2, 3... without logging it (`SortOrderRenumberLog` only translates order-keeping re-spacings), so the stored range named other
    /// rows and the next zoomed save, or the zoom out's own flush, wrote the chapter, or the whole book, over them (a chapter twice, a
    /// stray Notes row). Here the zoomed chapter is rebuilt from the rows exactly as the zoom in builds it (`buildZoomInTarget`, with the
    /// mode the zoom in used), the descendant ids and the range are recomputed from the new row order, and only the zoomed rows are pushed.
    ///
    /// Rich Text: the plain zoom push (`zoomMode`, no managed ids; the zoomed text holds no Bibliography or Notes, only the mini-Notes).
    /// `detectPausedEdits` stays on as in the whole-document push. Markdown: the zoom-in text (section anchors injected) is pushed
    /// directly, as the Source branch of the whole-document push does, and the per-block writer is told what the page now holds
    /// (`noteLoaded`, as the carried zoom in does; the direct push bypasses `CodeMirrorCoordinator.setContent`, which would). Both modes
    /// leave `content` as the plain zoomed text, as a zoom in does, and tell the Rich Text coordinator what was pushed
    /// (`.blockSyncDidPushContent`: `setContentWithBlockIds` posts it itself; the Markdown branch posts it here with the plain text, as
    /// the whole-document Source branch posts its plain markdown). Returns false, nothing pushed, when the zoomed chapter cannot be
    /// rebuilt (its heading row is gone or the rows cannot be read).
    func pushZoomedPostOpContent(db: ProjectDatabase, pid: String, trace: StructTrace) async -> Bool {
        guard let editorState, let zoomedId = editorState.zoomedSectionId else { return false }
        guard let target = try? editorState.buildZoomInTarget(sectionId: zoomedId, mode: editorState.zoomedMode, db: db, pid: pid) else {
            DebugLog.log(
                .undo,
                "[StructuralUndoController] pushZoomedPostOpContent: the zoomed chapter could not be rebuilt from the rows -- not pushing"
            )
            return false
        }
        let document = target.document
        // The range and the text in the same synchronous stretch: a zoomed write that reads `content` finds the new range with it.
        editorState.zoomedSectionIds = target.descendantIds
        editorState.zoomedBlockRange = target.range
        editorState.content = document.markdown
        footnoteSyncService?.noteSwiftCopyReplaced()   // round 3: Swift's copy replaced; the footnote service forgets its posted text
        editorState.pendingImageMeta = document.imageMeta
        editorState.isResettingContent = true
        if editorState.editorMode == .wysiwyg {
            trace.log("before zoomed setContentWithBlockIds push")
            await blockSyncService?.setContentWithBlockIds(
                markdown: document.markdown, blockIds: document.blockIds, imageMeta: document.imageMeta,
                detectPausedEdits: true, expectedBlocks: document.expected, zoomMode: true
            )
            trace.log("after zoomed setContentWithBlockIds push")
        } else {
            // The same reasons as the whole-document Source branch (see there): CodeMirror's live document must hold the post-op text
            // before `finalizeStructuralOpPostOpDoc` captures `postOpDoc`, and the push must be honoured unconditionally.
            let pushedText = editorState.markdownZoomInText(target)
            editorState.forcedPushGeneration += 1
            editorState.sourceContent = pushedText
            trace.log("before zoomed Source-mode setContent push")
            guard await evalBoolCoercingVoidCall("window.FinalFinal.setContent(`\(pushedText.escapedForJSTemplateLiteral)`)") else {
                DebugLog.log(
                    .undo,
                    """
                    [StructuralUndoController] pushZoomedPostOpContent: Source-mode setContent push failed -- not recording \
                    a structural entry with a stale postOpDoc
                    """
                )
                editorState.isResettingContent = false
                return false
            }
            trace.log("after zoomed Source-mode setContent push")
            editorState.markdownWriter.noteLoaded(text: pushedText, pid: pid)
            NotificationCenter.default.post(
                name: .blockSyncDidPushContent, object: nil, userInfo: ["markdown": document.markdown]
            )
        }
        editorState.isResettingContent = false
        return true
    }

    /// The tail of step 7, shared by the whole-document and the zoomed push (`pushPostOpContentAndFinalize`): reconcile annotations, then
    /// have JS capture `postOpDoc`. Returns false (no entry recorded) when the capture fails.
    func reconcileAnnotationsAndFinalizePostOp(opId: UUID, trace: StructTrace) async -> Bool {
        guard let editorState else { return false }

        // Must-fix 5 (round-5 review): reconcile annotations here too, mirroring
        // performUndo/performRedo's step 4 call. Every op that mutates document content can
        // shift annotation charOffsets the way an undo/redo restore does -- AnnotationSyncService
        // reconciles by regex position against document text with no FK, so a stale charOffset
        // left over from before this op would make a later panel toggle rewrite the wrong text.
        // Runs after editorState.content is set to the post-op markdown (above) and after the
        // content push has landed, matching the undo/redo path's timing.
        await annotationSyncService?.syncNow(editorState.content)
        spy("annotationSync")

        guard await evalBool("window.FinalFinal.finalizeStructuralOpPostOpDoc('\(opId.uuidString)')") else {
            // Must-fix 3 (round-5 review): checked, not discarded. A view-gone or
            // registry-gone failure here leaves the JS-side entry's postOpDoc stuck at its
            // preOpDoc placeholder (set in beginStructuralOp) -- the entry is dead-on-arrival
            // (equality can never match the real post-op doc) or, worse, coincidentally
            // matches some OTHER doc state -- yet the op would still report success and
            // record it. Treat it as an op failure like every other failure point in this
            // method: don't record the entry.
            DebugLog.log(
                .undo,
                """
                [StructuralUndoController] finalizeStructuralOpPostOpDoc failed for \(opId) -- entry would be dead-on-arrival \
                (postOpDoc stuck at preOp placeholder); not recording it
                """
            )
            return false
        }
        spy("finalizeStructuralOpPostOpDoc")
        trace.log("after finalizeStructuralOpPostOpDoc")
        return true
    }

    /// Step 7c of the shared audited sequence (moved out of `performStructuralOp`, where the long comment before the call explains it):
    /// reconcile the `section` table against the post-op content. Skipped while the editor is zoomed (the text is a subset: t-8dc76a0b,
    /// see the comment in the zoomed branch), after a project switch mid-sequence (cross-project write risk) and without a section sync
    /// service. The skips are logged, not silent.
    func resyncSectionTableAtStep7c(editorState: EditorViewState) async {
        if let sectionSyncService {
            if editorState.zoomedSectionId != nil {
                // t-8dc76a0b: a zoomed reorder pushed only the zoomed chapter (`pushZoomedPostOpContent`), so `editorState.content` holds a
                // subset of the headings, and `syncNow` reconciles whatever it is given against EVERY `section` row: its delete sweep
                // would remove the rows of the chapters that are not in the text (their status, tags and word goals with them).
                // Skipping it is right. The zoomed sync (`syncZoomedSections`, reached through `contentChanged(zoomedIds:)`) is the one
                // that handles a subset. Nothing else brings the `section` table into the new order meanwhile: the drag's caller does
                // run `persistReorderedBlocks_legacySections` afterwards, but it WRITES NOTHING (it updates `section` rows by the
                // sidebar cards' block ids, which the table never holds; ContentView+SectionManagement.swift, the comment on
                // `dispatchSectionReorder`). So the `section` table keeps its pre-drag order until the zoom-out's own reconcile of the whole
                // book (on the board: nothing here proves that reconcile runs on every zoom-out route).
                DebugLog.log(
                    .undo,
                    """
                    [StructuralUndoController] performStructuralOp: zoomed -- skipping step 7c's section-table resync (the text is a \
                    subset)
                    """
                )
            } else if DocumentManager.shared.projectId == editorState.currentProjectId {
                await sectionSyncService.syncNow(editorState.content)
                spy("resyncSectionTable")
            } else {
                DebugLog.log(
                    .undo,
                    """
                    [StructuralUndoController] performStructuralOp: project switched mid-sequence -- skipping step 7c's \
                    section-table resync (cross-project write risk)
                    """
                )
            }
        } else {
            DebugLog.log(
                .undo,
                """
                [StructuralUndoController] performStructuralOp: sectionSyncService is nil -- skipping step 7c's section-table \
                resync
                """
            )
        }
    }
}
