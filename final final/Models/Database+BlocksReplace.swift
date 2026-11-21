//
//  Database+BlocksReplace.swift
//  final final
//
//  Block replace operations: full-document and range replacement. The two main entry
//  points, plus the shared support types they and their helpers use. The actual helper
//  functions live in the sibling files Database+BlocksReplace+Preservation.swift (heading/
//  image metadata preservation) and Database+BlocksReplace+RowOps.swift (live-db row
//  mutation: delete, shift, merge, re-anchor, renumber).
//

import Foundation
import GRDB

// MARK: - Block Heading Metadata

/// Preserved heading metadata during block replacement (avoids large tuple)
struct HeadingMetadata {
    let status: SectionStatus?
    let tags: [String]?
    let wordGoal: Int?
    let goalType: GoalType
    let aggregateGoal: Int?
    let aggregateGoalType: GoalType
    let isBibliography: Bool
    let isNotes: Bool
}

/// Preserved image metadata during block replacement
struct ImageMeta {
    let imageCaption: String?
    let imageWidth: Int?
}

/// A single existing heading's id + metadata, queued by title so duplicate-titled headings
/// are matched by occurrence index (1st old "Notes" -> 1st new "Notes", 2nd -> 2nd, ...)
/// instead of every same-titled heading colliding on one scalar slot. See the FIFO-queue
/// usage below for why: absolute position would churn every downstream id when a paragraph
/// is inserted above a heading, so occurrence-within-title is the stable key instead.
struct PreservedHeading {
    let id: String
    let metadata: HeadingMetadata
}

extension PreservedHeading {
    /// Build a `PreservedHeading` snapshot from an existing `Block`. Shared by every site
    /// that queues an existing heading by title, so the id + metadata always come from the
    /// same source occurrence.
    init(from block: Block) {
        self.init(
            id: block.id,
            metadata: HeadingMetadata(
                status: block.status,
                tags: block.tags,
                wordGoal: block.wordGoal,
                goalType: block.goalType,
                aggregateGoal: block.aggregateGoal,
                aggregateGoalType: block.aggregateGoalType,
                isBibliography: block.isBibliography,
                isNotes: block.isNotes
            )
        )
    }
}

/// The sortOrder region reserved for preserved (undeleted) rows that `reanchorPreservedRows`
/// will place immediately after the newly-inserted content: `count` rows starting at `anchor`.
/// Bundled so `shiftBlocksAfterRange` can check its reservation invariant while staying
/// under the function_parameter_count limit.
struct PreservedRowReservation {
    let anchor: Double
    let count: Int
}

/// What a zoomed range replace tells the Markdown writer's `RemovedHeadingMemory` (t-b097670d): the heading rows it deleted without a
/// same-title partner (`removed`, with their six fields and the `sortOrder` they had, ordered by it) and the tokens of the remembered
/// items its new headings took (`usedTokens`). Handed back after the transaction committed; the writer consumes and records.
struct ZoomedHeadingCarry: Sendable {
    var removed: [RemovedHeadingMemory.Removal] = []
    var usedTokens: [Int] = []
}

/// What `replaceBlocksInRangeCarrying` (the instance overload) returns: the rows inserted, the `afterReplace` answer, and the carry.
struct ZoomedReplaceResult<T> {
    let inserted: [Block]
    let afterReplace: T
    let carry: ZoomedHeadingCarry
}

/// The Notes-merge bookkeeping `handleMachineManagedBlock` threads through both call sites'
/// insert loops, bundled into one `inout` value so the function stays under
/// swiftlint's function_parameter_count limit. Field names are identical to the parameter
/// names this replaces, so every existing doc comment that quotes one of those spellings by
/// name stays literally true.
struct NotesMergeState {
    var notesRowByLabel: [String: Block]
    /// Track footnote labels already claimed within this batch — whether by merging into
    /// a preserved row or by falling through to a normal insert below — so a second
    /// newBlocks entry with the same label (e.g. two "[^1]:" paragraphs from a
    /// copy-paste slip or an interrupted renumbering) never produces a second DB row for
    /// that label. First-occurrence-wins, matching the imageMetaBySrc dedup convention
    /// used elsewhere in this file.
    var claimedNotesLabels: Set<String> = []
    var notesContinuationsByOwner: [String: [Block]]
    var currentNotesOwnerLabel: String?
    var deferredNewContinuations: [String: [Block]] = [:]
}

// MARK: - ProjectDatabase Block Replace

extension ProjectDatabase {

    /// Replace all blocks for a project, preserving heading IDs and metadata by title match.
    /// Used during initial parse, project open, and non-zoomed CodeMirror re-parse.
    ///
    /// - Parameter preservingMachineManagedBlocks: Defaults to `false`, which leaves every
    ///   pre-existing call site (the 7 re-parse/roundtrip paths in
    ///   `EditorViewState+Zoom.swift`, `ContentView+ProjectLifecycle.swift`,
    ///   `ViewNotificationModifiers.swift` x2, `BlockSyncService.swift`, plus
    ///   `restoreEntireProject`) byte-identical to this function's prior behavior: delete
    ///   every existing block and reinsert `blocks` fresh, preserving only heading id/
    ///   metadata by title match. Pass `true` ONLY from the two section-restore call sites
    ///   in `SnapshotService` (`restoreSectionReplace`/`restoreSectionAsDuplicate`): their
    ///   `blocks` come from re-parsing `content.markdown` AFTER
    ///   `rebuildContentFromSections()` has filtered `isBibliography` AND `isNotes` sections
    ///   out of it (see that function's doc comment) — so, unlike every other caller,
    ///   `blocks` contains NO bibliography or Notes content at all, and an unconditional
    ///   delete-and-replace would permanently wipe the real bibliography (owned by
    ///   `BibliographySyncService`) and the real footnote text (owned by
    ///   `FootnoteSyncService`) instead of leaving them alone. `restoreEntireProject` stays
    ///   on the default `false`: its markdown is reassembled from the FULL block table,
    ///   bibliography and Notes included.
    ///
    ///   On the DEFAULT (`false`) path only, `replaceBlocks` now also carries a restored
    ///   `isBibliography` flag forward onto the non-heading entry rows beneath a heading when
    ///   `applyPreservedHeading` re-flagged that heading from preserved metadata but the fresh
    ///   parse didn't itself recognize it (a custom bibliography header name changed since the
    ///   heading was written, or a demoted heading level). The carry is bounded by whichever
    ///   comes first — the next heading, or the document's own end-of-bibliography marker
    ///   (`BlockParser.bibliographyEndMarker`, via the transient `Block.endsBibliographyRun`
    ///   flag `BlockParser.parse()` sets) — and capped by how many non-heading `isBibliography`
    ///   rows the project already had. See `carryBibliographyFlagForward` for the full
    ///   mechanism. This is PREVENTIVE — it stops the flag from being lost on a document that
    ///   is currently healthy — not CURATIVE: it does not repair a document already in the
    ///   damaged state (heading flagged, entries not), where the terminator already sits
    ///   immediately after the heading and bounds nothing to carry. That limitation is
    ///   deliberate.
    ///
    ///   When `true`, reuses the same protection/reanchoring machinery
    ///   `replaceBlocksInRange` uses for its zoomed re-parse path (`buildHeadingQueues`,
    ///   `deleteBlocksInRange`, `handleMachineManagedBlock`, `reanchorPreservedRows`) — now
    ///   scoped to BOTH bibliography AND Notes, on equal footing, via each helper's
    ///   `protectingNotes`/`handlingNotes: true` parameter. This is genuinely equal footing,
    ///   not just a structurally-similar call shape: `notesRowByLabel` below is seeded from
    ///   `buildNotesRowIndex(from: existingBlocks)`, the exact same call
    ///   `replaceBlocksInRange` makes, so `handleMachineManagedBlock`'s same-label merge path
    ///   can actually find a preserved row to merge into here too — without that seed, the
    ///   lookup would be empty and every labeled incoming Notes block would fall through to a
    ///   normal insert, duplicating the preserved row's footnote definition instead of merging
    ///   into it. Notes gets the exact same protection bibliography does here because it needs
    ///   it for the exact same reason:
    ///   `Section.isNotes` now has a production writer (`SectionReconciler`'s dedicated
    ///   `isNotes` match path — see that type's doc comment), so `parseHeaders` can emit a
    ///   flagged "Notes" section boundary, `existingNotesTitle` is no longer always nil, and
    ///   `rebuildContentFromSections` can genuinely include real footnote text in the
    ///   markdown these two call sites re-parse into `blocks` — but `rebuildContentFromSections`
    ///   deliberately excludes it (see that function's doc comment), so `blocks` here is
    ///   guaranteed Notes-free at these two call sites, same as bibliography. Before this
    ///   fix, a single-section restore silently deleted the existing Notes rows with no
    ///   replacement content coming back from `blocks` — the real, production-shaped data-loss
    ///   bug this preservation path now closes.
    func replaceBlocks(
        _ blocks: [Block],
        for projectId: String,
        preservingMachineManagedBlocks: Bool = false
    ) throws {
        try write { db in
            try Self.replaceBlocks(db: db, blocks, for: projectId, preservingMachineManagedBlocks: preservingMachineManagedBlocks)
        }
    }

    /// `replaceBlocks`, except that it writes NOTHING when the rows already stored are the rows the write would
    /// store. Returns `true` when it wrote (rows differed, or the near-tie rule asked for a renumber), `false`
    /// when it skipped. Used only by the Markdown <-> Rich Text switch's flush (book-length switch plan, step 2b):
    /// on an unchanged switch every row keeps its id and the write counter (`stampWholeProjectForRewrite`) is not
    /// bumped, which also saves the delete-and-reinsert of every row.
    ///
    /// The comparison is the one close and quit already make before their whole-document write
    /// (`LifecycleWholeDocumentWrite.matchingRowCount`, called here as it stands, not copied), and it runs in the
    /// SAME write transaction as the write that follows: sort the stored rows in reopen order, check
    /// `hasNearTie`, prepare the would-write rows from the sorted stored rows with `preparedRowsForWholeReplace`,
    /// then `firstDifference`. It compares type, heading level, trimmed fragment, trimmed text and the
    /// bibliography / Notes / pseudo-section flags, so a changed character, a changed block type or a changed
    /// flag always writes; ids and sort numbers are not compared. See that file's header for what the rule
    /// compares and what it deliberately does not tolerate. Never used for a zoomed flush (the caller keeps the
    /// range replace for that).
    func replaceBlocksIfChanged(_ blocks: [Block], for projectId: String) throws -> Bool {
        try write { db in
            try Self.replaceBlocksIfChanged(db: db, blocks, for: projectId)
        }
    }

    /// The db-level body of `replaceBlocksIfChanged(_:for:)`, static for the same reason as `replaceBlocks(db:...)`.
    static func replaceBlocksIfChanged(db: Database, _ blocks: [Block], for projectId: String) throws -> Bool {
        let prepared = LifecycleWholeDocumentPrepared(
            blocks: blocks, projectId: projectId, range: nil, anchorHeadingId: nil, miniNotes: nil
        )
        if try LifecycleWholeDocumentWrite.matchingRowCount(db: db, prepared: prepared, caller: "editor mode switch") != nil {
            return false
        }
        try replaceBlocks(db: db, blocks, for: projectId)
        return true
    }

    /// The db-level body of `replaceBlocks(_:for:preservingMachineManagedBlocks:)`, extracted
    /// verbatim (t-94369a83 Phase 3a-1a, §2.3 "db-level statics") so the queued whole-document
    /// write (`LifecycleWholeDocumentWrite.body`) can run it on the `Database` a writer
    /// transaction already holds. Static on purpose: with no `self`, a re-entrant
    /// `self.read`/`self.write` from inside `dbWriter.write` is structurally impossible.
    /// Behaviour, including the epoch bump + whole-project restamp
    /// (`stampWholeProjectForRewrite`) inside the caller's transaction, is identical to the
    /// instance method; see its doc comment for the semantics of every parameter.
    static func replaceBlocks(
        db: Database,
        _ blocks: [Block],
        for projectId: String,
        preservingMachineManagedBlocks: Bool = false
    ) throws {
        let existingBlocks = try Block
            .filter(Block.Columns.projectId == projectId)
            .order(Block.Columns.sortOrder)
            .fetchAll(db)

        // Build image metadata lookup from existing blocks
        var imageMetaBySrc = buildImageMetadataIndex(from: existingBlocks)

        if !imageMetaBySrc.isEmpty {
            // The keys are image paths (`media/<file name>`): the log gets each as `DebugLog.fileName` (length and extension), t-82bd373f.
            DebugLog.log(.data, "[replaceBlocks] Image metadata to preserve: " +
                "\(imageMetaBySrc.map { "\(DebugLog.fileName($0.key)) width=\($0.value.imageWidth ?? -1)" })")
        }

        if preservingMachineManagedBlocks {
            // Bibliography + Notes preservation path -- see this function's doc comment
            // for why both are protected on equal footing here.
            let headingQueueResult = buildHeadingQueues(existing: existingBlocks, newBlocks: blocks, protectingNotes: true)
            var headingsByTitle = headingQueueResult.queues
            let protectedHeadingIds = headingQueueResult.protectedIds

            // Every existing isBibliography/isNotes row this replace must NOT delete: the
            // protected "# Bibliography"/"# Notes" heading (above) plus every non-heading
            // bibliography/notes row (entries, terminator). Mirrors
            // replaceBlocksInRange's `preservedRowIds` exactly.
            let preservedRowIds: [String] = existingBlocks
                .filter { block in
                    protectedHeadingIds.contains(block.id) ||
                    ((block.isBibliography || block.isNotes) && block.blockType != .heading)
                }
                .map { $0.id }

            // Delete everything else -- see deleteBlocksInRange's `protectingNotes: true`
            // branch for the exact predicate (never delete a non-heading isBibliography/
            // isNotes row or a protectedHeadingIds heading).
            try deleteBlocksInRange(
                db: db,
                projectId: projectId,
                startSortOrder: nil,
                endSortOrder: nil,
                protectedHeadingIds: protectedHeadingIds,
                protectingNotes: true
            )

            let notesIndex = buildNotesRowIndex(from: existingBlocks)
            // Genuinely-NEW continuation paragraphs (a footnote that grew: more incoming
            // labelless continuations than preserved rows existed for) -- collected here
            // instead of inserted immediately, and given a real position adjacent to
            // their owner only once the owner's FINAL (reanchored) position is known. See
            // `insertDeferredContinuations`'s doc comment.
            var notesState = NotesMergeState(
                notesRowByLabel: notesIndex.byLabel,
                notesContinuationsByOwner: notesIndex.continuationsByOwner
            )

            for (index, var block) in blocks.enumerated() {
                block.sortOrder = Double(index)

                // Bibliography-shaped incoming block: skip (defensive -- `blocks` never
                // legitimately contains one at these call sites, since bibliography
                // content is excluded from the source markdown entirely). `handlingNotes:
                // true` merges a same-label incoming Notes row into its preserved row in
                // place, same as replaceBlocksInRange -- see handleMachineManagedBlock.
                if try handleMachineManagedBlock(
                    db: db,
                    block: block,
                    notesState: &notesState,
                    handlingNotes: true
                ) {
                    continue
                }

                applyPreservedHeading(to: &block, queues: &headingsByTitle)
                applyPreservedImageMetadata(to: &block, index: &imageMetaBySrc)
                try block.insert(db)
            }

            // Deliberately NO `deleteUnclaimedContinuations` call on this path -- unlike
            // `replaceBlocksInRange`, see below. `blocks` here is guaranteed Notes-free at
            // every real production call site (this function's own doc comment); any
            // Notes-shaped content that DOES appear in it is an accidental/collision case
            // to merge-if-possible (the labeled branch above), never an authoritative,
            // exhaustive statement of "here is everything this footnote's continuations
            // should be now." Treating an unclaimed continuation as "the user deleted it"
            // here would be wrong precisely because this call was never attempting to
            // represent that footnote's continuations at all -- confirmed by
            // BibliographySectionFlagTests+DataIntegrity.swift's "Issue 2 fixed" and
            // "MUST-FIX 1 regression guard" tests, both of which seed a continuation,
            // pass `blocks` that omits it entirely (in the MUST-FIX-1 case, even while
            // the SAME footnote's labeled definition IS present and correctly merges),
            // and assert the continuation survives untouched. `replaceBlocksInRange`'s
            // `newBlocks`, by contrast, is a reparse of a specific bounded range that ITS
            // callers assert is exhaustive for that range -- see that function's own call
            // to `deleteUnclaimedContinuations` and `MultiParagraphFootnoteReplaceTests`'
            // shrink test.

            // Re-anchor preserved bibliography/Notes rows immediately after all
            // newly-inserted content -- see reanchorPreservedRows for why leaving them at
            // a stale position risks a numeric collision with the freshly-sequenced new
            // blocks.
            if !preservedRowIds.isEmpty {
                try reanchorPreservedRows(db: db, rowIds: preservedRowIds, anchorBase: Double(blocks.count))
            }

            // MUST run AFTER reanchorPreservedRows -- see insertDeferredContinuations'
            // doc comment for why placement depends on the owner's FINAL position.
            try insertDeferredContinuations(db: db, projectId: projectId, deferredByOwner: notesState.deferredNewContinuations)

            try renumberSortOrders(db: db, projectId: projectId, now: Date())
            // Wholesale rewrite of this project's block coordinate space -- see
            // Database+BlockWriteStamp.swift. Any editor-diff batch fetched before
            // this point now belongs to a document that no longer exists.
            try Self.stampWholeProjectForRewrite(db: db, projectId: projectId)
            try Self.recomputeSectionParents(db: db, projectId: projectId)
            return
        }

        // Original behavior (preservingMachineManagedBlocks == false): delete every
        // existing block and reinsert `blocks` fresh, preserving only heading id/
        // metadata by title match — plus the bibliography carry-forward described in this
        // function's doc comment above. The in-memory preparation (heading id/metadata and
        // bibliography-flag restoration, carry-forward, image metadata gap-fill) is the pure
        // static `preparedRowsForWholeReplace` below, which the lifecycle whole-document
        // write's check (`LifecycleWholeDocumentWrite`, Phase 3a-2) calls too, so that check
        // and this write can never disagree about the rows that would be written.
        let prepared = Self.preparedRowsForWholeReplace(existing: existingBlocks, parsed: blocks)

        try Block.filter(Block.Columns.projectId == projectId).deleteAll(db)

        for var block in prepared {
            try block.insert(db)
        }

        // Wholesale rewrite of this project's block coordinate space -- see
        // Database+BlockWriteStamp.swift. Any editor-diff batch fetched before
        // this point now belongs to a document that no longer exists.
        try Self.stampWholeProjectForRewrite(db: db, projectId: projectId)
        try Self.recomputeSectionParents(db: db, projectId: projectId)
    }

    /// The pure, in-memory half of `replaceBlocks`' default (non-preserving) path (t-94369a83
    /// Phase 3a-2, plan-v2 D6 / amendment A3): the rows that path would insert for the parsed
    /// `blocks`, given the project's `existing` rows. Extracted verbatim from `replaceBlocks` so
    /// `replaceBlocks` itself and the checked lifecycle write (`LifecycleWholeDocumentWrite`,
    /// which skips its write when the stored rows already match this output) call the SAME code.
    /// It restores heading id + metadata by title, the preserved `isBibliography`/`isNotes`
    /// flags and the bibliography carry-forward, and gap-fills image metadata by src; it reads
    /// nothing from the database and writes nothing.
    static func preparedRowsForWholeReplace(existing existingBlocks: [Block], parsed blocks: [Block]) -> [Block] {
        var imageMetaBySrc = buildImageMetadataIndex(from: existingBlocks)

        // Queue existing headings by title, in existing-document order. A duplicate title
        // (two headings both named "Notes", say) gets a queue of length > 1; consuming the
        // new parse in order pops the front of the matching title's queue, so the nth
        // heading titled T in the new parse inherits id+metadata from the nth heading
        // titled T in the old rows — not just the first (id) and last (metadata) as before,
        // which churned ids and cross-contaminated metadata on every duplicate title.
        var headingsByTitle: [String: [PreservedHeading]] = [:]
        // The key is the first line of the title (`headingTitleKey`): a row the splitter wrote before t-9d78789e can hold a body line
        // glued under its heading line, and the parse of the same text now gives the heading alone.
        for block in existingBlocks where block.blockType == .heading {
            headingsByTitle[headingTitleKey(block.textContent), default: []].append(PreservedHeading(from: block))
        }

        // Prepare every block in memory FIRST — heading id/metadata restoration and image
        // metadata gap-fill both only read `existingBlocks`/`imageMetaBySrc` (already
        // fetched above), never the live table — so hoisting this above the delete is
        // behavior-preserving for both of those on its own. It has to happen before the
        // delete because `carryBibliographyFlagForward` right below needs the WHOLE
        // prepared array (to find the next heading, or the terminator) before it can run.
        var prepared = blocks

        // Indices of headings where `applyPreservedHeading` had to RESTORE isBibliography
        // from preserved metadata because the fresh parse itself didn't recognise the
        // heading (a detection mismatch) — as opposed to a healthy heading the parser
        // already flagged on its own. Only the former should ever arm
        // `carryBibliographyFlagForward` below; see that function's doc comment for why.
        var mismatchedBibliographyHeadingIndices: Set<Int> = []

        // Whether the fresh parse recognised ANY bibliography heading at all, anywhere in
        // `blocks` — see `applyPreservedHeading`'s `restoringBibliography` doc comment for
        // why this is a single, call-wide gate rather than a per-heading check: once the
        // fresh parse has correctly identified the real heading, restoring a stale
        // `isBibliography` flag onto any OTHER heading by title match would just be the
        // bare-title false positive persisting through this function instead of being
        // fixed by it.
        let parseFoundBibliographyHeading = blocks.contains {
            ($0.blockType == .heading || $0.blockType == .bibliography) && $0.isBibliography
        }

        for index in prepared.indices {
            let parserRecognisedBibliography = prepared[index].blockType == .heading && prepared[index].isBibliography

            // Gated on BOTH conditions: the fresh parse recognised no bibliography heading
            // at all (as before), AND this specific heading has a genuine, non-empty,
            // terminator-bounded run beneath it in `prepared` — see
            // `hasGenuineBibliographyRun`'s doc comment. Without the second condition, a
            // document already in the KNOWN-LIMITATION damaged state (heading flagged,
            // entries not, terminator immediately after the heading) would resurrect the
            // stale flag onto a heading with nothing real beneath it — the empty-run
            // shape `BibliographyOpeningSelector` itself refuses to select as evidence.
            // Only meaningful for headings (`applyPreservedHeading` only ever reads this
            // for `block.blockType == .heading`), so non-heading blocks skip the check.
            let restoringBibliography = !parseFoundBibliographyHeading
                && prepared[index].blockType == .heading
                && hasGenuineBibliographyRun(in: prepared, after: index)

            // Preserve heading ID and metadata by occurrence-indexed title match (see
            // applyPreservedHeading): pop the front of this title's queue and apply id +
            // metadata from that SAME popped entry in one branch, so they can never come
            // from two different existing occurrences of the same title. A unique title
            // has a one-element queue, which behaves exactly like the old first-match-wins.
            applyPreservedHeading(
                to: &prepared[index],
                queues: &headingsByTitle,
                restoringBibliography: restoringBibliography
            )

            if prepared[index].blockType == .heading, prepared[index].isBibliography, !parserRecognisedBibliography {
                mismatchedBibliographyHeadingIndices.insert(index)
            }

            // Preserve image metadata by imageSrc match (see applyPreservedImageMetadata).
            if applyPreservedImageMetadata(to: &prepared[index], index: &imageMetaBySrc) {
                let block = prepared[index]
                DebugLog.log(.data, "[replaceBlocks] Image block src=\(DebugLog.fileName(block.imageSrc ?? "")) width=\(block.imageWidth ?? -1)")
            }
        }

        // Carry a restored isBibliography heading flag forward onto the entry rows beneath
        // it — see `carryBibliographyFlagForward`'s doc comment for the full mechanism and
        // its bounds. `budget` is the count of non-heading isBibliography rows the project
        // already had, from BEFORE this replace — a pure cap, independent of anything the
        // carry itself decides to flag.
        carryBibliographyFlagForward(
            &prepared,
            mismatchedHeadingIndices: mismatchedBibliographyHeadingIndices,
            budget: existingBlocks.filter { $0.isBibliography && $0.blockType != .heading }.count
        )

        return prepared
    }

    /// Replace blocks within a sort order range (used during zoomed CodeMirror re-parse).
    /// Only deletes/inserts blocks in [startSortOrder, endSortOrder), preserving blocks outside the zoom.
    ///
    /// Heading identity is preserved by TWO independent mechanisms now, not title alone:
    /// `anchorHeadingId` (when non-nil) matches the zoom root by POSITION -- the first non-empty
    /// heading in `newBlocks` inherits `anchorHeadingId`'s id/metadata regardless of whether its
    /// title changed, via `resolveAnchorHeading` -- and every OTHER heading is still matched by
    /// the existing title-queue mechanism (`buildHeadingQueues`/`applyPreservedHeading`). This
    /// closes the "rename the zoomed heading" data-loss bug: a title-only match silently drops
    /// a renamed root heading's id (and its status/tags/word goal), which corrupts the
    /// position-paired `SectionSyncService.zoomedExistingSections` lookup and empties the
    /// sidebar. See `resolveAnchorHeading`'s own doc comment (Database+BlocksReplace+
    /// Preservation.swift) for the exact binding conditions.
    ///
    /// `@discardableResult`: every pre-existing caller ignores the return value, unaffected by
    /// this signature change. Returns the rows ACTUALLY inserted (final ids, in document order)
    /// -- rows skipped or merged by `handleMachineManagedBlock` are excluded -- so a caller like
    /// `flushContentToDatabase` can resolve the new zoom root without a second DB round trip.
    @discardableResult
    func replaceBlocksInRange(
        _ newBlocks: [Block],
        for projectId: String,
        startSortOrder: Double,
        endSortOrder: Double?,
        anchorHeadingId: String? = nil
    ) throws -> [Block] {
        try write { db in
            try Self.replaceBlocksInRange(db: db, newBlocks, for: projectId,
                                          startSortOrder: startSortOrder, endSortOrder: endSortOrder,
                                          anchorHeadingId: anchorHeadingId)
        }
    }

    /// `replaceBlocksInRange` for a caller that holds its zoom range as an `AnchoredSortOrderRange` (t-75d20927): the range is
    /// translated (`rangeAnchor.current`) INSIDE this write transaction, so every re-spacing of the `sortOrder`s that committed before
    /// it (a Rich Text report the writer applied while this call waited for its turn at the database) is already in the numbers it
    /// replaces. A plain tuple read before the call would be stale by then. `afterReplace` runs in the same transaction, after the
    /// replace, and its answer comes back with the inserted rows: a caller that needs the rows' LIVE positions (the zoom range's new
    /// boundaries) reads them there, in the same numbers the replace used.
    func replaceBlocksInRange<T>(
        _ newBlocks: [Block],
        for projectId: String,
        rangeAnchor: AnchoredSortOrderRange,
        anchorHeadingId: String? = nil,
        afterReplace: (Database, [Block]) throws -> T
    ) throws -> (inserted: [Block], afterReplace: T) {
        let result = try replaceBlocksInRangeCarrying(
            newBlocks, for: projectId, rangeAnchor: rangeAnchor, anchorHeadingId: anchorHeadingId, afterReplace: afterReplace)
        return (result.inserted, result.afterReplace)
    }

    /// The same, for the zoomed Markdown save, which shares the writer's memory of deleted headings (t-b097670d): `remembered` are the
    /// items a new heading with no same-title partner may take (the identical line), and `carry` is what the replace tells the memory
    /// afterwards (`ZoomedHeadingCarry`; the caller records it once this transaction has committed).
    func replaceBlocksInRangeCarrying<T>(
        _ newBlocks: [Block],
        for projectId: String,
        rangeAnchor: AnchoredSortOrderRange,
        anchorHeadingId: String? = nil,
        remembered: [RemovedHeadingMemory.Item] = [],
        afterReplace: (Database, [Block]) throws -> T
    ) throws -> ZoomedReplaceResult<T> {
        try write { db in
            let range = rangeAnchor.current
            let replaced = try Self.replaceBlocksInRangeCarrying(
                db: db, newBlocks, for: projectId, startSortOrder: range.start, endSortOrder: range.end,
                anchorHeadingId: anchorHeadingId, remembered: remembered)
            return ZoomedReplaceResult(
                inserted: replaced.inserted, afterReplace: try afterReplace(db, replaced.inserted), carry: replaced.carry)
        }
    }

    /// The db-level body of `replaceBlocksInRange(_:for:startSortOrder:endSortOrder:anchorHeadingId:)`,
    /// extracted verbatim (t-94369a83 Phase 3a-1a, §2.3 "db-level statics") for the same reason
    /// as `replaceBlocks(db:_:for:preservingMachineManagedBlocks:)` -- see its doc comment. The
    /// epoch bump + whole-project restamp stays inside the caller's transaction, and the return
    /// value (the rows actually inserted) is unchanged.
    @discardableResult
    static func replaceBlocksInRange(
        db: Database,
        _ newBlocks: [Block],
        for projectId: String,
        startSortOrder: Double,
        endSortOrder: Double?,
        anchorHeadingId: String? = nil
    ) throws -> [Block] {
        try replaceBlocksInRangeCarrying(
            db: db, newBlocks, for: projectId, startSortOrder: startSortOrder, endSortOrder: endSortOrder,
            anchorHeadingId: anchorHeadingId, remembered: []).inserted
    }

    /// The body of `replaceBlocksInRange(db:...)`, which also takes part in the writer's memory of deleted headings (t-b097670d): a new
    /// heading that found no title match, no zoom-root anchor and no rename partner takes the fields of a remembered item with the
    /// identical line (`RemovedHeadingMemory.assign`, the rule the per-block save uses), and the heading rows left in the title queues
    /// (deleted, taken by no new heading, the unbound zoom root included) come back as `carry.removed`. A heading keeps its row by one
    /// of three matches: the zoom root by position (`resolveAnchorHeading`); the one sub-heading renamed in place, when the save is
    /// exactly that one rename (`renameInPlacePartner`, t-47694cc4; only in a save that names its zoom root, as both production callers
    /// do, so a call with no anchor keeps the title-only matching); every other heading by title (the title queue).
    static func replaceBlocksInRangeCarrying(
        db: Database,
        _ newBlocks: [Block],
        for projectId: String,
        startSortOrder: Double,
        endSortOrder: Double?,
        anchorHeadingId: String? = nil,
        remembered: [RemovedHeadingMemory.Item] = []
    ) throws -> (inserted: [Block], carry: ZoomedHeadingCarry) {
        // 1. Fetch existing blocks in range to preserve heading metadata and IDs
        var existingQuery = Block
            .filter(Block.Columns.projectId == projectId)
            .filter(Block.Columns.sortOrder >= startSortOrder)
        if let end = endSortOrder {
            existingQuery = existingQuery.filter(Block.Columns.sortOrder < end)
        }
        let existingBlocks = try existingQuery.order(Block.Columns.sortOrder).fetchAll(db)

        // 1.5. Resolve the zoom-root anchor (position-based), if requested. When bound, the
        // anchor's existing row and its corresponding newBlocks heading are excluded from
        // the title-queue inputs below -- see resolveAnchorHeading's doc comment for why:
        // otherwise the anchor's own occurrence would compete for a title-queue slot and
        // could steal (or be stolen by) an unrelated same-titled heading's identity.
        let resolvedAnchor = resolveAnchorHeading(existing: existingBlocks, newBlocks: newBlocks, anchorId: anchorHeadingId)
        let headingQueueExisting: [Block]
        let headingQueueNewBlocks: [Block]
        if let resolvedAnchor {
            headingQueueExisting = existingBlocks.filter { $0.id != resolvedAnchor.preserved.id }
            headingQueueNewBlocks = newBlocks.enumerated()
                .filter { $0.offset != resolvedAnchor.newIndex }
                .map { $0.element }
        } else {
            headingQueueExisting = existingBlocks
            headingQueueNewBlocks = newBlocks
        }

        // 2. Build the heading id/metadata pop-queue (keyed by title) plus the set of
        // existing heading ids that must never be deleted or popped. This is the
        // highest-risk piece of logic in this function — see buildHeadingQueues for the
        // full occurrence-index / count-mismatch-protection rationale.
        let headingQueueResult = buildHeadingQueues(existing: headingQueueExisting, newBlocks: headingQueueNewBlocks)
        var headingsByTitle = headingQueueResult.queues
        let protectedHeadingIds = headingQueueResult.protectedIds

        // 2.1. One sub-heading renamed in place (t-47694cc4) keeps its row and fields: its old row leaves the queues, so it is
        // neither remembered as deleted nor popped by anything else. Only in a save that names its zoom root; see renameInPlacePartner.
        let renameInPlace: (newIndex: Int, preserved: PreservedHeading)? = anchorHeadingId == nil ? nil : renameInPlacePartner(
            existing: headingQueueExisting,
            newBlocks: newBlocks.enumerated().filter { $0.offset != resolvedAnchor?.newIndex })
        if let renameInPlace { removeQueuedHeading(id: renameInPlace.preserved.id, from: &headingsByTitle) }

        // Safety net: Notes and Bibliography rows are machine-managed by their sync
        // services (FootnoteSyncService / BibliographySyncService), symmetric with the
        // guard in Database+Blocks.swift's applyBlockChangesFromEditor. A zoomed CodeMirror
        // re-parse must never silently delete them just because the current in-editor view
        // doesn't include them — flushContentToDatabase strips the mini-Notes text before
        // parsing for the footnote-insertion path, so newBlocks legitimately contains zero
        // isNotes rows on that call, which previously meant any real Notes row whose
        // sortOrder fell inside [start, end) was deleted with nothing to replace it.
        // Existing non-heading rows of these types are preserved untouched below (excluded
        // from the delete query); if newBlocks legitimately contains a matching (same-label)
        // Notes row, it is merged into the preserved row in place instead of inserted as a
        // duplicate alongside it. See buildNotesRowIndex for the lookup this builds.
        let notesIndex = buildNotesRowIndex(from: existingBlocks)
        // Genuinely-NEW continuation paragraphs (a footnote that grew) -- see
        // `insertDeferredContinuations`'s doc comment; populated by
        // handleMachineManagedBlock below, consumed after reanchorPreservedRows runs.
        var notesState = NotesMergeState(
            notesRowByLabel: notesIndex.byLabel,
            notesContinuationsByOwner: notesIndex.continuationsByOwner
        )

        // The "# Notes"/"# Bibliography" HEADING itself needs a different rule than the
        // paragraph rows above: it normally survives via the delete-then-reinsert-by-title-
        // match flow below (which already preserves its id/metadata safely), but that only
        // works if its own occurrence slot actually gets popped by a same-titled newBlocks
        // heading (see protectedHeadingIds, computed above alongside the queue). When it
        // doesn't — newBlocks omits the title entirely (the mini-Notes-stripped scenario),
        // or a colliding duplicate title consumes an earlier slot and leaves this
        // occurrence's slot unreached — protectedHeadingIds already excludes it from the
        // delete query below, so unconditionally deleting it here can no longer orphan it.

        // Every row the delete-then-reinsert logic below will NOT touch: preserved
        // (undeleted) non-heading isNotes/isBibliography rows, plus a protected
        // "# Notes"/"# Bibliography" heading (protectedHeadingIds, above). These keep
        // whatever DB row they already have — nothing below assigns them a fresh sortOrder,
        // so they'd otherwise be left at their stale original position. Collected here (in
        // original relative order, since existingBlocks is already sorted by sortOrder) so
        // step 3.5 below can re-anchor them immediately after the new content instead of
        // leaving them at a stale absolute position that can numerically collide with, or
        // fall inside, the freshly-sequenced new blocks — which previously let a newly-typed
        // paragraph land between the preserved Notes heading and its own footnote
        // definition, splitting the Notes section.
        let preservedRowIds: [String] = existingBlocks
            .filter { block in
                protectedHeadingIds.contains(block.id) ||
                ((block.isNotes || block.isBibliography) && block.blockType != .heading)
            }
            .map { $0.id }

        // Build image metadata lookup
        var imageMetaBySrc = buildImageMetadataIndex(from: existingBlocks)

        // 2. Delete blocks in range — see deleteBlocksInRange for the exact
        // never-delete predicate (non-heading isNotes/isBibliography rows, and any
        // protectedHeadingIds heading).
        try deleteBlocksInRange(
            db: db,
            projectId: projectId,
            startSortOrder: startSortOrder,
            endSortOrder: endSortOrder,
            protectedHeadingIds: protectedHeadingIds
        )

        // 2.5. Shift blocks after range to prevent sort order collisions — see
        // shiftBlocksAfterRange for why insertEnd must reserve room for
        // preservedRowIds.count too, not just newBlocks.count. preservedRowsAnchor is
        // hoisted here (rather than inlined into insertEnd below) so it can also be passed
        // to shiftBlocksAfterRange's own reservation check, and reused unchanged as
        // reanchorPreservedRows' anchorBase below — one shared value instead of the same
        // expression written out twice.
        let preservedRowsAnchor = startSortOrder + Double(newBlocks.count)
        try shiftBlocksAfterRange(
            db: db,
            projectId: projectId,
            endSortOrder: endSortOrder,
            insertEnd: preservedRowsAnchor + Double(preservedRowIds.count),
            reservation: PreservedRowReservation(
                anchor: preservedRowsAnchor,
                count: preservedRowIds.count
            )
        )

        // 3. Insert new blocks with sort orders starting at startSortOrder
        // `insertedRows` collects every row this loop actually inserts (final id, document
        // order) -- excludes anything handleMachineManagedBlock skips/merges below. Returned
        // to the caller (see this function's doc comment); a rename-flush caller resolves
        // its new zoom root from this without a second DB round trip.
        var insertedRows: [Block] = []
        var candidates: [(index: Int, key: MarkdownBlockDiff.Key)] = []   // t-b097670d: headings no title queue and no anchor took
        var bareMarkerSpots: [Int: String] = [:]   // t-47694cc4: candidate -> the bare-marker row now at its own position (applyRememberedHeadings)
        for (index, var block) in newBlocks.enumerated() {
            block.sortOrder = startSortOrder + Double(index)

            // Bibliography-skip / notes-merge-or-dedup — see handleMachineManagedBlock for
            // the exact three-way outcome (skip / merge-then-skip / fall through to normal
            // insert) this must preserve.
            if try handleMachineManagedBlock(
                db: db,
                block: block,
                notesState: &notesState
            ) {
                continue
            }

            // 4 & 5. Preserve heading ID and metadata: the zoom-root anchor (position-based,
            // see resolveAnchorHeading) wins at its own bound index, the one renamed sub-heading
            // (renameInPlacePartner) at its own; every other heading is still matched by
            // occurrence-indexed title (see applyPreservedHeading).
            var tookAnId = false
            if let resolvedAnchor, index == resolvedAnchor.newIndex {
                applyPreserved(resolvedAnchor.preserved, to: &block, restoringBibliography: true)
                tookAnId = true
            } else if let renameInPlace, index == renameInPlace.newIndex {
                applyPreserved(renameInPlace.preserved, to: &block, restoringBibliography: true)
                tookAnId = true
            } else {
                tookAnId = applyPreservedHeading(to: &block, queues: &headingsByTitle)
            }

            // 6. Preserve image metadata by imageSrc match (see applyPreservedImageMetadata).
            applyPreservedImageMetadata(to: &block, index: &imageMetaBySrc)

            try block.insert(db)
            insertedRows.append(block)
            if !tookAnId, let key = carryCandidateKey(of: block) {
                candidates.append((insertedRows.count - 1, key))
                bareMarkerSpots[insertedRows.count - 1] = bareMarkerRowId(in: existingBlocks, at: index, level: block.headingLevel)
            }
        }

        // t-b097670d: the remembered fields go onto the headings that took no id (before anything moves a row: the `sortOrder`s are
        // still the ones just inserted), and the heading rows nobody took are what the memory is told about.
        let usedTokens = try applyRememberedHeadings(
            db: db, insertedRows: &insertedRows, candidates: candidates, remembered: remembered, bareMarkerSpots: bareMarkerSpots)
        let carry = ZoomedHeadingCarry(
            removed: removedHeadingsLeft(
                in: headingsByTitle, existing: existingBlocks, protectedHeadingIds: protectedHeadingIds,
                bareMarkers: bareMarkerParagraphs(in: newBlocks)),
            usedTokens: usedTokens)

        // Any continuation row the incoming batch never claimed -- the user deleted that
        // paragraph of the footnote -- must be deleted now, before the reanchor step
        // below moves it to a fresh position and makes it look intentional. See
        // `deleteUnclaimedContinuations`'s doc comment.
        try deleteUnclaimedContinuations(db: db, notesContinuationsByOwner: notesState.notesContinuationsByOwner)

        // 3.5. Re-anchor preserved isNotes/isBibliography rows (and any protected heading,
        // see preservedRowIds above) immediately after all newly-inserted content — see
        // reanchorPreservedRows for why leaving them at a stale position can split a
        // preserved Notes section from its own footnote definitions.
        if !preservedRowIds.isEmpty {
            try reanchorPreservedRows(
                db: db,
                rowIds: preservedRowIds,
                anchorBase: preservedRowsAnchor
            )
        }

        // MUST run AFTER reanchorPreservedRows -- see insertDeferredContinuations's doc
        // comment for why placement depends on the owner's FINAL position.
        try insertDeferredContinuations(db: db, projectId: projectId, deferredByOwner: notesState.deferredNewContinuations)

        // 6. Normalize sort orders inline (atomic with delete+insert above). Trap: do not
        // merge this with the public normalizeSortOrders(projectId:) in
        // Database+BlocksReorder.swift — see renumberSortOrders for why they must stay
        // separate (a single hoisted `now` here vs. a fresh Date() per row there).
        try renumberSortOrders(db: db, projectId: projectId, now: Date())

        // Wholesale rewrite of this project's block coordinate space (zoomed re-parse) --
        // see Database+BlockWriteStamp.swift. Any editor-diff batch fetched before this
        // point now belongs to a document that no longer exists.
        try Self.stampWholeProjectForRewrite(db: db, projectId: projectId)

        try Self.recomputeSectionParents(db: db, projectId: projectId)

        return (insertedRows, carry)
    }

}
