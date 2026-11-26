//
//  Database+BlocksInsert.swift
//  final final
//
//  Editor-diff insert-path helpers for applyBlockChangesFromEditor(): sort-order
//  placement (including the bibliography- and Notes-section containment rules) and
//  Block construction for editor-created rows. Split out of Database+Blocks.swift to
//  keep that file under the project's file-length limit (see .swiftlint.yml).
//

import Foundation
import GRDB

extension ProjectDatabase {

    /// What `processEditorInserts` reads about the batch it writes (bundled to keep its parameter list short; the state it
    /// changes is passed separately, as `inout`).
    struct EditorInsertRequest {
        /// The inserts to write, in order.
        let inserts: [BlockInsert]
        let projectId: String
        /// The writer's tombstones: a late insert whose anchor a newer batch deleted re-anchors through them.
        let tombstones: [String: DeletedAnchor]
        /// The section metadata of the heading rows THIS batch deletes, by row id (t-b097670d); see `processEditorInserts`.
        let carrySources: [String: SectionMetadataCarry]

        init(
            inserts: [BlockInsert],
            projectId: String,
            tombstones: [String: DeletedAnchor] = [:],
            carrySources: [String: SectionMetadataCarry] = [:]
        ) {
            self.inserts = inserts
            self.projectId = projectId
            self.tombstones = tombstones
            self.carrySources = carrySources
        }
    }

    /// Inserts editor-created blocks (sort order, image dedup) and records each temp-ID →
    /// permanent-ID mapping.
    ///
    /// What it reads is in `request`; what it changes is `nextSortOrder`, `insertedImageSources` and three fields of `result`
    /// (`idMapping`, `reanchoredInserts`, `rejectedStaleAnchorInserts`; they used to be separate `inout` parameters). All of them are
    /// `inout`, so the caller sees every write, including when the function throws part-way through. It touches no other field of `result`.
    ///
    /// Addendum A2 (t-94369a83) §2(a): an insert whose anchor is missing at write time has
    /// two possible causes now, not one — a structural rewrite (`replaceBlocks`) that
    /// replaced every row wholesale, in which case the whole coordinate space this batch
    /// was diffed against is gone and the insert is genuinely stale; or a late/abandoned
    /// batch's insert arriving after a NEWER batch deleted its anchor specifically (while
    /// leaving the rest of the document intact), in which case `request.tombstones` lets it
    /// re-anchor onto the deleted anchor's own predecessor instead of being dropped. Both
    /// causes look identical here (anchor id resolves to nothing) — `request.tombstones` is what
    /// tells them apart: only a genuinely tombstoned anchor gets the re-anchor treatment,
    /// so a wholesale-rewrite orphan (never tombstoned) still falls through to rejection.
    ///
    /// `insertedImageSources` (imageSrc -> permanentId) is the within-batch image de-duplication map: an image insert whose `src`
    /// is already in it maps onto that row instead of creating one (catches the race where multiple inserts of the same image
    /// arrive in one sync cycle). It is a parameter, not a local, so the caller that feeds this function one insert at a time
    /// (`processEditorInsertsRenumberingIfCrowded`) decides whether the de-duplication spans the whole batch (Rich Text) or
    /// not (Markdown, which must keep two rows for two identical image lines); the plain path passes a fresh empty map.
    ///
    /// `request.carrySources` (t-b097670d): the section metadata of the heading rows THIS batch deletes, by row id (read before the deletes,
    /// in the same transaction). A heading insert that names one of them (`carryMetadataFromId`) takes its six fields; one that carries
    /// the fields by value (`carriedMetadata`, from a row deleted in an earlier save) takes those; a name that is not in
    /// `request.carrySources` (the delete was dropped or refused, so the row still exists) copies nothing.
    func processEditorInserts(
        db: Database,
        request: EditorInsertRequest,
        nextSortOrder: inout Double,
        insertedImageSources: inout [String: String],
        result: inout EditorApplyResult
    ) throws {
        let projectId = request.projectId
        let tombstones = request.tombstones
        let carrySources = request.carrySources
        for insert in request.inserts {
            var effectiveInsert = insert
            var forceUnmanaged = false
            var wasReanchored = false
            // The anchor row the insert names: `afterBlockId` or, only when the insert has neither that nor `atDocumentStart`, the
            // `beforeBlockId` of a zoomed front insert (t-ef12ff75). A missing one goes through the tombstones first. A before-anchor
            // that a newer batch deleted re-anchors AFTER the deleted row's own predecessor, which is where the new block (just before
            // the deleted row) belongs. With no tombstone an `afterBlockId` insert is rejected as stale, but a front insert is kept at
            // the end of the book (the placement it had before it named a before-anchor), so its text is not lost.
            let namedAnchorId = insert.afterBlockId ?? (insert.atDocumentStart == true ? nil : insert.beforeBlockId)
            if let rawAfterId = namedAnchorId {
                let anchorId = result.idMapping[rawAfterId] ?? rawAfterId
                if !anchorId.hasPrefix("temp-"), try Block.fetchOne(db, key: anchorId) == nil {
                    if let substitute = try resolveTombstoneChain(anchorId: anchorId, tombstones: tombstones, db: db) {
                        switch substitute {
                        case .after(let liveId):
                            effectiveInsert = insert.reanchored(afterBlockId: liveId, atDocumentStart: nil, beforeBlockId: nil)
                        case .documentStart:
                            effectiveInsert = insert.reanchored(afterBlockId: nil, atDocumentStart: true, beforeBlockId: nil)
                        }
                        forceUnmanaged = true
                        // Bug fix (t-94369a83 addendum A2 v2 judge round): counting
                        // this as reanchored HERE, before the within-batch image-dedup
                        // check below, wrongly counted a deduplicated insert too --
                        // one that never actually creates a new row (it just maps onto
                        // an already-inserted image's id). `wasReanchored` defers the
                        // actual `result.reanchoredInserts.append` until after that dedup check has
                        // had its chance to `continue` past this insert entirely.
                        wasReanchored = true
                        DebugLog.log(.data, "[Blocks] Re-anchored insert \(insert.tempId.prefix(13)): original anchor "
                            + "\(anchorId.prefix(8)) was deleted by a newer batch, substituted via tombstone chain")
                    } else if insert.afterBlockId == nil {
                        // t-ef12ff75: a zoomed front insert whose before-anchor is gone and was never tombstoned. Its text is real, typed
                        // user text, and nothing says where it belongs any more, so it takes the placement an insert with no anchor
                        // always had: the end of the book. Rejecting it as stale (the rule for an `afterBlockId`) would drop the text.
                        effectiveInsert = insert.reanchored(afterBlockId: nil, atDocumentStart: nil, beforeBlockId: nil)
                        DebugLog.log(.data, "[Blocks] Zoomed front insert \(insert.tempId.prefix(13)): before-anchor "
                            + "\(anchorId.prefix(8)) no longer exists and has no tombstone, kept at the end of the book")
                    } else {
                        result.rejectedStaleAnchorInserts.append(insert.tempId)
                        DebugLog.log(.data, "[Blocks] Rejecting stale insert \(insert.tempId.prefix(13)): anchor "
                            + "\(anchorId.prefix(8)) no longer exists (snapshot predates a structural rewrite, or "
                            + "the tombstone chain could not resolve it to a live row)")
                        continue
                    }
                }
            }
            let placement = try resolveInsertPlacement(
                db: db, insert: effectiveInsert, projectId: projectId, idMapping: result.idMapping,
                nextSortOrder: &nextSortOrder, forceUnmanaged: forceUnmanaged
            )
            var block = buildInsertedBlock(
                insert: effectiveInsert, projectId: projectId, sortOrder: placement.sortOrder,
                isBibliographyContainment: placement.isBibliography,
                isNotesContainment: placement.isNotes
            )
            let permanentId = block.id
            Self.applyCarriedSectionMetadata(to: &block, insert: effectiveInsert, carrySources: carrySources)

            // Within-batch dedup: skip duplicate image inserts in the same sync cycle
            if block.blockType == .image, let src = block.imageSrc, !src.isEmpty, let existingId = insertedImageSources[src] {
                result.idMapping[insert.tempId] = existingId
                DebugLog.log(.data, "[Blocks] Skipped duplicate image insert: \(DebugLog.fileName(src))")
                continue
            }

            if wasReanchored { result.reanchoredInserts.append(insert.tempId) }

            try block.insert(db)

            // Record image source for within-batch dedup
            if block.blockType == .image, let src = block.imageSrc, !src.isEmpty {
                insertedImageSources[src] = permanentId
            }

            // Record the mapping from temp ID to permanent ID
            result.idMapping[insert.tempId] = permanentId
        }
    }

    /// t-b097670d: a heading insert that names a heading row this batch deletes (`carryMetadataFromId`, found in `carrySources`) takes that row's
    /// six section-metadata fields; one that carries them by value (`carriedMetadata`) takes those. Nothing for any other block, and nothing for a
    /// name that is not in `carrySources` (the row is not deleted by this batch, so it still has its own fields).
    private static func applyCarriedSectionMetadata(
        to block: inout Block, insert: BlockInsert, carrySources: [String: SectionMetadataCarry]
    ) {
        guard block.blockType == .heading else { return }
        if let sourceId = insert.carryMetadataFromId, let source = carrySources[sourceId] {
            source.apply(to: &block)
        } else if let carried = insert.carriedMetadata {
            carried.apply(to: &block)
        }
    }

    /// Addendum A2 §2(a): walks the tombstone chain starting at `anchorId` (already
    /// confirmed missing from the DB) looking for a live substitute anchor. Capped at
    /// `tombstones.count` steps as a guard against a cycle. Returns nil — a counted
    /// rejection at the call site — when the anchor was never tombstoned, the chain
    /// ends at an id that is neither live nor tombstoned (e.g. a structural rewrite
    /// also removed the predecessor), or the cap is hit.
    private func resolveTombstoneChain(
        anchorId: String, tombstones: [String: DeletedAnchor], db: Database
    ) throws -> DeletedAnchor? {
        var current = anchorId
        var steps = 0
        while steps < tombstones.count {
            guard let tombstone = tombstones[current] else { return nil }
            switch tombstone {
            case .documentStart:
                return .documentStart
            case .after(let predecessor):
                if try Block.fetchOne(db, key: predecessor) != nil {
                    return .after(predecessor)
                }
                current = predecessor
                steps += 1
            }
        }
        return nil
    }

    /// Sort order plus bibliography- and Notes-containment for a resolved insert placement —
    /// all three are derived from the same anchor/next-block lookup, so `resolveInsertPlacement`
    /// computes them together instead of fetching the same rows twice.
    struct InsertPlacement {
        let sortOrder: Double
        /// Whether this insert lands "inside" the bibliography section (see
        /// `resolveInsertPlacement`'s doc comment for the exact containment rule).
        let isBibliography: Bool
        /// Whether this insert lands "inside" the Notes (footnotes) section (see
        /// `resolveInsertPlacement`'s doc comment for the exact containment rule).
        let isNotes: Bool
    }

    /// Resolves sort order (midpoint after `afterBlockId`, anchored before the first block for
    /// a literal doc-start insert, anchored before `beforeBlockId` for a zoomed view's first block (t-ef12ff75),
    /// or the shared running counter when none applies) AND
    /// whether the insert lands inside the bibliography section AND whether it lands inside
    /// the Notes (footnotes) section.
    ///
    /// Bibliography containment, not inheritance: an insert counts as "inside" the
    /// bibliography section iff its anchor block is flagged `isBibliography` AND the block
    /// immediately following the anchor (by sortOrder) is ALSO flagged `isBibliography`. An
    /// insert anchored after the LAST bibliography block (anchor flagged, but no next block,
    /// or next block unflagged) always resolves `false` — regardless of where in the document
    /// the bibliography section currently sits, `BibliographySyncService.updateBibliographyBlock`
    /// always packs its regenerated fragments strictly between the section's anchor position
    /// and whatever block already followed it there (or to the end of the document, if
    /// nothing did), so the block immediately after the LAST bibliography entry is never
    /// itself bibliography content — "user types a new trailing paragraph below the
    /// references" is the ordinary case, not an edge case, whether the section is at the
    /// document's end or was reinserted back at its prior mid-document position. Naive
    /// inheritance from the anchor alone would flag that trailing paragraph
    /// `isBibliography = true`, which is worse than doing nothing: `exportBlocks()` would
    /// silently drop it from every export, and the editor-diff delete safety net in
    /// `processEditorDeletes` would refuse to let the user delete it. This next-block
    /// requirement exists because bibliography genuinely needs it: the text immediately after
    /// the last reference is a normal, legitimate place for the user to start something new
    /// and unrelated — there is no editing action that reliably tells "one more reference" and
    /// "an unrelated new section" apart from the anchor alone.
    ///
    /// Bibliography containment is also suppressed — forced `false` regardless of
    /// anchor/next-block flags — when the INSERTED fragment is itself a heading that does NOT
    /// carry the bibliography-opening marker. Without this, pasting e.g. "## Discussion"
    /// between two flagged bibliography entries would inherit `isBibliography = true` from its
    /// surroundings, contradicting `BlockParser.sectionFlagCarriedForward`'s rule that ANY
    /// non-matching heading ends the section on a full reparse — and with real teeth here:
    /// `processEditorDeletes`'s safety net would refuse to let the user delete that heading,
    /// and the next bibliography regeneration's flagged-row `deleteAll` would remove it
    /// outright. Deliberately MARKER-ONLY (`BlockParser.hasBibliographyMarker`), not
    /// `BlockParser.isBibliographyHeading`'s broader bare-title match: this single-fragment
    /// insert path has no document context with which to tell the real bibliography heading
    /// apart from a user heading that merely shares its title (e.g. a chapter titled
    /// "Bibliography") — accepting a bare title here would flag that user heading regardless
    /// of where it's inserted, exactly the false-positive this whole fix removes. The
    /// bibliography-opening-heading case itself (e.g. a marker-carrying "# References" pasted
    /// directly) is unaffected — that one is flagged `true` independently by
    /// `buildInsertedBlock`'s own `hasBibliographyMarker` check, OR'd in below.
    ///
    /// The no-anchor branches (doc-start insert, before-anchor insert, shared-counter fallback) always resolve
    /// bibliography containment `false` — a block with no bibliography anchor on either side
    /// can never be "inside" the section by this rule.
    ///
    /// Notes containment is a SIMPLER rule than bibliography's, deliberately: an insert counts
    /// as "inside" Notes iff its anchor block is flagged `isNotes` and is not itself a
    /// heading — full stop, with no next-block requirement. That asymmetry with bibliography
    /// is correct, not an oversight: bibliography needs the next-block check because trailing
    /// text after the last reference is a normal place for the user to start something new,
    /// but there is no equivalent legitimate case for Notes. Footnote content can only ever be
    /// EXTENDED by typing into it — placing the cursor inside an existing footnote definition
    /// (including at the end of its last paragraph) and continuing to type is, definitionally,
    /// editing that footnote. A NEW footnote is never created this way: it is always created by
    /// an explicit insert-footnote command acting on body text elsewhere in the document, which
    /// inserts its own labelled `[^N]:` definition (handled independently below, and flagged on
    /// sight regardless of anchor) rather than appending unlabelled text after an existing one.
    /// So there is no legitimate editing action that produces non-footnote content anchored on
    /// an existing, non-heading Notes block — anchor-alone is sufficient evidence, and asking
    /// for a next-block signal the way bibliography does would just leave a genuine
    /// continuation unflagged for no safety benefit.
    ///
    /// Notes containment (i.e. inheriting `isNotes` from the anchor) is suppressed the same way
    /// bibliography's is — forced `false` when the INSERTED fragment is itself a heading — so
    /// that a heading pasted or typed right after the last footnote (e.g. starting a new
    /// document section) never inherits `isNotes = true` from its anchor. This suppression is
    /// about NOT inheriting from an unrelated anchor; it does not apply to a heading that IS the
    /// Notes section's own opening — see `liveInsertOpensNotesSection` below, checked
    /// independently of anchor containment for every heading insert.
    ///
    /// The no-anchor branches (doc-start insert, before-anchor insert, shared-counter fallback) always resolve
    /// Notes containment `false` too — a block with no Notes anchor can never be "inside" the
    /// section by this rule. (A doc-start or fallback-positioned heading insert is not run
    /// through `liveInsertOpensNotesSection` either — those placements are rare edge cases
    /// distinct from the ordinary anchored-insert path this fix targets, and
    /// `adoptUnflaggedNotesContinuations` remains the backstop for them too.)
    /// `forceUnmanaged`: re-anchored late inserts only (addendum A2 §2(a)/(b)). When
    /// true, forces `bibliographyContainment`/`notesContainment` to false regardless
    /// of the substitute anchor's/next-block's own flags. Containment is inferred
    /// from the ORIGINAL anchor, which `processEditorDeletes` guarantees was
    /// unmanaged (it refuses every editor delete of an `isBibliography`/`isNotes`
    /// row) — the live substitute's flags must not leak in. Scoped to
    /// `bibliographyContainment`/`notesContainment` only — `isNotesOpeningHeadingInsert`
    /// below is anchor-independent (it depends only on the INSERTED fragment's own
    /// text) and must not be touched: an insert landing at its ORIGINAL, unmanaged
    /// anchor would still get it, and zeroing the whole `isNotes` result would
    /// incorrectly unflag a re-anchored Notes-opening heading.
    func resolveInsertPlacement(
        db: Database,
        insert: BlockInsert,
        projectId: String,
        idMapping: [String: String],
        nextSortOrder: inout Double,
        forceUnmanaged: Bool = false
    ) throws -> InsertPlacement {
        let insertTrimmed = insert.markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHeadingInsert = insertTrimmed.range(of: "^(#{1,6})\\s+", options: .regularExpression) != nil
        let isNonBibliographyHeadingInsert = isHeadingInsert && !BlockParser.hasBibliographyMarker(insertTrimmed)

        let resolvedAfterId = insert.afterBlockId.map { idMapping[$0] ?? $0 }
        if let afterId = resolvedAfterId,
           let afterBlock = try Block.fetchOne(db, key: afterId) {
            // Find the next block to calculate midpoint
            let nextBlock = try Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.sortOrder > afterBlock.sortOrder)
                .order(Block.Columns.sortOrder)
                .fetchOne(db)

            let sortOrder: Double
            if let next = nextBlock {
                sortOrder = (afterBlock.sortOrder + next.sortOrder) / 2.0
            } else {
                sortOrder = afterBlock.sortOrder + 1.0
            }
            let bibliographyContainment = forceUnmanaged
                ? false : (afterBlock.isBibliography && (nextBlock?.isBibliography ?? false))
            let isBibliography = isNonBibliographyHeadingInsert ? false : bibliographyContainment
            // No next-block requirement here — see this function's doc comment for why the
            // anchor alone is sufficient evidence for Notes, unlike bibliography.
            let notesContainment = forceUnmanaged ? false : (afterBlock.isNotes && afterBlock.blockType != .heading)
            // A live-typed heading insert that IS ITSELF the Notes section's own opening must
            // not be unconditionally suppressed like every other heading insert -- unlike
            // bibliography, Notes has no persisted opening marker (see `NotesOpeningSelector`'s
            // doc comment), so the analogous "this heading opens the section itself" signal is
            // the shared `NotesOpeningSelector` evidence rule (title match at H1-or-H2 + a
            // genuine `[^N]:` definition strictly before the next heading), checked here against
            // blocks ALREADY persisted in the DB. A sibling insert later in the SAME editor-diff
            // batch (e.g. the definition line immediately below a freshly retyped heading) hasn't
            // landed yet when this runs and so can't be seen here -- that's fine: this insert's
            // own not-yet-written siblings aside, `adoptUnflaggedNotesContinuations` (run at the
            // top of every `reconcileNotesBlocks` call, i.e. every subsequent footnote-touching
            // edit) is the backstop that adopts this heading once those siblings commit, applying
            // the identical evidence rule against the by-then-complete document. Deliberately NOT
            // a provisional flag-then-retract: `NotesOpeningSelector` never selects a title match
            // with no evidence, and nothing in this codebase retracts an `isNotes` flag once set,
            // so provisionally flagging an ordinary heading merely titled "Notes" would leave it
            // permanently misflagged if no footnote ever followed it.
            let isNotesOpeningHeadingInsert = try isHeadingInsert && Self.liveInsertOpensNotesSection(
                db: db, projectId: projectId, insertTrimmed: insertTrimmed, afterSortOrder: sortOrder
            )
            let isNotes = isHeadingInsert ? isNotesOpeningHeadingInsert : notesContainment
            return InsertPlacement(sortOrder: sortOrder, isBibliography: isBibliography, isNotes: isNotes)
        } else if resolvedAfterId == nil, insert.atDocumentStart == true {
            // Block is literal ProseMirror doc position 0 — anchor it before the
            // current first block instead of falling through to append-at-end.
            let firstBlock = try Block
                .filter(Block.Columns.projectId == projectId)
                .order(Block.Columns.sortOrder)
                .fetchOne(db)
            let sortOrder = firstBlock.map { $0.sortOrder / 2.0 } ?? 1.0
            return InsertPlacement(sortOrder: sortOrder, isBibliography: false, isNotes: false)
        } else if resolvedAfterId == nil, let rawBeforeId = insert.beforeBlockId,
                  let beforeBlock = try Block.fetchOne(db, key: idMapping[rawBeforeId] ?? rawBeforeId) {
            // t-ef12ff75: the first block of a ZOOMED view (zoom mode sends no `atDocumentStart`, and there is no block before it to
            // name) names the block that follows it. Place it between that block and the row before it in the whole book, so it
            // sits directly above the zoomed heading instead of at the end of the book. Like the doc-start branch above, with no row
            // before it the row goes half way down from the top. Never Notes or bibliography: the zoomed view's first block is
            // user text above a chapter (a literal `[^N]:` line is still flagged by `buildInsertedBlock` itself).
            let previousBlock = try Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.sortOrder < beforeBlock.sortOrder)
                .order(Block.Columns.sortOrder.desc)
                .fetchOne(db)
            let sortOrder = previousBlock.map { ($0.sortOrder + beforeBlock.sortOrder) / 2.0 } ?? beforeBlock.sortOrder / 2.0
            return InsertPlacement(sortOrder: sortOrder, isBibliography: false, isNotes: false)
        } else {
            // No afterBlockId (and not atDocumentStart or a resolvable beforeBlockId), or afterBlockId present but
            // unresolvable — use the shared running counter
            let sortOrder = nextSortOrder
            nextSortOrder += 1.0
            return InsertPlacement(sortOrder: sortOrder, isBibliography: false, isNotes: false)
        }
    }

    /// Whether a live-typed heading insert, landing at `afterSortOrder`, is confirmed as a
    /// Notes-section opening by the shared `NotesOpeningSelector` rule: a title match against
    /// the document's currently-recognized Notes header name (mirrors `adoptUnflaggedNotesContinuations`'s
    /// own resolution — whatever heading is ALREADY flagged `isNotes`, else the literal default
    /// `"Notes"`) at heading level 1 or 2, AND a genuine `[^N]:` definition strictly before the
    /// next heading (or end of document). Evaluated only against blocks ALREADY persisted to the
    /// DB — see this function's call site for why a sibling insert later in the same editor-diff
    /// batch is invisible here, and why that's an accepted gap covered by a different backstop.
    private static func liveInsertOpensNotesSection(
        db: Database, projectId: String, insertTrimmed: String, afterSortOrder: Double
    ) throws -> Bool {
        let existingNotesHeaderName = try Block
            .filter(Block.Columns.projectId == projectId)
            .filter(Block.Columns.blockType == BlockType.heading.rawValue)
            .filter(Block.Columns.isNotes == true)
            .order(Block.Columns.sortOrder)
            .fetchOne(db)?.textContent
        let notesHeaderName = existingNotesHeaderName ?? "Notes"
        guard BlockParser.isNotesHeading(insertTrimmed, notesHeaderName: notesHeaderName) else {
            return false
        }
        let followingBlocks = try Block
            .filter(Block.Columns.projectId == projectId)
            .filter(Block.Columns.sortOrder > afterSortOrder)
            .order(Block.Columns.sortOrder)
            .fetchAll(db)
        // Evidence check refactored onto the shared `NotesOpeningSelector` as the
        // source-of-truth rule (was previously this function's own inline walk-forward
        // loop) -- behavior unchanged: `hasEvidence` walks `followingBlocks` in order,
        // stopping at the first heading (mirroring the old `break` on `block.blockType ==
        // .heading`) and returning `true` on the first genuine `[^N]:` definition found
        // before that, exactly like `SectionSyncService+Parsing.swift`'s
        // `confirmNotesCandidates` does for its own (line-based, not block-based) content
        // span. `isCandidateHeading` is irrelevant to a pure evidence probe, same as there.
        let followingUnits = followingBlocks.map { block -> NotesOpeningSelector.Unit in
            NotesOpeningSelector.Unit(
                isCandidateHeading: false,
                isAnyHeading: block.blockType == .heading,
                isEvidence: FootnoteSyncService.parseNotesLabel(from: block.markdownFragment) != nil
            )
        }
        return NotesOpeningSelector.hasEvidence(in: followingUnits, after: 0)
    }

    /// Builds the Block row for an editor insert: detects heading syntax (belt-and-suspenders
    /// with JS detection), marks footnote-definition/image blocks, resolves the
    /// `isBibliography` and `isNotes` flags (see `resolveInsertPlacement`'s doc comment for the
    /// containment rules `isBibliographyContainment`/`isNotesContainment` encode), and
    /// recalculates word count.
    func buildInsertedBlock(
        insert: BlockInsert, projectId: String, sortOrder: Double,
        isBibliographyContainment: Bool, isNotesContainment: Bool
    ) -> Block {
        // Detect heading from markdown content (belt-and-suspenders with JS detection)
        let blockType: BlockType
        let effectiveHeadingLevel: Int?
        let insertTrimmed = insert.markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hMatch = insertTrimmed.range(of: "^(#{1,6})\\s+", options: .regularExpression) {
            blockType = .heading
            effectiveHeadingLevel = insertTrimmed[hMatch].filter({ $0 == "#" }).count
        } else {
            blockType = BlockType(rawValue: insert.blockType) ?? .paragraph
            effectiveHeadingLevel = insert.headingLevel
        }

        let permanentId = UUID().uuidString
        let insertTextContent = blockType == .heading
            ? BlockParser.extractTextContent(from: insertTrimmed, blockType: .heading)
            : insert.textContent

        var block = Block(
            id: permanentId,
            projectId: projectId,
            sortOrder: sortOrder,
            blockType: blockType,
            textContent: insertTextContent,
            markdownFragment: insert.markdownFragment,
            headingLevel: effectiveHeadingLevel,
            // A genuinely new section_break block (the /break "text before" / "text
            // after" / "split" cases all insert one) must be flagged as a pseudo-section
            // here — fetchOutlineBlocks (the outline snapshot's rows) filters on isPseudoSection,
            // not blockType, so without this the block silently never appears in the
            // outline sidebar despite being correctly typed as .sectionBreak.
            isPseudoSection: blockType == .sectionBreak
        )
        // From the insert's markdown, not its editor `textContent` (which leaves out citations; t-0b70d1e9). A heading's `textContent` was
        // derived from the markdown above anyway, so the count agrees with the importer's.
        block.recalculateWordCount(fromMarkdown: insert.markdownFragment)

        // isBibliography: containment resolved by the caller (resolveInsertPlacement) OR'd
        // with the independent case of the inserted fragment itself carrying the
        // bibliography-opening MARKER (e.g. a marker-carrying "# References" typed/pasted
        // directly) — that heading is "inside" the section it opens regardless of anchor
        // placement. Deliberately marker-only, not `BlockParser.isBibliographyHeading`'s
        // broader bare-title match: see `resolveInsertPlacement`'s doc comment for why this
        // single-fragment path can't safely adopt a heading by title alone.
        block.isBibliography = isBibliographyContainment
            || (blockType == .heading && BlockParser.hasBibliographyMarker(insertTrimmed))

        // isNotes: containment resolved by the caller (resolveInsertPlacement) — anchored on
        // an existing, non-heading Notes block, which is sufficient evidence on its own (see
        // `resolveInsertPlacement`'s doc comment for why Notes doesn't need bibliography's
        // next-block check) — OR'd with the independent case of the inserted fragment itself
        // being a literal `[^N]:` definition line (e.g. typed or pasted directly, with no
        // existing Notes anchor to inherit from, such as the very first footnote in a fresh
        // Notes section).
        if isNotesContainment || insertTrimmed.range(of: #"^\[\^\d+\]:\s*"#, options: .regularExpression) != nil {
            block.isNotes = true
        }

        // Auto-populate image metadata from markdown for image blocks
        if blockType == .image {
            let meta = BlockParser.parseImageFragmentMeta(from: insertTrimmed)
            block.imageSrc = meta.src
            block.imageAlt = meta.alt
            block.imageCaption = meta.caption
            // Parse {width=N%} from Pandoc attributes
            block.imageWidth = BlockParser.parseImageWidthPercent(from: insertTrimmed)
        }

        // LAST, under the final type: the text a close writes for this markdown, not the editor's `textContent` (t-4eb7bfa9).
        applyTextContentFromFragment(&block, insert.markdownFragment)
        return block
    }
}

// MARK: - An insert and its own delete in one batch (t-80274c66)

/// Where a cancelled insert was to go (`cancellingInsertsDeletedInSameBatch`): its three anchors, which a kept insert chained after it takes over.
private struct CancelledInsertAnchor {
    let after: String?
    let atStart: Bool?
    let before: String?
}

extension ProjectDatabase {

    /// A second line of defence: takes out of a batch every insert whose own temp id the same batch deletes, together with that
    /// delete and any update of it. `applyBlockChangesFromEditor` runs a batch's deletes BEFORE its inserts, so such a delete would
    /// find no row and the insert would then make one: a row the editor no longer has (a paragraph made with Return and removed
    /// again before its insert was sent). The page's own fold (`applyOps` in report-outbox.ts) cancels the pair before a report
    /// leaves, so a report does not carry it: a batch's deletes come before its inserts in the fold, so only a LATER batch's delete
    /// cancels an earlier insert, and the page never builds one batch holding both.
    ///
    /// What it sees: an insert and a delete pair only when both reach `applyBlockChangesFromEditor` in ONE batch. A pair the writer's
    /// hold has already separated (`DocumentWriter.processIncomingLocked` holds an op that waits on a temp id not yet minted) is two
    /// calls by then, and is not seen. Only an id that starts with `temp-` pairs: the delete of a permanent id never does.
    ///
    /// A kept insert anchored on a cancelled one (a paste or a run of Enters chains each paragraph after the one before it) takes the
    /// cancelled insert's own anchor, `atDocumentStart` and `beforeBlockId` included; the inserts are walked in the batch's order (the
    /// order the editor chained them in), so a chain of cancelled inserts resolves itself, each one copying an anchor already resolved.
    /// A batch with no such pair comes back as it was. No id is reported for a cancelled insert: no row is made for it.
    ///
    /// The undo premise matters only for an insert that was never minted. When the earlier insert WAS minted, the writer has already
    /// turned a later delete of it into the minted id (`processIncomingLocked`, `resolve`), and nothing pairs here. For an insert
    /// that was never minted, a block the editor re-creates after the removal (an undo) must come back under a NEW temp id; if it
    /// came back under the removed one, its insert would pair with the removal's delete and be cancelled with it. The editor does
    /// give it a new id (pinned by W7 in `report-outbox-insert-delete.test.ts`).
    static func cancellingInsertsDeletedInSameBatch(_ changes: BlockChanges) -> (changes: BlockChanges, cancelled: [String]) {
        guard !changes.inserts.isEmpty, !changes.deletes.isEmpty else { return (changes, []) }
        let deleted = Set(changes.deletes)
        let cancelledIds = Set(changes.inserts.map(\.tempId).filter { $0.hasPrefix("temp-") && deleted.contains($0) })
        guard !cancelledIds.isEmpty else { return (changes, []) }

        // each cancelled temp id -> where it was to go (t-ef12ff75: a zoomed front insert's `before` is the third kind of anchor)
        var placement: [String: CancelledInsertAnchor] = [:]
        var keptInserts: [BlockInsert] = []
        var cancelled: [String] = []
        for insert in changes.inserts {
            var placed = insert
            if let anchor = insert.afterBlockId, let moved = placement[anchor] {
                placed = insert.reanchored(afterBlockId: moved.after, atDocumentStart: moved.atStart, beforeBlockId: moved.before)
            }
            if cancelledIds.contains(insert.tempId) {
                placement[insert.tempId] = CancelledInsertAnchor(
                    after: placed.afterBlockId, atStart: placed.atDocumentStart, before: placed.beforeBlockId)
                cancelled.append(insert.tempId)
            } else {
                keptInserts.append(placed)
            }
        }
        DebugLog.log(.data, "[BlockWriteStamp] insert cancelled by its own delete in the same batch: " + cancelled.joined(separator: ", "))
        let kept = BlockChanges(
            updates: changes.updates.filter { !cancelledIds.contains($0.id) },
            inserts: keptInserts,
            deletes: changes.deletes.filter { !cancelledIds.contains($0) })
        return (kept, cancelled)
    }
}
