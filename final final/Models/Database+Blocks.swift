//
//  Database+Blocks.swift
//  final final
//
//  Block CRUD operations for the block-based content model.
//

import Foundation
import GRDB

// MARK: - ProjectDatabase Block CRUD

extension ProjectDatabase {

    // MARK: - Fetch Operations

    /// Fetch all blocks for a project, sorted by sortOrder
    func fetchBlocks(projectId: String) throws -> [Block] {
        try read { db in
            try Block
                .filter(Block.Columns.projectId == projectId)
                .order(Block.Columns.sortOrder)
                .fetchAll(db)
        }
    }

    /// Lightweight count of blocks for a project (SELECT COUNT(*), no row fetching)
    func fetchBlockCount(projectId: String) throws -> Int {
        try read { db in
            try Block
                .filter(Block.Columns.projectId == projectId)
                .fetchCount(db)
        }
    }

    /// Fetch only heading blocks for outline display
    func fetchHeadingBlocks(projectId: String) throws -> [Block] {
        try read { db in
            try Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.blockType == BlockType.heading.rawValue)
                .order(Block.Columns.sortOrder)
                .fetchAll(db)
        }
    }

    /// Fetch blocks that can appear in the outline sidebar (headings + section breaks)
    func fetchOutlineBlocks(projectId: String) throws -> [Block] {
        try read { db in try Self.fetchOutlineBlocks(in: db, projectId: projectId) }
    }

    /// Title of the bibliography heading block, if a real (machine-managed) bibliography
    /// section currently exists at the `block`-table level -- the authoritative source
    /// (`BibliographySyncService` is the sole writer of `isBibliography` blocks).
    ///
    /// Exists specifically for the "first citation ever inserted" gap in
    /// `SectionSyncService.parseHeaders`'s bibliography detection (2026-08-22): that function's
    /// `existingBibTitle` parameter is normally seeded from the LEGACY `section` table's own
    /// prior state (`dbSections.first(where: { $0.isBibliography })?.title`), which is `nil`
    /// the very first time a bibliography section is created -- `section` hasn't reconciled a
    /// bibliography row yet, so there is nothing there to seed it from, even though the `block`
    /// table already has one. Falling back to THIS query lets that first resync recognize the
    /// bibliography heading immediately, instead of one sync cycle late (during which it gets
    /// reconciled as an ordinary, non-bibliography section -- a real miscount, not just a stale
    /// read, since a `section` row created that way keeps `isBibliography = false` forever
    /// unless something later happens to re-trigger the correct branch).
    func fetchBibliographyHeadingTitle(projectId: String) throws -> String? {
        try read { db in
            try Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.blockType == BlockType.heading.rawValue)
                .filter(Block.Columns.isBibliography == true)
                .order(Block.Columns.sortOrder)
                .fetchOne(db)?.textContent
        }
    }

    /// Whether ANY `isBibliography`-flagged block exists at all, regardless of `blockType` --
    /// unlike `fetchBibliographyHeadingTitle`, which filters on `blockType == .heading` and so
    /// only answers "does a bibliography HEADING exist". An orphaned entry or terminator block
    /// (non-heading) could in principle survive after its heading is removed; a caller that
    /// needs to know whether the bibliography is COMPLETELY gone (e.g. `SectionReconciler`'s
    /// `bibliographyExistsInBlocks` immortal-row check) must use this broader query instead,
    /// or it would wrongly treat "heading gone" as "bibliography gone" while an orphaned block
    /// still carries the flag.
    func hasBibliographyBlocks(projectId: String) throws -> Bool {
        try read { db in
            try Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.isBibliography == true)
                .fetchCount(db) > 0
        }
    }

    /// Title of the Notes heading block, if a real (machine-managed or evidence-adopted)
    /// Notes section currently exists at the `block`-table level — mirrors
    /// `fetchBibliographyHeadingTitle` exactly, for the same "first footnote ever
    /// inserted" gap: `SectionSyncService.parseHeaders`'s `existingNotesTitle` parameter
    /// is normally seeded from the LEGACY `section` table's own prior state
    /// (`dbSections.first(where: { $0.isNotes })?.title`), which is `nil` the very
    /// first time a Notes section is created or adopted — the `section` table hasn't
    /// reconciled a Notes row yet, so there is nothing there to seed it from, even
    /// though the `block` table already has one (e.g. freshly flagged by
    /// `NotesOpeningSelector`-backed adoption). Falling back to THIS query lets that
    /// first resync recognize the Notes heading immediately, instead of one sync cycle
    /// late.
    ///
    /// Stage C (C2) scope: this makes the title mechanism correct ONCE a section is
    /// already recognized (flagged `isNotes` on a heading row) — it does not assume any
    /// Notes-heading-rename UI exists. None does today (unlike Bibliography, which has
    /// `BibliographyHeadingRenamer`); a live rename path is a separate, deferred
    /// feature (bt t-412c9fab) and out of scope here. `ORDER BY sortOrder ASC LIMIT 1`
    /// is also `NotesOpeningSelector`'s named tie rule in its DB-query form: when more
    /// than one heading is flagged `isNotes` (two independent Notes runs — see
    /// `notesOwnershipMap`'s RUN-BOUNDARY RESET doc comment), the FIRST one in document
    /// order is the canonical title, never a level heuristic.
    func fetchNotesHeadingTitle(projectId: String) throws -> String? {
        try read { db in
            try Self.fetchNotesHeadingTitle(db: db, projectId: projectId)
        }
    }

    /// The db-level body of `fetchNotesHeadingTitle(projectId:)`, extracted verbatim
    /// (t-94369a83 Phase 3a-1a, §2.3 "db-level statics") so a caller that already holds a
    /// `Database` -- the queued whole-document write's preparation -- can read it without a
    /// second `read`. See the instance method's doc comment for the full semantics.
    static func fetchNotesHeadingTitle(db: Database, projectId: String) throws -> String? {
        try Block
            .filter(Block.Columns.projectId == projectId)
            .filter(Block.Columns.blockType == BlockType.heading.rawValue)
            .filter(Block.Columns.isNotes == true)
            .order(Block.Columns.sortOrder)
            .fetchOne(db)?.textContent
    }

    /// Whether ANY `isNotes`-flagged block exists at all, regardless of `blockType`. Mirrors
    /// `hasBibliographyBlocks` exactly, for the same reason: `SectionReconciler`'s
    /// `notesExistsInBlocks` immortal-row check needs to know whether the Notes section is
    /// COMPLETELY gone, not just whether its heading is gone.
    func hasNotesBlocks(projectId: String) throws -> Bool {
        try read { db in
            try Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.isNotes == true)
                .fetchCount(db) > 0
        }
    }

    /// Fetch a single block by ID
    func fetchBlock(id: String) throws -> Block? {
        try read { db in
            try Block.fetchOne(db, key: id)
        }
    }

    /// Fetch child blocks of a parent
    func fetchChildBlocks(parentId: String) throws -> [Block] {
        try read { db in
            try Block
                .filter(Block.Columns.parentId == parentId)
                .order(Block.Columns.sortOrder)
                .fetchAll(db)
        }
    }

    /// Fetch blocks within a sort order range (for getting blocks "under" a heading)
    func fetchBlocksInRange(
        projectId: String,
        afterSortOrder: Double,
        beforeSortOrder: Double?
    ) throws -> [Block] {
        try read { db in
            var query = Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.sortOrder > afterSortOrder)

            if let before = beforeSortOrder {
                query = query.filter(Block.Columns.sortOrder < before)
            }

            return try query.order(Block.Columns.sortOrder).fetchAll(db)
        }
    }

    // MARK: - Insert/Update Operations

    /// Insert a new block
    func insertBlock(_ block: Block) throws {
        var block = block
        try write { db in
            try block.insert(db)
        }
    }

    /// Update an existing block
    func updateBlock(_ block: Block) throws {
        var updated = block
        updated.updatedAt = Date()
        try write { db in
            try updated.update(db)
        }
    }

    /// Update block status (for heading blocks)
    func updateBlockStatus(id: String, status: SectionStatus?) throws {
        let statusValue = status.map { $0 == .final_ ? "final" : $0.rawValue }
        try write { db in
            try db.execute(
                sql: "UPDATE block SET status = ?, updatedAt = ? WHERE id = ?",
                arguments: [statusValue, Date(), id]
            )
        }
    }

    /// Update block word goal
    func updateBlockWordGoal(id: String, goal: Int?) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE block SET wordGoal = ?, updatedAt = ? WHERE id = ?",
                arguments: [goal, Date(), id]
            )
        }
    }

    /// Update block goal type
    func updateBlockGoalType(id: String, goalType: GoalType) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE block SET goalType = ?, updatedAt = ? WHERE id = ?",
                arguments: [goalType.rawValue, Date(), id]
            )
        }
    }

    /// Update block aggregate goal
    func updateBlockAggregateGoal(id: String, goal: Int?) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE block SET aggregateGoal = ?, updatedAt = ? WHERE id = ?",
                arguments: [goal, Date(), id]
            )
        }
    }

    /// Update block aggregate goal type
    func updateBlockAggregateGoalType(id: String, goalType: GoalType) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE block SET aggregateGoalType = ?, updatedAt = ? WHERE id = ?",
                arguments: [goalType.rawValue, Date(), id]
            )
        }
    }

    /// Update block tags
    func updateBlockTags(id: String, tags: [String]?) throws {
        let tagsString: String?
        if let tags = tags {
            let tagsData = try JSONEncoder().encode(tags)
            tagsString = String(data: tagsData, encoding: .utf8)
        } else {
            tagsString = nil
        }
        try write { db in
            try db.execute(
                sql: "UPDATE block SET tags = ?, updatedAt = ? WHERE id = ?",
                arguments: [tagsString, Date(), id]
            )
        }
    }

    // MARK: - Delete Operations

    /// Delete a block by ID
    func deleteBlock(id: String) throws {
        try write { db in
            try Block.deleteOne(db, key: id)
        }
    }

    /// Delete all blocks for a project
    func deleteAllBlocks(projectId: String) throws {
        try write { db in
            try Block
                .filter(Block.Columns.projectId == projectId)
                .deleteAll(db)
        }
    }

    // MARK: - Bulk Operations

    /// Legacy, UNGUARDED entry point. Kept verbatim in signature and behaviour for the
    /// existing test call sites that apply a hand-built batch with no editor-report pipeline
    /// behind it. Production never reaches this: `BlockSyncService` is the only
    /// production caller and always passes a real stamp.
    @discardableResult
    func applyBlockChangesFromEditor(_ changes: BlockChanges, for projectId: String) throws -> [String: String] {
        try applyBlockChangesFromEditor(changes, for: projectId, stamp: .unguarded).idMapping
    }

    // MARK: - applyBlockChangesFromEditor Helpers

    /// Deletes editor-diff-requested blocks, rejecting stale deletes of machine-managed rows.
    /// Returns the ids actually deleted (a refused bibliography/notes delete is excluded).
    @discardableResult
    func processEditorDeletes(db: Database, deletes: [String]) throws -> [String] {
        var deleted: [String] = []
        for id in deletes {
            // Safety net: Notes and Bibliography rows are machine-managed by their sync
            // services (FootnoteSyncService / BibliographySyncService), which perform their
            // own deletions inside their own transactions. A delete arriving via the editor
            // diff for one of these rows is a stale-diff artifact — reject it.
            if let existing = try Block.fetchOne(db, key: id), existing.isBibliography || existing.isNotes {
                let kind = existing.isNotes ? "notes" : "bibliography"
                DebugLog.log(.data, "[Database+Blocks] Rejecting editor-diff delete of \(kind) block: \(id.prefix(8))")
                continue
            }
            if try Block.deleteOne(db, key: id) {
                deleted.append(id)
            } else {
                DebugLog.log(.data, "[Database+Blocks] editor delete of missing row \(id.prefix(8)) — not counted")
            }
        }
        return deleted
    }

    // Editor-insert placement helpers (processEditorInserts, InsertPlacement,
    // resolveInsertPlacement, buildInsertedBlock) live in Database+BlocksInsert.swift —
    // split out to keep this file under the project's file-length limit.

    /// Applies editor-diff updates: existing blocks are patched, temp-ID blocks are resolved via idMapping, and unmatched updates are logged.
    /// Returns the ids actually written (a refused bibliography/notes-label update is excluded).
    @discardableResult
    func processEditorUpdates(db: Database, updates: [BlockUpdate], idMapping: [String: String]) throws -> [String] {
        var written: [String] = []
        for update in updates {
            if var block = try Block.fetchOne(db, key: update.id) {
                if try applyUpdateToExistingBlock(db: db, block: &block, update: update) {
                    written.append(update.id)
                }
            } else if update.id.hasPrefix("temp-") {
                try applyUpdateToTempIdBlock(db: db, update: update, idMapping: idMapping)
                if let resolved = idMapping[update.id] { written.append(resolved) }
            } else {
                DebugLog.log(.data, "[Database+Blocks] Warning: Block not found for update: \(update.id)")
            }
        }
        return written
    }

    /// Applies an editor update to an already-fetched block: rejects bibliography/notes
    /// safety-net updates, then patches text content, type transitions, and heading level.
    /// Returns `true` when the update was actually written, `false` when a safety net
    /// refused it.
    @discardableResult
    func applyUpdateToExistingBlock(db: Database, block: inout Block, update: BlockUpdate) throws -> Bool {
        // Safety net: never overwrite bibliography blocks via editor sync
        // Bibliography content is machine-generated by BibliographySyncService
        if block.isBibliography {
            DebugLog.log(.data, "[Database+Blocks] Rejecting update to bibliography block: \(update.id.prefix(8))")
            return false
        }
        // Safety net: never let a stale editor diff revert or destroy a Notes row's
        // footnote label. Legitimate definition-text edits (label unchanged) are allowed —
        // the forced-flush pipeline in handleFootnoteInsertedImmediate depends on them.
        // A label change here means JS held a pre-rename view (reconcileNotesBlocks renames
        // labels in place, keeping the same block id), so reject it.
        // Note: a user manually retyping an existing Notes row's label in place is
        // indistinguishable from this stale-rename-revert signature and will also be
        // silently rejected — accepted trade-off, same category as the manual-deletion
        // callout below.
        // (Checked: this guard cannot be bypassed via a markdownFragment == nil,
        // textContent-only update. block-sync-plugin.ts's detectChanges always sets
        // markdownFragment via getMarkdownFragment(newBlock) — a non-optional string —
        // whenever it enqueues a pendingUpdate, so the editor diff never omits it.)
        if block.isNotes, let incomingFragment = update.markdownFragment {
            let currentLabel = FootnoteSyncService.parseNotesLabel(from: block.markdownFragment)?.label
            let incomingLabel = FootnoteSyncService.parseNotesLabel(from: incomingFragment)?.label
            if incomingLabel != currentLabel {
                DebugLog.log(
                    .data,
                    "[Database+Blocks] Rejecting label-changing update to notes block: " +
                    "\(update.id.prefix(8)) (\(currentLabel ?? "nil")→\(incomingLabel ?? "nil"))"
                )
                return false
            }
        }
        // Block found - apply updates
        if let textContent = update.textContent {
            block.textContent = textContent
            let oldWC = block.wordCount
            block.recalculateWordCount()
            logWordCountChange(block: block, oldWordCount: oldWC)
        }
        if let markdownFragment = update.markdownFragment {
            applyMarkdownFragmentTransition(block: &block, markdownFragment: markdownFragment, update: update)
        }
        // The editor's own type (paragraph ↔ list/quote/code/table), AFTER the fragment transition so it cannot undo it.
        applyEditorBlockType(update.blockType, to: &block)
        if let headingLevel = update.headingLevel {
            block.headingLevel = headingLevel
        }
        // LAST, so it wins over the textContent-based recounts above (t-0b70d1e9): the update's markdown still holds the citations
        // that the editor's `textContent` leaves out. An update with no fragment keeps the count taken from its text.
        // The stored text then becomes what a close writes for the same markdown, under the final type (t-4eb7bfa9).
        if let markdownFragment = update.markdownFragment {
            recountWordsFromFragment(&block, markdownFragment)
            applyTextContentFromFragment(&block, markdownFragment)
        }

        block.updatedAt = Date()
        try block.update(db)
        return true
    }

    /// Counts `block`'s words from the update's markdown (`Block.recalculateWordCount(fromMarkdown:)`) and logs the change.
    func recountWordsFromFragment(_ block: inout Block, _ markdownFragment: String) {
        let oldWC = block.wordCount
        block.recalculateWordCount(fromMarkdown: markdownFragment)
        logWordCountChange(block: block, oldWordCount: oldWC, tag: "fragment")
    }

    /// Applies the block-type transition implied by an updated fragment (new heading/section
    /// break/hr, or a revert away from one), then re-derives image metadata unconditionally.
    private func applyMarkdownFragmentTransition(block: inout Block, markdownFragment: String, update: BlockUpdate) {
        block.markdownFragment = markdownFragment
        // Detect block type changes from content (e.g., paragraph → heading from paste)
        let trimmed = markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines)

        if !applyDetectedTypeFromContent(block: &block, trimmed: trimmed, update: update) {
            applyTypeReversionIfNoLongerMatches(block: &block)
        }

        // Re-extract image width AND caption/alt from the updated fragment
        // (unconditional: clears if removed). This path fires for things like
        // ProseMirror undo/redo of a caption/alt edit, which doesn't go through
        // the dedicated "update image meta" message — export reads the
        // imageCaption/imageAlt DB columns (not live document text), so without
        // this an export could keep showing a stale caption/alt the editor no
        // longer displays.
        if block.blockType == .image {
            block.imageWidth = BlockParser.parseImageWidthPercent(from: trimmed)
            let meta = BlockParser.parseImageFragmentMeta(from: trimmed)
            block.imageAlt = meta.alt
            block.imageCaption = meta.caption
        }
    }

    /// Detects a paragraph → heading/section-break/horizontal-rule transition (a rule row still holding a rule stays one) and applies it.
    /// Returns true if applied.
    private func applyDetectedTypeFromContent(block: inout Block, trimmed: String, update: BlockUpdate) -> Bool {
        if let match = trimmed.range(of: "^(#{1,6})\\s+", options: .regularExpression),
           !MarkdownUtils.isGhostImageMarkdown(String(trimmed[match.upperBound...])) {
            let hashes = trimmed[match].filter { $0 == "#" }
            block.blockType = .heading
            block.headingLevel = hashes.count
            block.isPseudoSection = false
            // Strip heading prefix from textContent for sidebar display
            if let textContent = update.textContent, textContent.hasPrefix("#") {
                block.textContent = BlockParser.extractTextContent(from: trimmed, blockType: .heading)
                let oldWC = block.wordCount
                block.recalculateWordCount()
                logWordCountChange(block: block, oldWordCount: oldWC, tag: "→heading")
            }
            return true
        } else if BlockParser.isSectionBreakMarker(trimmed) {
            // paragraph → section_break in-place conversion (bare /break on an
            // empty paragraph reaches here as an UPDATE, not an INSERT — see
            // block-id-plugin.ts phase1CanClaim: section_break is not in
            // ATOMIC_BLOCK_TYPES, so the exact-offset claim keeps the paragraph's
            // existing block ID). Without isPseudoSection=true here, the block
            // never satisfies fetchOutlineBlocks' (the outline snapshot's) filter and
            // silently never appears in the outline sidebar.
            //
            // isSectionBreakMarker (not `trimmed ==`) matches the marker as the
            // block's first line too, not only the marker alone — see its doc
            // comment in BlockParser+Classification.swift for why a marker-then-body shape on
            // one block/node is real and reachable, not hypothetical.
            block.blockType = .sectionBreak
            block.headingLevel = nil
            block.isPseudoSection = true
            block.textContent = ""
            let oldWC = block.wordCount
            block.recalculateWordCount()
            logWordCountChange(block: block, oldWordCount: oldWC, tag: "→sectionBreak")
            return true
        } else if block.blockType == .paragraph || block.blockType == .horizontalRule,
                  trimmed.range(of: "^[-*_]{3,}$", options: .regularExpression) != nil {
            // paragraph → horizontal_rule in-place conversion (typing "---"
            // character-by-character into an EXISTING paragraph reaches here as
            // an UPDATE, not an INSERT — see block-id-plugin.ts phase1CanClaim: hr
            // is not in ATOMIC_BLOCK_TYPES and the block count doesn't change, so
            // the exact-offset claim keeps the paragraph's existing block ID.
            // Without this branch the row silently stayed a paragraph with
            // markdownFragment '---' and the next sync minted a duplicate hr insert.
            //
            // Scope:
            // - Paragraph (or an existing rule row, which stays one; see the Markdown
            //   bullet below) only, by construction (the `block.blockType` guard
            //   above): a code_block's markdownFragment is always fence-wrapped
            //   ("```lang\n…\n```", see nodeToMarkdownFragment in
            //   block-sync-plugin.ts) so it could never trim down to bare dashes
            //   even without this guard — the explicit check is defensive
            //   belt-and-suspenders against a future serializer change, and it also
            //   protects blockquote/list/table/heading/image/math rows the same way.
            // - Escape handling matches the thematic-break detector in
            //   BlockParser+Classification.swift (`fencedOrQuotedType`, identical
            //   `^[-*_]{3,}$` pattern) exactly — ANY leading backslash (e.g. `\---`)
            //   fails the anchored match on both sides, so literal escaped dashes are
            //   never misread as a rule. This branch deliberately does not invent
            //   different escape semantics.
            // - All three CommonMark thematic-break characters (-, *, _) are
            //   covered — same `{3,}` character class as
            //   BlockParser+Classification.swift, not a narrower "---"-only pattern.
            // - Reached from both editors: Rich Text's block reports (ReportApplier,
            //   then BlockSyncService.applyFetchedBatch) and Markdown mode's per-block
            //   writer (MarkdownBlockDiff batches applied by DocumentWriter). In
            //   Markdown mode MarkdownBlockDiff ordinarily pairs a removed row only
            //   with a new block of the same type (pairMovedNotes pairs Notes
            //   paragraphs by footnote slot, with no type check), and the parse types
            //   a lone all-dashes line a rule (BlockParser+Classification.swift), so
            //   that line ordinarily arrives as a delete plus an insert, not as this
            //   update. The exception is a rule row edited into another rule line
            //   ("---" into "-----", "***" or "___", or back): both lines are rules, so
            //   they pair as an update of the existing row. The guard above takes a row
            //   that is already a rule, so it stays a rule (no text, no words) and is not
            //   handed to applyTypeReversionIfNoLongerMatches, which would retype it a
            //   paragraph (t-fd0d907e). Front matter made only
            //   of `key: value` lines ("---", "key: value", "---") is one multi-line
            //   paragraph and does not match the anchored pattern, so its row keeps
            //   its text and type. Front matter with list values is split by the
            //   splitter (see the board). MarkdownThematicBreakRoundTripTests pins the
            //   `key: value` case and the lone-line case.
            block.blockType = .horizontalRule
            block.headingLevel = nil
            block.textContent = ""
            let oldWC = block.wordCount
            block.recalculateWordCount()
            logWordCountChange(block: block, oldWordCount: oldWC, tag: "→horizontalRule")
            return true
        }
        return false
    }

    /// Reverts a block to a plain paragraph when its fragment no longer matches its current
    /// specialized type (heading/horizontal-rule/section-break).
    private func applyTypeReversionIfNoLongerMatches(block: inout Block) {
        if block.blockType == .heading {
            // Was heading but no longer has heading syntax
            block.blockType = .paragraph
            block.headingLevel = nil
            // Type changed: recalculate against the new type's rules
            let oldWC = block.wordCount
            block.recalculateWordCount()
            logWordCountChange(block: block, oldWordCount: oldWC, tag: "→paragraph")
        } else if block.blockType == .horizontalRule {
            // Defensive symmetry with the heading/sectionBreak reverse cases above:
            // user backspaces into an existing hr row, turning "---" back into
            // plain text that no longer matches the thematic-break pattern.
            block.blockType = .paragraph
            block.headingLevel = nil
            let oldWC = block.wordCount
            block.recalculateWordCount()
            logWordCountChange(block: block, oldWordCount: oldWC, tag: "→paragraph:fromHorizontalRule")
        } else if block.blockType == .sectionBreak {
            // Defensive symmetry: a section_break block is a leaf node with no
            // editable content in the ProseMirror schema, so this branch is
            // believed unreachable via normal editing; kept defensively —
            // reachability via deleting the sole/last section_break, causing
            // ProseMirror to backfill an empty paragraph at the same offset
            // (which could claim the section_break's block id via the normal
            // UPDATE path, since section_break isn't in ATOMIC_BLOCK_TYPES and
            // meaningfulTextOverlap treats empty↔empty as a valid claim), is
            // plausible but unverified. Kept so isPseudoSection can never drift
            // out of sync with blockType if that path exists.
            block.blockType = .paragraph
            block.isPseudoSection = false
            let oldWC = block.wordCount
            block.recalculateWordCount()
            logWordCountChange(block: block, oldWordCount: oldWC, tag: "→paragraph:fromSectionBreak")
        }
    }

    /// Handles a temp-ID update: merges into a block inserted earlier this batch, applies a
    /// defensive update if the temp ID still names a row, or drops it as stale.
    private func applyUpdateToTempIdBlock(db: Database, update: BlockUpdate, idMapping: [String: String]) throws {
        // Check if this temp ID was already inserted (and assigned a permanent ID)
        if let permanentId = idMapping[update.id],
           var existingBlock = try Block.fetchOne(db, key: permanentId) {
            try mergeUpdateIntoInsertedBlock(db: db, existingBlock: &existingBlock, update: update, permanentId: permanentId)
        } else if var existingBlock = try Block.fetchOne(db, key: update.id) {
            // Block exists with temp ID (defensive)
            try applyDefensiveTempIdUpdate(db: db, existingBlock: &existingBlock, update: update)
        } else {
            // Stale temp ID — block was already confirmed to a permanent ID
            // by an earlier batch. Drop the update safely.
            // This fires only if both Fix 1 (JS remap) and Fix 2 (Swift resolution) failed.
            DebugLog.log(.data, "[Database+Blocks] Dropping stale temp update: \(update.id) (no matching block)")
        }
    }

    /// Update the already-inserted block with newer content
    private func mergeUpdateIntoInsertedBlock(db: Database, existingBlock: inout Block, update: BlockUpdate, permanentId: String) throws {
        if let textContent = update.textContent {
            existingBlock.textContent = textContent
            let oldWC = existingBlock.wordCount
            existingBlock.recalculateWordCount()
            logWordCountChange(block: existingBlock, oldWordCount: oldWC, tag: "merged")
        }
        if let markdownFragment = update.markdownFragment {
            existingBlock.markdownFragment = markdownFragment
            let trimmed = markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines)
            // paragraph ↔ horizontal_rule conversion + image-meta re-derivation — see
            // applyHorizontalRuleToggleAndImageMeta's doc comment for the shared logic. This
            // merge path is hit instead of the primary update path when a temp-ID block's
            // permanent-ID confirmation races an in-flight "---" edit (see the "Fix 1 (JS
            // remap) and Fix 2 (Swift resolution)" comment on the stale-temp-id branch above).
            applyHorizontalRuleToggleAndImageMeta(block: &existingBlock, trimmed: trimmed)
        }
        applyEditorBlockType(update.blockType, to: &existingBlock)   // after the fragment step, as in the primary path
        if let headingLevel = update.headingLevel {
            existingBlock.headingLevel = headingLevel
        }
        // LAST, as in the primary path: the fragment's count wins over the textContent-based one (citations; t-0b70d1e9).
        if let markdownFragment = update.markdownFragment {
            recountWordsFromFragment(&existingBlock, markdownFragment)
            applyTextContentFromFragment(&existingBlock, markdownFragment)   // t-4eb7bfa9, as in the primary path
        }
        existingBlock.updatedAt = Date()
        try existingBlock.update(db)
        DebugLog.log(.data, "[Database+Blocks] Merged temp update into insert: \(update.id) → \(permanentId)")
    }

    /// Block exists with temp ID (defensive)
    private func applyDefensiveTempIdUpdate(db: Database, existingBlock: inout Block, update: BlockUpdate) throws {
        if let textContent = update.textContent {
            existingBlock.textContent = textContent
            let oldWC = existingBlock.wordCount
            existingBlock.recalculateWordCount()
            logWordCountChange(block: existingBlock, oldWordCount: oldWC, tag: "defensive")
        }
        if let markdownFragment = update.markdownFragment {
            existingBlock.markdownFragment = markdownFragment
            let trimmed = markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines)
            // paragraph ↔ horizontal_rule conversion + image-meta re-derivation — see the
            // merge path above for why a temp-ID block can reach this defensive path too.
            applyHorizontalRuleToggleAndImageMeta(block: &existingBlock, trimmed: trimmed)
        }
        applyEditorBlockType(update.blockType, to: &existingBlock)
        if let headingLevel = update.headingLevel {
            existingBlock.headingLevel = headingLevel
        }
        // LAST, as in the primary path (t-0b70d1e9; the stored text, t-4eb7bfa9).
        if let markdownFragment = update.markdownFragment {
            recountWordsFromFragment(&existingBlock, markdownFragment)
            applyTextContentFromFragment(&existingBlock, markdownFragment)
        }
        existingBlock.updatedAt = Date()
        try existingBlock.update(db)
    }

    /// Paragraph ↔ horizontal-rule conversion plus image-meta re-derivation, shared by the
    /// merge/defensive update paths (their bodies were textually identical before this split).
    /// A rule row whose fragment is still a rule stays one (t-fd0d907e, as in `applyDetectedTypeFromContent`).
    private func applyHorizontalRuleToggleAndImageMeta(block: inout Block, trimmed: String) {
        if block.blockType == .paragraph || block.blockType == .horizontalRule,
           trimmed.range(of: "^[-*_]{3,}$", options: .regularExpression) != nil {
            block.blockType = .horizontalRule
            block.headingLevel = nil
            block.textContent = ""
            block.recalculateWordCount()
        } else if block.blockType == .horizontalRule {
            block.blockType = .paragraph
            block.headingLevel = nil
            block.recalculateWordCount()
        }
        if block.blockType == .image {
            block.imageWidth = BlockParser.parseImageWidthPercent(from: trimmed)
            let meta = BlockParser.parseImageFragmentMeta(from: trimmed)
            block.imageAlt = meta.alt
            block.imageCaption = meta.caption
        }
    }

    /// Logs a `[Blocks:edit...]` word-count change when recalculation altered the block's
    /// count, mirroring the log line each type-transition branch above used to emit inline.
    func logWordCountChange(block: Block, oldWordCount: Int, tag: String = "") {
        guard oldWordCount != block.wordCount else { return }
        let id8 = String(block.id.prefix(8))
        let label = tag.isEmpty ? "[Blocks:edit]" : "[Blocks:edit:\(tag)]"
        DebugLog.log(.data, "\(label) block=\(id8) oldWC=\(oldWordCount) newWC=\(block.wordCount)")
    }

    // MARK: - Image Deduplication

    /// Remove adjacent duplicate image blocks (same markdownFragment in consecutive sort order positions).
    /// Keeps the first occurrence, deletes the rest. Only affects blocks that are consecutive by array index
    /// when sorted by sortOrder — legitimately repeated images with distant sort orders are preserved.
    func deduplicateAdjacentImageBlocks(projectId: String) throws {
        try write { db in
            let imageBlocks = try Block
                .filter(Block.Columns.projectId == projectId)
                .filter(Block.Columns.blockType == BlockType.image.rawValue)
                .order(Block.Columns.sortOrder)
                .fetchAll(db)

            guard imageBlocks.count > 1 else { return }

            var idsToDelete: [String] = []
            var previousSrc: String?

            for block in imageBlocks {
                let src = block.imageSrc ?? ""
                if !src.isEmpty && src == previousSrc {
                    idsToDelete.append(block.id)
                } else {
                    previousSrc = src
                }
            }

            if !idsToDelete.isEmpty {
                try Block.deleteAll(db, keys: idsToDelete)
                DebugLog.always("[Blocks] Removed \(idsToDelete.count) duplicate image blocks from project \(projectId.prefix(8))")
                for id in idsToDelete {
                    DebugLog.log(.data, "[Blocks] Deleted duplicate image block: \(id.prefix(8))")
                }
            }
        }
    }

    // MARK: - Image Metadata

    /// Update image metadata for a block (caption, alt text, width)
    func updateBlockImageMeta(
        id: String,
        imageSrc: String? = nil,
        imageAlt: String? = nil,
        imageCaption: String? = nil,
        imageWidth: Int? = nil
    ) throws {
        try write { db in
            guard var block = try Block.fetchOne(db, key: id) else {
                DebugLog.log(.data, "[Database+Blocks] Block not found for image meta update: \(id)")
                return
            }

            if let src = imageSrc {
                block.imageSrc = src
            }
            if let alt = imageAlt {
                block.imageAlt = alt
            }
            if let caption = imageCaption {
                block.imageCaption = caption
            }
            if let width = imageWidth {
                block.imageWidth = width
                // KEY FIX: Also encode width in the markdown fragment so it survives round-trips
                block.markdownFragment = Self.updateWidthInMarkdown(block.markdownFragment, width: width)
                DebugLog.log(.image, "[updateBlockImageMeta] id=\(id.prefix(8)) width=\(width) fragment=\(DebugLog.docText(block.markdownFragment))")
            }

            block.updatedAt = Date()
            try block.update(db)
        }
    }

    /// Update or insert `{width=N%}` in a markdown fragment containing an image.
    /// - Has `{...width=N%...}` → update the number
    /// - Has `{...}` without width → insert `width=N%` before `}`
    /// - No `{...}` after image → append `{width=N%}`
    /// - No image pattern → return unchanged
    static func updateWidthInMarkdown(_ fragment: String, width: Int) -> String {
        // Find the image pattern: ![...](...) — capture range for reuse in Case 3
        guard let imageRange = fragment.range(of: #"!\[[^\]]*\]\([^)]+\)"#, options: .regularExpression) else {
            return fragment
        }

        // Case 1: Already has {width=N%} — update the number
        if let existing = fragment.range(
            of: #"(\{[^}]*width=)\d+(%[^}]*\})"#,
            options: .regularExpression
        ) {
            let match = String(fragment[existing])
            // Replace just the digits between width= and %
            if let updated = match.range(of: #"(?<=width=)\d+(?=%)"#, options: .regularExpression) {
                var result = fragment
                let globalRange = result.range(of: match)!
                var newMatch = match
                newMatch.replaceSubrange(updated, with: "\(width)")
                result.replaceSubrange(globalRange, with: newMatch)
                return result
            }
        }

        // Case 2: Has {...} without width — insert width=N% before }
        // Find the LAST occurrence of {...} after the image pattern
        if let braceRange = fragment.range(of: #"\{[^}]*\}"#, options: [.regularExpression, .backwards]) {
            var result = fragment
            let braceStr = String(fragment[braceRange])
            let insertPos = braceStr.index(before: braceStr.endIndex)
            var newBrace = braceStr
            let prefix = braceStr.count > 2 ? " " : ""  // Add space if there's existing content
            newBrace.insert(contentsOf: "\(prefix)width=\(width)%", at: insertPos)
            result.replaceSubrange(braceRange, with: newBrace)
            return result
        }

        // Case 3: No {...} — append {width=N%} after image (reuse imageRange from guard)
        var result = fragment
        result.insert(contentsOf: "{width=\(width)%}", at: imageRange.upperBound)
        return result
    }

}
