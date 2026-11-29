//
//  EditorViewState+ZoomAnchor.swift
//  final final
//
//  t-75d20927: the zoom's block range as a value that follows a re-spacing of the `sortOrder` numbers.
//
//  A zoom keeps the rows it shows as a `[start, end)` range of raw `sortOrder` numbers for as long as it lasts. A re-spacing of the
//  numbers (a long paste in Rich Text, a run of Enters: `ProjectDatabase.renumberSortOrdersIfCrowded`) would make those numbers pick
//  other rows, so the range is stored as an `AnchoredSortOrderRange`: the numbers plus the length of
//  `ProjectDatabase.sortOrderRenumberLog` when they were taken, carried through every re-spacing since when read.
//
//  The stored property `zoomedBlockRangeAnchor` stays in the class body (EditorViewState.swift: a stored property cannot live in an
//  extension). Everything else reads and writes `zoomedBlockRange`, below. The anchor itself is read only where a range is captured to be
//  used later and must still see the re-spacings committed in between: the lifecycle save's step 2 (`captureForLifecycle`) and
//  `applyZoomedRangeWrite`, which hand it to the write so it is translated inside the write's own transaction.
//

import Foundation

extension EditorViewState {
    /// Sort order boundaries for the zoomed block range: always the numbers the rows have NOW. Assigning one stamps it at the log's
    /// current length, so assign numbers just read from the database (a range from an older read would miss a re-spacing that
    /// committed in between).
    var zoomedBlockRange: (start: Double, end: Double?)? {
        get { zoomedBlockRangeAnchor?.current }
        set {
            zoomedBlockRangeAnchor = newValue.map { AnchoredSortOrderRange(range: $0, log: projectDatabase?.sortOrderRenumberLog) }
        }
    }

    /// t-ef12ff75: the `start` for a zoom range recomputed from the zoomed heading (`headingSortOrder`). That is the heading's own number,
    /// unless the current range was widened below it for blocks put above the heading while zoomed (`widenZoomedBlockRange`, which records
    /// those rows in `zoomFrontRowIds`): then it stays at the lowest row between the two, so the recompute does not drop those blocks from
    /// the next refilter. A heading or section break among them is fine when it is one of those recorded rows (a new block put above the
    /// zoomed heading can itself be a heading or a section break). It falls back to the heading's number when a section heading (or a
    /// section break) that is NOT one of them sits in that gap: then the heading moved since the range was taken (a drag of other sections
    /// while zoomed) and the old start belongs to other sections. It also falls back, and forgets the recorded rows, when nothing was
    /// widened or the widened start no longer applies. `allBlocks` are the project's rows, read just now.
    func zoomRangeStart(headingSortOrder: Double, allBlocks: [Block]) -> Double {
        guard let current = zoomedBlockRange?.start, current < headingSortOrder, !zoomFrontRowIds.isEmpty else {
            zoomFrontRowIds = []
            return headingSortOrder
        }
        let gap = allBlocks.filter { $0.sortOrder >= current && $0.sortOrder < headingSortOrder }
        let otherSection = gap.contains { ($0.isOutlineHeading || $0.isPseudoSection) && !zoomFrontRowIds.contains($0.id) }
        guard !otherSection else {
            zoomFrontRowIds = []
            return headingSortOrder
        }
        return gap.map(\.sortOrder).min() ?? headingSortOrder
    }

    /// `BlockSyncService.applyAndConfirm`'s one-line call: the writer's answer for `changes`, widening the range (below) only when the batch
    /// was applied (a refused or failed write made no row).
    func widenZoomedBlockRange(afterWrite outcome: WriterApplyOutcome, changes: BlockChanges, database: ProjectDatabase?) {
        guard case .applied(let result) = outcome, let database else { return }
        widenZoomedBlockRange(
            toCoverFrontInsertsOf: changes.inserts, idMapping: result.idMapping, database: database,
            fallbackOpeners: Set(result.zoomOpenerInsertIds))
    }

    /// t-ef12ff75: keeps a zoomed front insert inside the zoom range. A block the user puts ABOVE the zoomed heading (Return at the start of
    /// the heading, a paste above it) is saved as a row just before that heading (`BlockInsert.beforeBlockId`), so its `sortOrder` is below
    /// the range's `start` (the heading's). Everything that reads "the rows of the zoom" by that range (the rebuild of the zoomed content,
    /// the block-id push, the close's whole-document write while zoomed) would then leave the new row out: it would vanish from the page
    /// until zoom-out, and a close would write the zoomed text over the range while the old row stayed outside it, saving the text twice.
    /// So once the write has landed the range's `start` is lowered to the lowest such row. Called with the batch just written
    /// (`changes`) and its temp-to-permanent ids; does nothing for a batch with no zoomed front insert or when no zoom is showing.
    ///
    /// The rows of the run are also remembered (`zoomFrontRowIds`): the rows of this batch that name the zoomed heading, and the rest of a
    /// run chained after one of them (a paste above the heading; a Return at the end of a front block), including a later batch that
    /// chains after a remembered row by its real id. A recompute of the range (`zoomRangeStart`) then knows which headings between the
    /// lowered start and the zoomed heading are the zoom's own. Only the rows that name the heading lower the start: a row chained after a
    /// front row is above the zoomed heading by construction and never below the start.
    ///
    /// The row's number and the range are read within one length of the renumber log: a re-spacing that commits between the two reads would
    /// give them numbers of different ages, so the pair is read again.
    /// Review fix 4: `fallbackOpeners` are the temp ids the writer's zoomed fallback placed directly before the zoomed heading (F1, their
    /// anchor had no row); they count as openers too.
    func widenZoomedBlockRange(
        toCoverFrontInsertsOf inserts: [BlockInsert], idMapping: [String: String], database: ProjectDatabase,
        fallbackOpeners: Set<String> = []
    ) {
        guard zoomedBlockRangeAnchor != nil else { return }
        let run = zoomFrontRun(of: inserts, idMapping: idMapping, fallbackOpeners: fallbackOpeners)
        guard !run.openers.isEmpty || !run.followers.isEmpty else { return }
        zoomFrontRowIds.formUnion(run.openers + run.followers)
        guard !run.openers.isEmpty else { return }
        let log = database.sortOrderRenumberLog
        for _ in 0..<3 {
            let generation = log.generation
            let lowest = run.openers.compactMap { (try? database.fetchBlock(id: $0))?.sortOrder }.min()
            guard let lowest, let range = zoomedBlockRange else { return }
            guard log.generation == generation else { continue }
            if lowest < range.start {
                DebugLog.log(.zoom, "[ZoomRange] widened start \(range.start) -> \(lowest): a front insert landed above the zoomed heading")
                zoomedBlockRange = (start: lowest, end: range.end)
            }
            return
        }
    }

    /// The rows of `inserts` that are the zoomed view's front run, as the ids the write gave them (an insert the write did not make a row
    /// for is left out): `openers` name the zoomed heading's side (`beforeBlockId`, no `afterBlockId`, no `atDocumentStart`), `followers`
    /// are chained after an opener of this batch or after a row of `zoomFrontRowIds`. The inserts are walked in the batch's order, which
    /// is the order the editor chained them in.
    private func zoomFrontRun(
        of inserts: [BlockInsert], idMapping: [String: String], fallbackOpeners: Set<String> = []
    ) -> (openers: [String], followers: [String]) {
        var runTempIds = Set<String>()
        var openers: [String] = []
        var followers: [String] = []
        for insert in inserts {
            let namesHeading = (insert.afterBlockId == nil && insert.atDocumentStart != true && insert.beforeBlockId != nil)
                || fallbackOpeners.contains(insert.tempId)
            let followsRun = insert.afterBlockId.map { runTempIds.contains($0) || zoomFrontRowIds.contains($0) } ?? false
            guard namesHeading || followsRun else { continue }
            runTempIds.insert(insert.tempId)
            guard let rowId = idMapping[insert.tempId] else { continue }
            if namesHeading { openers.append(rowId) } else { followers.append(rowId) }
        }
        return (openers, followers)
    }
}
