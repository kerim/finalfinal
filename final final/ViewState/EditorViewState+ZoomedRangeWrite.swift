//
//  EditorViewState+ZoomedRangeWrite.swift
//  final final
//
//  Phase 5 job A8 (design: docs/architecture/write-queue-plan/phase5/a7-a10-design.md, section 2): the zoomed branch of
//  `flushContentToDatabase` (EditorViewState+Zoom.swift), pulled out unchanged so the queued zoomed write
//  (`MarkdownBlockWriter.writeZoomedNow`, MarkdownBlockWriter+ZoomedWrite.swift) runs exactly the same body inside its turn of the ordered
//  write queue. Today's direct flush still calls it (the legacy path, the lifecycle's synchronous safety net, the fallbacks).
//

import Foundation
import GRDB

extension EditorViewState {
    /// Writes the zoomed text `text` (anchors already stripped, mini-Notes still in it) over the rows of the zoom range: the mini-Notes back
    /// to the Notes, the range replaced (`replaceBlocksInRange`, the root pinned by position), the root resolved from what was written, the
    /// add-only `zoomedSectionIds` union, the range recomputed from where the written rows landed, and the lost-root recovery when no heading
    /// survived. Requires `zoomedBlockRange != nil` (the callers check it). Throws when a database call throws.
    func applyZoomedRangeWrite(text: String, db: ProjectDatabase, pid: String) throws {
        // The anchor, not its numbers: `replaceBlocksInRange` translates it inside its own write transaction (t-75d20927), after any
        // re-spacing the writer committed while this call waited for the database.
        guard let rangeAnchor = zoomedBlockRangeAnchor else { return }
        // Strip zoom notes once and reuse for both mini-Notes sync and content parsing.
        let stripResult = SectionSyncService.stripZoomNotes(from: text)
        if let miniNotes = stripResult.miniNotes, !miniNotes.isEmpty {
            sectionSyncService?.syncMiniNotesBackPublic(miniNotes, projectId: pid)
        }
        let contentToParse = stripResult.stripped

        // Metadata preserved atomically by replaceBlocksInRange inside its write transaction.
        let blocks = BlockParser.parse(
            markdown: contentToParse,
            projectId: pid,
            existingSectionMetadata: nil,
            notesHeaderName: try? db.fetchNotesHeadingTitle(projectId: pid)
        )
        DebugLog.log(.zoom, "[FLUSH] Input length=\(contentToParse.count), parsed \(blocks.count) blocks (zoomed)")

        // Zoomed: only replace blocks within the zoom range. `anchorHeadingId` pins the zoom ROOT by position (see
        // replaceBlocksInRange's doc comment) so a rename keeps its id/metadata instead of churning to a fresh parser id -- the root cause
        // of the rename-empties-sidebar bug this fixes.
        // The live rows are read in the same transaction (`afterReplace`): the range recomputed below takes its numbers from the very
        // transaction that replaced the old range, never from a later read a re-spacing could slip in front of.
        let replaced = try db.replaceBlocksInRangeCarrying(
            blocks,
            for: pid,
            rangeAnchor: rangeAnchor,
            anchorHeadingId: zoomedSectionId,
            remembered: markdownWriter.removedHeadings.items(for: pid)
        ) { database, _ in
            try Block.filter(Block.Columns.projectId == pid).order(Block.Columns.sortOrder).fetchAll(database)
        }
        // t-b097670d: the transaction has committed. The zoomed save shares the writer's memory of deleted headings: the items its new
        // headings took leave it, and the heading rows it deleted without a same-title partner are remembered. Straight after the call
        // and ABOVE the lost-root exit below, which is where an unbound zoom root's own row (no heading survived) is exactly what
        // `carry.removed` holds.
        let inserted = replaced.inserted
        let allBlocksAfterWrite = replaced.afterReplace
        markdownWriter.recordZoomedHeadingCarry(replaced.carry, projectId: pid)

        // Resolve the zoom root from `inserted` (the rows replaceBlocksInRange actually wrote), add-only: never remove an id from
        // zoomedSectionIds, only ever add to it (SectionSyncService pairs its own Section rows to zoomedSectionIds by array position --
        // removing an id can shift that pairing and corrupt unrelated section metadata; a dead id left behind is harmless because nothing
        // in the DB matches it). M9 (judge fix round): reads `inserted` directly instead of two redundant `fetchBlock(id:)` round trips.
        var resolvedRootId: String?
        // A § section's root is its section-break row (t-1a8f1b2b), bound by position like a heading (`resolveAnchorHeading`).
        if let currentId = zoomedSectionId,
           inserted.contains(where: { $0.id == currentId && ($0.blockType == .heading || $0.isPseudoSection) }) {
            // Common case, now including a rename: the anchor bound successfully in replaceBlocksInRange, so the root kept its own id.
            resolvedRootId = currentId
        } else if let fallbackHeading = inserted.first(where: {
            $0.blockType == .heading && !$0.isNotes && !$0.isBibliography
        }) {
            // The anchor declined to bind (its heading line was removed entirely, or this was a demotion colliding with another real
            // heading's title -- see resolveAnchorHeading). Fall back to the first surviving, non-managed heading actually inserted.
            resolvedRootId = fallbackHeading.id
            zoomedSectionId = fallbackHeading.id
        }

        guard let resolvedRootId else {
            // No heading survived at all: the zoom root's own line was deleted and it had no children to fall back to. Do NOT clear
            // zoomedSectionId/zoomedSectionIds here -- that was the original data-loss bug (clearing zoom state immediately left a window
            // where a later Markdown-mode full-document reparse could race in and overwrite the rest of the document, since those reparse
            // paths gate on zoomedSectionId == nil). Only the range clears; the same teardown a real zoom-out uses restores the full
            // document and then clears the rest of the zoom state safely.
            zoomedBlockRange = nil
            blockReparseTask?.cancel()
            blockReparseTask = nil
            // Episode token (M3, judge fix round): lets clearZoomRestoringEditor tell apart "the episode it was spawned for" from a later
            // zoom-in/zoom-out/project-switch that already resolved this by the time it wakes up.
            zoomEpoch += 1
            Task { @MainActor [weak self] in
                await self?.clearZoomRestoringEditor()
            }
            return
        }

        // Add-only: fold in every inserted outline heading/pseudo-section (new sections created while zoomed, plus the resolved root
        // itself) without ever removing a prior id.
        let newSectionIds = inserted
            .filter { ($0.isOutlineHeading || $0.isPseudoSection) && !$0.isNotes && !$0.isBibliography }
            .map { $0.id }
        zoomedSectionIds = (zoomedSectionIds ?? []).union(newSectionIds)

        // Recalculate zoomedBlockRange from where the WRITTEN blocks actually landed -- M2 fix (judge round): the old
        // `newStart + Double(blocks.count)` assumed the resolved root was the FIRST written block (false on the fallback path) and that
        // `blocks.count` equals the number of rows actually inserted (false whenever handleMachineManagedBlock skips or merges a row) --
        // both together let the range overshoot its real end, so the NEXT flush would delete the following section's heading. Re-fetches
        // every inserted row's LIVE, post-renumberSortOrders position instead of trusting `inserted`'s own sortOrder fields.
        let insertedIds = Set(inserted.map { $0.id })
        let insertedLive = allBlocksAfterWrite.filter { insertedIds.contains($0.id) }
        let insertedLiveSortOrders = insertedLive.map { $0.sortOrder }
        if let rootSortOrder = allBlocksAfterWrite.first(where: { $0.id == resolvedRootId })?.sortOrder,
           let lowestInsertedSort = insertedLiveSortOrders.min(),
           let maxInsertedSort = insertedLiveSortOrders.max() {
            let blockAtEnd = allBlocksAfterWrite.first { $0.sortOrder > maxInsertedSort }
            // t-ef12ff75 (round 3): the start is the lowest row WRITTEN, which is the root's own number only when the text begins at the
            // root. The page's text can begin with blocks above the root (a zoomed front insert: Return at the start of the zoomed
            // heading, then typing), and this write has just given those rows new numbers and ids. A start at the root's number would
            // leave them outside the range: the block-id push that follows a zoomed flush (`flushLiveContentToDatabase`) would then
            // start its id list at the heading while the page's first block is that front block (ALIGNMENT MISMATCH, ids withheld), and
            // the next zoomed write would save the same front text a second time inside the range, doubling the block.
            let newStart = min(rootSortOrder, lowestInsertedSort)
            zoomedBlockRange = (start: newStart, end: blockAtEnd?.sortOrder)
            // The rows above the root are the zoom's own front rows, and they have fresh ids now: `zoomRangeStart` (a recompute of the
            // range from the heading) must keep the start on exactly these, not on the ids the write just deleted.
            zoomFrontRowIds = Set(insertedLive.filter { $0.sortOrder < rootSortOrder }.map(\.id))
        }
    }
}
