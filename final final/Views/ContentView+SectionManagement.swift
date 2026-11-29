//
//  ContentView+SectionManagement.swift
//  final final
//
//  Section management: scrolling, updating, reordering, and promotion logic.
//

import SwiftUI

extension ContentView {
    /// Where CodeMirror should scroll to for the section `sectionId`, read from the page's own text: the UTF-16 offset of the section's
    /// anchor `<!-- @sid:ID -->` (CodeMirror positions are UTF-16 code units, not Swift Characters; a character outside the BMP
    /// before the anchor counts 2). nil when the text has no such anchor (the caller falls back to the rows).
    static func markdownScrollOffset(forSectionId sectionId: String, inSourceText text: String) -> Int? {
        let range = (text as NSString).range(of: "<!-- @sid:\(sectionId) -->")
        return range.location == NSNotFound ? nil : range.location
    }

    /// The Markdown scroll target for a section card. The live page text (`sourceContent`: what the page holds, anchors included; a
    /// structural click adopts it in its own turn) is the truth about where a section is NOW, while the rows can still be in the old order
    /// for the second or two a queued reorder or delete job needs. The rows' arithmetic (`rowsOffset`) is the fallback for a text without
    /// the section's anchor.
    static func markdownScrollTarget(forSectionId sectionId: String, sourceContent: String, rowsOffset: () -> Int?) -> Int? {
        markdownScrollOffset(forSectionId: sectionId, inSourceText: sourceContent) ?? rowsOffset()
    }

    func scrollToSection(_ cardId: String) {
        if editorState.editorMode == .wysiwyg {
            // Milkdown: use block-ID-based scrolling (character offsets are wrong
            // when atom nodes like figures are present — nodeSize=1 vs markdown length).
            // Feedback round 3, item B: through the one Outline card lookup (a stale § card is found again).
            editorState.scrollToOutlineCard(cardId)
            return
        }
        let sectionId = editorState.resolveOutlineCardId(cardId) ?? cardId
        if let offset = Self.markdownScrollTarget(
            forSectionId: sectionId, sourceContent: editorState.sourceContent,
            rowsOffset: { rowsBasedMarkdownScrollOffset(for: sectionId) }
        ) {
            editorState.scrollTo(offset: offset)
        }
    }

    /// The offset of a section in the text assembled from the database rows (the CodeMirror text before the first structural click).
    private func rowsBasedMarkdownScrollOffset(for sectionId: String) -> Int? {
        // CodeMirror: character offsets map correctly to positions
        guard let db = documentManager.projectDatabase,
              let pid = documentManager.projectId else { return nil }

        do {
            let allBlocks = try db.fetchBlocks(projectId: pid)
            let blocks: [Block]
            if let zoomedIds = editorState.zoomedSectionIds {
                blocks = filterBlocksForZoom(allBlocks, zoomedIds: zoomedIds,
                                             zoomedBlockRange: editorState.zoomedBlockRange)
            } else {
                blocks = allBlocks
            }
            // MUST stay in sync with BlockParser.assembleMarkdown filtering
            let nonEmpty = blocks.sorted { $0.sortOrder < $1.sortOrder }
                .filter { !BlockParser.isEmptyFragment($0.markdownFragment) }
            var offset = 0
            for block in nonEmpty {
                if block.id == sectionId {
                    break
                }
                // In CodeMirror sourceContent, heading blocks are prefixed with
                // section anchors: <!-- @sid:UUID -->
                // These add characters not counted in markdownFragment
                if block.blockType == .heading {
                    // "<!-- @sid:" (10) + id + " -->" (4) = 14 + id.count
                    offset += 14 + block.id.count
                }
                offset += block.markdownFragment.count
                offset += 2  // Account for "\n\n" separator in assembleMarkdown
            }
            return offset
        } catch {
            DebugLog.log(.outline, "[ContentView] Error computing scroll offset: \(error)")
            return nil
        }
    }

    func updateSection(_ section: SectionViewModel) {
        // Barrier (see docs/architecture/unified-undo.md's Barriers section, hazard H8;
        // Decision 2 of the Phase 3 review round): section metadata (status/tags/wordGoal)
        // lives on the block row, not in the document text the unified-undo routing guard
        // compares -- a
        // metadata-only edit leaves that equality check satisfied, so without this a
        // structural undo would silently fire and wipe the edit along with reverting the
        // structural op. Invalidate the whole timeline rather than trying to special-case
        // "does this specific entry's snapshot predate this edit" -- the same fail-safe
        // posture every other H8 barrier in the plan's hazard catalog uses.
        //
        // EXCEPT when this call is an ECHO of a DB-driven section refresh rather than a
        // genuine user edit (review round MF-1, REWRITTEN in the round-4 pass per the judge's
        // finding): `mergeSections` mutates existing `SectionViewModel`s IN PLACE, so
        // `refreshSections()` at the end of every
        // performSectionRestoreReplace/performUndo/performRedo -- landing a restored/undone
        // snapshot's (routinely different) section status -- fires the SAME
        // `.onChange(of: section.status)` → `onSectionUpdated` path a real user edit would.
        // Without a guard, a structural op's own refresh would invalidate the very undo entry
        // it just recorded, degrading structural undo to a silent no-op.
        //
        // The ORIGINAL guard here was a flag (`EditorViewState.isRefreshingSections`, set
        // before the DB-driven merge and cleared a runloop turn later via
        // `DispatchQueue.main.async`) resting on an unverified assumption about exactly when
        // SwiftUI's `.onChange` fires relative to that queued clear -- a reviewer traced that
        // it could fail in EITHER direction (the flag still up when a genuine concurrent user
        // edit's `.onChange` fires, wrongly suppressing it; or already cleared before the
        // refresh's own `.onChange` fires, letting the original self-wipe bug back in), and
        // neither direction is verifiable by a unit test, since none of them construct a real
        // SwiftUI view hierarchy where `.onChange` timing could actually be observed.
        //
        // Replaced with a decidable check instead: compare the incoming section's
        // status/tags/wordGoal/goalType/aggregateGoal/aggregateGoalType against the block row
        // CURRENTLY persisted in the DB. They come out equal, field for field, exactly when
        // this call is an echo of a value the DB already holds (a DB-driven refresh handing
        // back what it just read); a genuine user edit is, by construction, changing at least
        // one of these fields, so the comparison is false and the barrier fires. No flag, no
        // runloop timing assumption, and it's directly unit-testable (unlike the flag it
        // replaces).
        guard let db = documentManager.projectDatabase else { return }
        let metadataUnchanged: Bool = {
            guard let existing = try? db.fetchBlock(id: section.id) else {
                // Can't determine whether this is an echo -- fail safe like every other H8
                // barrier and treat it as a real change.
                return false
            }
            return (existing.status ?? .writing) == section.status
                && (existing.tags ?? []) == section.tags
                && existing.wordGoal == section.wordGoal
                && existing.goalType == section.goalType
                && existing.aggregateGoal == section.aggregateGoal
                && existing.aggregateGoalType == section.aggregateGoalType
        }()
        if !metadataUnchanged {
            unifiedUndoService.invalidateAll(reason: "section metadata edited (status/tags/wordGoal)")
        }

        // Save all section metadata in a single atomic transaction, so the outline snapshot the commit
        // triggers never reads a half-written edit and resets the other fields.
        let statusValue = section.status == .final_ ? "final" : section.status.rawValue
        let tagsString: String? = {
            let data = try? JSONEncoder().encode(section.tags)
            return data.flatMap { String(data: $0, encoding: .utf8) }
        }()
        Task {
            do {
                try db.write { dbConn in
                    try dbConn.execute(
                        sql: """
                            UPDATE block SET
                                status = ?, wordGoal = ?, goalType = ?,
                                aggregateGoal = ?, aggregateGoalType = ?,
                                tags = ?, updatedAt = ?
                            WHERE id = ?
                            """,
                        arguments: [
                            statusValue, section.wordGoal, section.goalType.rawValue,
                            section.aggregateGoal, section.aggregateGoalType.rawValue,
                            tagsString, Date(), section.id
                        ]
                    )
                }
            } catch {
                DebugLog.log(.outline, "[ContentView] Error saving section metadata: \(error.localizedDescription)")
            }
        }
    }

    func reorderSection(_ request: SectionReorderRequest) {
        // Round M1 measurement (MdSpeed.swift): in Markdown mode the drop is the drag's click. The timeline begins here, so every
        // `md-speed drag ...` span reads its `+timeline=` offset from the drop. Silent unless tracing is on.
        if editorState.editorMode == .source {
            StructuralTrace.beginOp(label: "sectionReorder")
            MdSpeed.mark("drop-received")
        }
        sectionSyncService.cancelPendingSync()

        // The 3 validation guards (newParentId == sectionId; section not found;
        // targetSectionId == sectionId) live in SectionReorderPlanner.plan, which distinguishes
        // a genuine failure (`.failed`) from a benign self-drop no-op (`.noOp` -- see
        // `SectionReorderPlanner.PlanResult`'s doc comment). A 4th early return,
        // planSingleSection's own internal re-find-after-promotion guard, lives inside
        // planSingleSection itself rather than in plan(), but surfaces here as `.failed` too.
        //
        // Fix (review round): this early return previously left `sectionReorderRetryAttempted`
        // untouched and produced no toast/alert at all -- two bugs:
        // (1) it left `sectionReorderRetryAttempted` stuck `true`, silently poisoning the NEXT,
        // unrelated drag's first refusal into being misread as a second strike and giving up
        // instead of retrying; (2) it is itself a genuine "drag-reorder bailed out" case (§4.3)
        // that was completely silent -- the literal bug this task exists to fix.
        //
        // Fix (acceptance round): that same toast was firing on `.noOp` too -- dropping a
        // section back exactly where it started (see PlanResult.noOp) produced a spurious
        // "Couldn't move the section" warning about a failure that never happened. `.noOp`
        // resets the same per-drag state as `.failed` (it's still a terminal outcome for THIS
        // drag) but shows no toast, exactly mirroring how `dispatchSectionReorder`'s own
        // `sectionOrderUnchanged` no-op check below is already silent.
        //
        // t-0b70d1e9: a drag no longer sets `contentState` (`handleSectionDragStarted`), so there is no drag-time state to reset
        // here any more, and the old `sectionDropInFlight` flag (which only guarded that reset) is gone.
        //
        // C4: this drop-time plan is made against the sidebar list AS IT IS NOW. While another structural command holds the gate or
        // waits for it (an earlier drag, a delete, a slow undo), that list is the one from BEFORE it, so a `.noOp` or `.failed`
        // judged here may be wrong by the time this drop's turn comes (a second drag judged against the pre-first-drag list would be
        // swallowed silently, or toast "Couldn't move" for a move that is fine). The controller plans again under the gate and
        // answers `.noOp` (performed, no entry) and `.failed` (refused: one silent retry, then the toast) on the right list, so a
        // busy gate sends the request on instead of deciding here.
        let gateBusy = structuralGateIsBusy
        let dropPlanSpan = MdSpeed.span("dropPlan")   // round M1 measurement: the drop-time plan, made on the main thread before the gate
        let dropPlan = SectionReorderPlanner.plan(request: request, in: editorState.sections, syncService: sectionSyncService)
        dropPlanSpan.end()
        switch dropPlan {
        case .plan(let sections):
            // This plan only tells us the drop is real (neither a no-op nor a failure). The controller plans AGAIN under its
            // structural gate, from the sidebar list as it is when its turn comes, and carries that plan out: editor-first in Rich
            // Text, the old whole-document sequence otherwise (StructuralUndoController.performSectionReorder).
            dispatchSectionReorder(sections: sections, request: request)
        case .noOp:
            if gateBusy {
                dispatchSectionReorder(sections: editorState.sections, request: request)
            } else {
                editorState.sectionReorderRetryAttempted = false
                rearmSectionSync()   // this exit runs no reorder: give back the sync `handleSectionDragStarted` and this method cancelled
            }
        case .failed:
            if gateBusy {
                dispatchSectionReorder(sections: editorState.sections, request: request)
            } else {
                editorState.sectionReorderRetryAttempted = false
                editorState.toastCenter.show(ToastFactory.sectionReorderBailedOut())
                rearmSectionSync()
            }
        }
    }

    /// Another structural command holds the gate or waits for it (`StructuralUndoController.isPerforming` reads the gate's held state;
    /// the waiters are the commands queued behind it). The sidebar list is then not yet the list this drop's own turn will see.
    var structuralGateIsBusy: Bool {
        structuralUndoController.isPerforming || editorState.structuralGate.waiterCount > 0
    }

    /// Dispatch a completed drag-drop reorder into `StructuralUndoController`'s audited
    /// sequence (Phase 7, plan §7). Replaces the old synchronous `finalizeSectionReorder`,
    /// which recomputed sort orders/offsets, ran the in-memory hierarchy fixup, persisted via
    /// `db.reorderAllBlocks`, and unconditionally invalidated the whole unified-undo timeline
    /// -- all of that now lives inside `StructuralUndoController.performSectionReorder`,
    /// sharing the same checkpoint/snapshot machinery as restore/delete/duplicate, so a
    /// reorder is itself undoable rather than wiping whatever came before it (the gap this
    /// phase exists to close -- see plan §7's Phase 7 entry).
    ///
    /// t-0b70d1e9: in Rich Text the controller carries the reorder out editor-first (the editor moves the section, a queued job
    /// renumbers the rows); `request` goes along, because the controller plans again under its gate from the sidebar list as it is
    /// then. `sections` (the plan made from the drop) is only the fallback for a caller without a request.
    ///
    /// The legacy `Section`-table persist (`persistReorderedBlocks_legacySections`, non-critical,
    /// unrelated to the Block table `db.reorderAllBlocks` writes) still runs as a trailing
    /// fire-and-forget task after the OLD sequence completes (Markdown mode, zoomed, a fallback), gated on success so it doesn't
    /// re-persist a refused/failed reorder's stale ordering. The editor-first path does not call it: it writes nothing (it updates
    /// `section` rows by a block id the table never holds), and the job's settle reconciles the `section` table from the live text.
    ///
    /// `request` is also kept for MF-3's stash/retry below.
    func dispatchSectionReorder(sections: [SectionViewModel], request: SectionReorderRequest) {
        // MF-4 (review round): a no-op reorder (dropped back where it started) must not mint a
        // snapshot or undo entry. Compared against `editorState.sections` LIVE, at call time --
        // id sequence + headerLevel is what actually determines document order/structure (see
        // `OutlineSidebar.structuralSignature(of:)`'s identical criterion for "did anything
        // structural change"). No machinery touched: nothing is dispatched, no Task spawned.
        //
        // C4: not while another structural command holds the gate or waits for it. `editorState.sections` is then the list from before
        // that command, so "unchanged" may be wrong by this reorder's turn; the controller re-plans under the gate and treats a plan
        // that changes nothing as performed with no entry and no job.
        if !structuralGateIsBusy, Self.sectionOrderUnchanged(sections, from: editorState.sections) {
            // Reset alongside the other terminal outcomes below (fix, review round): a no-op
            // reorder is benign -- the document already matches the target, so no toast is
            // needed here -- but it is still a terminal outcome for THIS drag, and must not
            // leave `sectionReorderRetryAttempted` set, or the NEXT, unrelated drag's first
            // refusal would be misread as a second strike.
            editorState.sectionReorderRetryAttempted = false
            rearmSectionSync()   // G11: this exit runs no reorder, so give back the debounced section sync the drag cancelled
            return
        }

        Task {
            defer {
                // MF-3 (review round): if a concurrent drop got refused while THIS reorder (or
                // an even earlier retry) was in flight, its request is stashed below. Retrying
                // it here -- inside this Task's own exit -- `reorderSection` (not
                // SectionReorderPlanner.planSingleSection/planSubtree directly) re-runs
                // the self-drop/same-position guards too, not just the recompute -- the same
                // safety checks a genuine drop gets. The stash itself lives on `editorState`
                // (a class), not a `ContentView` `@State` property -- see
                // `EditorViewState.pendingSectionReorderRequest`'s doc comment for why.
                if let stashed = editorState.pendingSectionReorderRequest {
                    editorState.pendingSectionReorderRequest = nil
                    reorderSection(stashed)
                }
            }

            let result = await structuralUndoController.performSectionReorderDetailed(sections: sections, request: request)
            let tookEditorFirst: Bool = result.editorFirst
            switch result.outcome {
            case .performed:
                // A drag that eventually succeeds must not poison the NEXT, unrelated drag's
                // first refusal into being misread as a second strike (see
                // `sectionReorderRetryAttempted`'s own doc comment) -- reset on every terminal
                // outcome, not only on the give-up path below.
                editorState.sectionReorderRetryAttempted = false
                // The old sequence's own success path already returns contentState to .idle as its last step, and the editor-first
                // path never leaves .idle -- nothing to do here. The legacy `Section`-table persist runs for the old sequence only.
                if !tookEditorFirst { await persistReorderedBlocks_legacySections() }
            case .refused:
                // MF-2 point 4 (review round): performStructuralOp's refusal paths (already
                // `isPerforming`, zoom refusal, precheck refusal) all refuse BEFORE the DB
                // write. Since t-0b70d1e9 nothing sets a drag-time state for a drag, and every old-sequence exit after it sets
                // `.structuralUndo` puts it back to `.idle` itself, so there is no contentState to reset here.
                // A refusal ran no reorder either: give back the debounced section sync the drag cancelled (G11; a retry cancels it again).
                rearmSectionSync()

                // t-94369a83 Phase 4b slice 2a (addendum A21): a reorder the lifecycle cancelled (a close, quit or project switch
                // started) was never run and is not retried or reported: the window is going away.
                guard !editorState.structuralGate.isClosedToNewWork else {
                    editorState.sectionReorderRetryAttempted = false
                    break
                }

                // §4.3 "Drag-reorder bailed out" -> toast: one retry per gesture (plan's
                // judgment call). The FIRST refusal within a gesture still stashes-and-retries
                // silently (MF-3's existing behavior, unchanged) -- only a SECOND consecutive
                // refusal gives up and tells the user, rather than retrying forever.
                if editorState.sectionReorderRetryAttempted {
                    editorState.sectionReorderRetryAttempted = false
                    DebugLog.log(.undo, "[ContentView] performSectionReorder: refused twice — giving up on this drag")
                    editorState.toastCenter.show(ToastFactory.sectionReorderBailedOut())
                } else {
                    editorState.sectionReorderRetryAttempted = true

                    // MF-3 (review round): stash the RAW request, not a retry of this now-stale
                    // computed `sections` array -- the defer above re-derives a fresh target
                    // order from editorState.sections as it stood at retry time, not from
                    // whatever was true when this now-refused attempt was dispatched. Only safe
                    // because `.refused` means nothing was written -- see the
                    // `.failedAfterCommit` case below for why that outcome must NOT retry the
                    // same way.
                    editorState.pendingSectionReorderRequest = request
                }
            case .failedAfterCommit:
                // N2 (Phase B remediation plan): the DB reorder write already committed, but a
                // later step in the audited sequence failed -- the new order is NOT undoable
                // via the normal Cmd-Z timeline. Deliberately does NOT stash `request` for a
                // retry the way `.refused` does above: the document has ALREADY been
                // reordered, so replaying the same (now stale) target order on top of it would
                // misapply it a second time rather than safely retrying a no-op.
                editorState.sectionReorderRetryAttempted = false
                DebugLog.log(
                    .undo,
                    "[ContentView] performSectionReorder: DB write committed but the op failed to finish recording "
                        + "-- not undoable via Cmd-Z; not retrying (the reorder already happened)"
                )
                // (No contentState reset: every `.failedAfterCommit` exit of the old sequence sets `.idle` itself, and the
                // editor-first path never leaves it.)
                // §4.3 "a section delete or duplicate was refused, or its undo point was lost"
                // -> modal alert: the operative fact here is the lost undo point, not that this
                // particular structural op was a drag -- same treatment (and same
                // `SectionOperationAlert` type/presentation path) as the delete/duplicate
                // `.failedAfterCommit` cases in ContentView+SectionOperations.swift.
                sectionOperationAlert = SectionOperationAlert(
                    title: "Couldn't Undo This Change",
                    message: "The sections were reordered, but the change couldn't be added to Undo history."
                )
            }
        }
    }

    /// MF-4 (review round): pure comparison, no dependency on `self` -- directly unit-testable.
    /// `target`/`current` are considered structurally unchanged when they have the same
    /// sections, in the same order, at the same header levels -- the same id+headerLevel
    /// criterion `OutlineSidebar.structuralSignature(of:)` already uses to decide "did anything
    /// structural change" for that view's own update-skip optimization.
    static func sectionOrderUnchanged(_ target: [SectionViewModel], from current: [SectionViewModel]) -> Bool {
        guard target.count == current.count else { return false }
        return zip(target, current).allSatisfy { $0.id == $1.id && $0.headerLevel == $1.headerLevel }
    }

    /// Persist legacy section table after reorder (fire-and-forget, non-critical)
    func persistReorderedBlocks_legacySections() async {
        guard let db = documentManager.projectDatabase,
              let pid = documentManager.projectId else {
            return
        }

        do {
            var sectionChanges: [SectionChange] = []
            for (index, viewModel) in editorState.sections.enumerated() {
                let updates = SectionUpdates(
                    title: viewModel.title,
                    headerLevel: viewModel.headerLevel,
                    sortOrder: index,
                    markdownContent: viewModel.markdownContent,
                    startOffset: viewModel.startOffset,
                    parentId: .some(viewModel.parentId)
                )
                sectionChanges.append(.update(id: viewModel.id, updates: updates))
            }
            try db.applySectionChanges(sectionChanges, for: pid)
        } catch {
            DebugLog.log(.outline, "[ContentView] Error persisting legacy sections: \(error)")
        }
    }

}
