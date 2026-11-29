//
//  Database+BlocksReplace+Preservation.swift
//  final final
//
//  Block replace helpers: heading/image metadata preservation. Extracted from
//  Database+BlocksReplace.swift, which owns the two main entry points (replaceBlocks,
//  replaceBlocksInRange). No-db-parameter helpers only — see
//  Database+BlocksReplace+RowOps.swift for the live-db row mutation helpers.
//

import Foundation
import GRDB

// MARK: - Replace Helpers (Preservation)

/// Mechanical extractions from `replaceBlocks` and `replaceBlocksInRange`
/// (`Database+BlocksReplace.swift`) — no behavior change from the originals. Split-internal
/// helpers of those two entry points, not general-purpose API: every method below is
/// `internal` rather than `private` ONLY because Swift has no cross-file `fileprivate`
/// equivalent that would let the entry-point file call them — the same scope this whole
/// extension used to enforce via a single `private extension ProjectDatabase` before the
/// file_length split. Do not call these from outside this replace-helpers trio of files.
extension ProjectDatabase {

    // MARK: Image metadata

    /// Build a src -> preserved-metadata lookup from existing image blocks (used for the
    /// imageWidth/imageCaption gap-fill during block replacement).
    static func buildImageMetadataIndex(from existingBlocks: [Block]) -> [String: ImageMeta] {
        var imageMetaBySrc: [String: ImageMeta] = [:]
        for block in existingBlocks where block.blockType == .image {
            if let src = block.imageSrc, !src.isEmpty {
                imageMetaBySrc[src] = ImageMeta(
                    imageCaption: block.imageCaption,
                    imageWidth: block.imageWidth
                )
            }
        }
        return imageMetaBySrc
    }

    /// Extract a caption from a leading `<!-- caption: ... -->` comment line in a markdown
    /// fragment (legacy pre-`BlockParser.parseImageFragmentMeta` format). Anchored (`^`) so
    /// this can only match a comment immediately preceding the image, not one appearing
    /// anywhere else in the fragment. Returns nil if no such comment is present.
    static func extractLegacyImageCaption(from fragment: String) -> String? {
        let frag = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let captionRange = frag.range(
            of: #"^<!--\s*caption:\s*(.*?)\s*-->"#, options: .regularExpression
        ) else {
            return nil
        }
        let fullMatch = String(frag[captionRange])
        guard let textRange = fullMatch.range(
            of: #"(?<=caption:\s).*?(?=\s*-->)"#, options: .regularExpression
        ) else {
            return nil
        }
        return String(fullMatch[textRange])
    }

    /// Preserve image metadata by imageSrc match: legacy-caption gap-fill, then
    /// imageWidth/imageCaption gap-fill from the existing-blocks index (first-match-wins).
    /// Returns whether `block` was an image block with a usable src — i.e. whether the
    /// gap-fill logic actually ran — so a caller that only logs for real image blocks
    /// (`replaceBlocks`) knows when to log. `replaceBlocksInRange` has no such log and
    /// simply discards the result.
    @discardableResult
    static func applyPreservedImageMetadata(to block: inout Block, index: inout [String: ImageMeta]) -> Bool {
        guard block.blockType == .image, let src = block.imageSrc, !src.isEmpty else { return false }

        // Legacy migration only: recover a caption from a leading
        // <!-- caption: ... --> comment line, same guard as the gap-fill block
        // below (only if the parser hasn't already set imageCaption — new-format
        // fragments set it, even to "", via BlockParser.parseImageFragmentMeta) and
        // anchored (`^`) so this can only match a comment immediately preceding the
        // image, not one appearing anywhere else in the fragment.
        if block.imageCaption == nil, let legacyCaption = extractLegacyImageCaption(from: block.markdownFragment) {
            block.imageCaption = legacyCaption
        }

        // Gap-fill only: don't overwrite parser-extracted values with stale DB cache
        if let meta = index[src] {
            if block.imageWidth == nil, let width = meta.imageWidth {
                block.imageWidth = width
            }
            if block.imageCaption == nil, let caption = meta.imageCaption {
                block.imageCaption = caption
            }
            index.removeValue(forKey: src)  // first-match-wins
        }

        return true
    }

    // MARK: Heading pop-queue

    /// The key a heading is matched by when a stored heading row is paired with a parsed one by its title: the FIRST line of its
    /// `textContent`. A row the Markdown splitter wrote before t-9d78789e can hold the heading line and a body line typed straight
    /// under it (`# H\nText`, text `H\nText`); the parse of the same text now gives the heading `H` and a separate paragraph `Text`.
    /// Keyed by the whole text the two would never meet, the heading would lose its id, status, tags and goals at the next
    /// whole-document write, and a title that is not a heading line's own text (`H\nText` against `H`) would also fail the
    /// anchor checks of `resolveAnchorHeading`. Every comparison of a stored heading's title with a parsed one in the
    /// `Database+BlocksReplace*` files goes through this one function, and so does the one in
    /// `SnapshotService.resolveFlatSectionTarget` (a stored heading against the section table's title). A heading with no newline in
    /// its text (every heading the splitter writes today) is its own key.
    static func headingTitleKey(_ textContent: String) -> String {
        guard let newline = textContent.firstIndex(of: "\n") else { return textContent }
        return String(textContent[..<newline])
    }

    /// Preserve heading ID and metadata by occurrence-indexed title match: pop the front of
    /// this title's queue and apply id + metadata from that SAME popped entry in one branch
    /// (not two separate lookups), so they can never come from two different existing
    /// occurrences of the same title. A unique title has a one-element queue, which behaves
    /// exactly like the old first-match-wins.
    /// - Parameter restoringBibliography: Whether a preserved `isBibliography` flag is OR'd
    ///   back onto `block` by this call. Defaults to `true`, matching every pre-existing call
    ///   site's behavior unchanged (`replaceBlocksInRange`, and `replaceBlocks`'
    ///   `preservingMachineManagedBlocks == true` path). `replaceBlocks`' default
    ///   (`preservingMachineManagedBlocks == false`) path passes
    ///   `!parseFoundBibliographyHeading && hasGenuineBibliographyRun(...)` instead — TWO
    ///   conditions, both required: the fresh parse recognised NO bibliography heading at all
    ///   anywhere in the document, AND this specific heading has a genuine, non-empty,
    ///   terminator-bounded run beneath it with no interior heading anywhere in that run (see
    ///   `hasGenuineBibliographyRun`'s doc comment — this second condition mirrors
    ///   `BibliographyOpeningSelector`'s own tier-2 rule in full, both its empty-run suppression
    ///   AND its interior-heading invalidation, so a document already in the KNOWN-LIMITATION
    ///   damaged state can't have its stale flag resurrected onto a heading with nothing real
    ///   beneath it, or with a real, unrelated heading sitting inside the same run). When
    ///   both hold, this is `true` and behaves exactly as before (needed for
    ///   `carryBibliographyFlagForward`'s detection-mismatch case). When the fresh parse DID
    ///   recognise a (correctly selected, per `BlockParser.parse`'s pre-scan) bibliography
    ///   heading, OR this heading's own run is empty, this is `false` for that heading —
    ///   otherwise an already-wrongly-flagged heading still sitting in the DB (e.g. a
    ///   bare-title user heading a stale parse once mistook for the real one) would have its
    ///   stale flag OR'd back in by this title match, making the false positive permanent
    ///   instead of letting the corrected fresh parse win.
    ///
    /// Returns whether a queued heading was popped for `block` (t-b097670d: a heading that took no id is a candidate for the writer's
    /// memory of deleted headings); every other caller ignores it.
    @discardableResult
    static func applyPreservedHeading(
        to block: inout Block,
        queues: inout [String: [PreservedHeading]],
        restoringBibliography: Bool = true
    ) -> Bool {
        if block.blockType == .heading,
           case let title = headingTitleKey(block.textContent),
           var queue = queues[title], !queue.isEmpty {
            let preserved = queue.removeFirst()
            queues[title] = queue
            applyPreserved(preserved, to: &block, restoringBibliography: restoringBibliography)
            return true
        }
        return false
    }

    // MARK: The zoomed save and the memory of deleted headings (t-b097670d)

    /// The key a freshly inserted block is matched by in the memory, or nil when it is not a candidate: only a plain heading (not Notes, not
    /// bibliography) can take remembered fields.
    static func carryCandidateKey(of block: Block) -> MarkdownBlockDiff.Key? {
        guard block.blockType == .heading, !block.isNotes, !block.isBibliography else { return nil }
        return MarkdownBlockDiff.Key(block)
    }

    /// The number of `#` of a block that is only a bare heading marker (`##` and no title; `detectBlockType` calls it a paragraph, t-315a5733),
    /// or nil for any other block, Notes and bibliography rows included. A heading whose title was typed away down to its marker is one.
    static func bareHeadingMarkerLevel(of block: Block) -> Int? {
        guard block.blockType == .paragraph, !block.isNotes, !block.isBibliography else { return nil }
        let marker = block.markdownFragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...6).contains(marker.count), marker.allSatisfy({ $0 == "#" }) else { return nil }
        return marker.count
    }

    /// The id of the row at `position` among `rows` when that row is a bare-marker paragraph of this heading `level`, else nil.
    static func bareMarkerRowId(in rows: [Block], at position: Int, level: Int?) -> String? {
        guard rows.indices.contains(position), let level, bareHeadingMarkerLevel(of: rows[position]) == level else { return nil }
        return rows[position].id
    }

    /// The bare-marker paragraphs among `blocks`, by their position in the array, with the id and the level each has.
    static func bareMarkerParagraphs(in blocks: [Block]) -> [Int: (id: String, level: Int)] {
        var found: [Int: (id: String, level: Int)] = [:]
        for (position, block) in blocks.enumerated() {
            if let level = bareHeadingMarkerLevel(of: block) { found[position] = (block.id, level) }
        }
        return found
    }

    /// Puts the fields of the remembered items `RemovedHeadingMemory.assign` gives the candidates onto the inserted rows (only the six
    /// section-metadata columns are written; `insertedRows` is kept in step so the caller's returned rows carry them). Returns the tokens
    /// of the items taken, in token order.
    ///
    /// Then, for a candidate that took no item by its line (t-47694cc4, the bare marker): `bareMarkerSpots` maps a candidate's `index` to the
    /// id of the bare-marker paragraph row that sits where it stands now (the caller found it at the candidate's own position among the
    /// rows of the range, of the candidate's own level). A remembered item that holds that very id (`Item.bareMarkerId`: the heading row
    /// the previous zoomed save deleted when its title was typed away, and the marker paragraph it wrote there) and is of the candidate's
    /// level and not yet taken is handed to it, whatever the title now is. Every other candidate is left as it was.
    static func applyRememberedHeadings(
        db: Database,
        insertedRows: inout [Block],
        candidates: [(index: Int, key: MarkdownBlockDiff.Key)],
        remembered: [RemovedHeadingMemory.Item],
        bareMarkerSpots: [Int: String] = [:]
    ) throws -> [Int] {
        var assigned = RemovedHeadingMemory.assign(candidates: candidates, items: remembered)
        var takenTokens = Set(assigned.values.map(\.token))
        for (index, markerId) in bareMarkerSpots.sorted(by: { $0.key < $1.key }) where assigned[index] == nil {
            guard let item = remembered.last(where: {
                $0.bareMarkerId == markerId && !takenTokens.contains($0.token) && $0.key.headingLevel == insertedRows[index].headingLevel
            }) else { continue }
            assigned[index] = item
            takenTokens.insert(item.token)
        }
        let sectionColumns: [Block.Columns] = [.status, .tags, .wordGoal, .goalType, .aggregateGoal, .aggregateGoalType]
        for (index, item) in assigned.sorted(by: { $0.key < $1.key }) {
            item.metadata.apply(to: &insertedRows[index])
            try insertedRows[index].update(db, columns: sectionColumns)
        }
        return assigned.values.map(\.token).sorted()
    }

    /// The heading rows the title queues still hold after the insert loop: deleted, and taken by no new heading (the unbound zoom root
    /// included; the bound anchor is not in the queues). Notes and bibliography headings and the protected ones are never deleted, so they
    /// are skipped. Each becomes a `RemovedHeadingMemory.Removal` with the row's six fields and `sortOrder`, ordered by `sortOrder`.
    ///
    /// `bareMarkers` (t-47694cc4, the bare marker) maps a position among the new blocks (the offset in the parsed array, the same count as
    /// `existing`'s own offsets: both start at the range's first row) to the id and level of the bare-marker paragraph the save inserted
    /// there. A deleted heading row that stood at that same position among `existing`, with that same level, is remembered with that id
    /// (`Removal.bareMarkerId`): its title was typed away and the heading comes back when a title is typed again.
    static func removedHeadingsLeft(
        in queues: [String: [PreservedHeading]], existing: [Block], protectedHeadingIds: Set<String>,
        bareMarkers: [Int: (id: String, level: Int)] = [:]
    ) -> [RemovedHeadingMemory.Removal] {
        let existingById = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let existingPositionById = Dictionary(
            existing.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let rows = queues.values.flatMap { $0 }.compactMap { existingById[$0.id] }
            .filter { $0.blockType == .heading && !$0.isNotes && !$0.isBibliography && !protectedHeadingIds.contains($0.id) }
            .sorted { $0.sortOrder < $1.sortOrder }
        return rows.map { row in
            var removal = RemovedHeadingMemory.Removal(
                key: MarkdownBlockDiff.Key(row), metadata: SectionMetadataCarry(of: row), sortOrder: row.sortOrder)
            if let position = existingPositionById[row.id], let marker = bareMarkers[position], marker.level == row.headingLevel {
                removal.bareMarkerId = marker.id
            }
            return removal
        }
    }

    /// Mechanical core shared by `applyPreservedHeading`'s title-queue path (above) and the
    /// position-based zoom-root anchor path (`resolveAnchorHeading`, below): applies a
    /// preserved heading's id + metadata directly onto `block`. `restoringBibliography`
    /// semantics are identical to `applyPreservedHeading`'s own parameter of the same name --
    /// see that function's doc comment.
    static func applyPreserved(_ preserved: PreservedHeading, to block: inout Block, restoringBibliography: Bool) {
        block.id = preserved.id
        block.status = preserved.metadata.status
        block.tags = preserved.metadata.tags
        block.wordGoal = preserved.metadata.wordGoal
        block.goalType = preserved.metadata.goalType
        block.aggregateGoal = preserved.metadata.aggregateGoal
        block.aggregateGoalType = preserved.metadata.aggregateGoalType
        if restoringBibliography, preserved.metadata.isBibliography { block.isBibliography = true }
        if preserved.metadata.isNotes { block.isNotes = true }
    }

    /// Position-based match for the zoom root: preserves the id/metadata of the existing
    /// heading at `anchorId` onto the first (non-empty) heading in `newBlocks`, REGARDLESS of
    /// whether its title changed -- unlike `applyPreservedHeading`'s title-queue match, which a
    /// rename defeats outright (the renamed heading simply stops popping its old queue slot,
    /// and a fresh id/UUID-generated-by-the-parser churns instead). See
    /// `Database+BlocksReplace.swift`'s `replaceBlocksInRange` doc comment (Step 1) for why this
    /// must be ADD-ONLY at every call site: `SectionSyncService` pairs its own Section-record
    /// table to `zoomedSectionIds` by array position, so swapping an id (rather than only ever
    /// adding one) can shift that pairing and corrupt unrelated section metadata.
    ///
    /// Binds (returns non-nil) only when ALL of:
    ///  (a) an existing in-range heading has `id == anchorId`, and that row is not `isNotes`
    ///      and not `isBibliography`;
    ///  (b) the first non-empty block of `newBlocks` is itself a heading, and that heading is
    ///      not `isNotes`/`isBibliography`;
    ///  (c) it is NOT the case that (the new heading's level is deeper than the anchor's old
    ///      level) AND (the new heading's title equals the title of some OTHER existing,
    ///      non-anchor heading in range) -- the relaxed guard: plain promotion, a same-level
    ///      rename, and a rename-plus-demotion to a genuinely new title all bind and preserve
    ///      metadata; only a demotion that collides with another real heading's title declines
    ///      (the "user deleted the root heading, revealing an existing child" case, where
    ///      binding the anchor would misattribute that other heading's content to the anchor's
    ///      id instead of leaving both to resolve independently).
    /// A § section's zoom root (t-1a8f1b2b: a double-click on a § card) is its section-break row: it binds to the first non-empty
    /// new block when that is a section break too (a break has no title or level for (c)), so the root keeps its id across the zoomed
    /// save instead of losing it and ending the zoom.
    static func resolveAnchorHeading(
        existing: [Block],
        newBlocks: [Block],
        anchorId: String?
    ) -> (preserved: PreservedHeading, newIndex: Int)? {
        guard let anchorId else { return nil }
        guard let anchorBlock = existing.first(where: { $0.id == anchorId }),
              anchorBlock.blockType == .heading || anchorBlock.isPseudoSection,
              !anchorBlock.isNotes, !anchorBlock.isBibliography else {
            return nil
        }
        guard let newIndex = newBlocks.firstIndex(where: { !BlockParser.isEmptyFragment($0.markdownFragment) }) else {
            return nil
        }
        let candidate = newBlocks[newIndex]
        if anchorBlock.isPseudoSection {
            return candidate.isPseudoSection ? (PreservedHeading(from: anchorBlock), newIndex) : nil
        }
        guard candidate.blockType == .heading, !candidate.isNotes, !candidate.isBibliography else {
            return nil
        }

        // M8 (judge fix round): decline when the anchor's OLD title+level still appear
        // elsewhere among the new blocks -- i.e. the real root is still genuinely present,
        // unchanged, just pushed to a LATER position (the user typed a new heading above it
        // within one debounce window). Binding here would steal the real root's identity
        // (id + metadata) onto that new heading, while the real root -- now excluded from the
        // title-matching queue below because ITS OWN old row is removed from the pool as
        // "already claimed by the anchor" -- gets a completely fresh parser id and silently
        // loses its own status/tags/goals. An ordinary RENAME never trips this: the candidate's
        // title differs from the anchor's OLD title by definition, so this only matches when
        // the anchor's old identity survives at some OTHER index than `newIndex`.
        let anchorTitle = headingTitleKey(anchorBlock.textContent)
        let anchorStillPresentElsewhere = newBlocks.enumerated().contains { offset, block in
            offset != newIndex
                && block.blockType == .heading
                && headingTitleKey(block.textContent) == anchorTitle
                && block.headingLevel == anchorBlock.headingLevel
        }
        if anchorStillPresentElsewhere { return nil }

        if let newLevel = candidate.headingLevel, let oldLevel = anchorBlock.headingLevel, newLevel > oldLevel {
            let candidateTitle = headingTitleKey(candidate.textContent)
            let collidesWithOtherHeading = existing.contains { other in
                other.id != anchorId && other.blockType == .heading && headingTitleKey(other.textContent) == candidateTitle
            }
            if collidesWithOtherHeading { return nil }
        }

        return (PreservedHeading(from: anchorBlock), newIndex)
    }

    /// Strict one-rename pairing for the zoomed save (t-47694cc4): the one sub-heading the user renamed in place keeps its row, so its
    /// status, tags and word goals ride on the same id. A title-queue match cannot see a rename (the new title pops nothing), so
    /// without this the renamed heading got a fresh row, the old row was deleted and remembered, and a later heading with that
    /// remembered line could take the old row's fields. `existing` is the in-range rows (the bound zoom root already left out) and
    /// `newBlocks` the parsed ones with their offsets in the whole parsed array (the bound root's entry already left out). Only plain
    /// headings count: not Notes, not Bibliography (so never a protected one: `buildHeadingQueues` protects only those two).
    ///
    /// A rename is recognised only when ALL of these hold, and a save that fits none of them (two renames, a reorder, a level change,
    /// a rename plus a new heading, a heading removed or added) is left to the title queues exactly as before:
    ///  (a) the old and the new plain headings, in order, are the same count, and there is at least one;
    ///  (b) their titles (`headingTitleKey`) differ at exactly one position and are equal at every other;
    ///  (c) the two headings at that position have the same level;
    ///  (d) the old title appears nowhere among the new headings and the new title nowhere among the old.
    /// Returns the offset of the renamed heading in `newBlocks` and the old row's id and fields, or nil.
    static func renameInPlacePartner(
        existing: [Block],
        newBlocks: [(offset: Int, element: Block)]
    ) -> (newIndex: Int, preserved: PreservedHeading)? {
        func isPlain(_ block: Block) -> Bool { block.blockType == .heading && !block.isNotes && !block.isBibliography }
        let oldHeadings = existing.filter(isPlain)
        let newHeadings = newBlocks.filter { isPlain($0.element) }
        guard !oldHeadings.isEmpty, oldHeadings.count == newHeadings.count else { return nil }
        let oldTitles = oldHeadings.map { headingTitleKey($0.textContent) }
        let newTitles = newHeadings.map { headingTitleKey($0.element.textContent) }
        let changed = oldTitles.indices.filter { oldTitles[$0] != newTitles[$0] }
        guard changed.count == 1, let position = changed.first else { return nil }
        guard oldHeadings[position].headingLevel == newHeadings[position].element.headingLevel,
              !newTitles.contains(oldTitles[position]), !oldTitles.contains(newTitles[position]) else { return nil }
        return (newHeadings[position].offset, PreservedHeading(from: oldHeadings[position]))
    }

    /// Takes the heading row with this id out of the title queues, wherever it is queued: a row that was paired by
    /// `renameInPlacePartner` is neither left for a same-titled new heading to pop nor reported as deleted by `removedHeadingsLeft`.
    static func removeQueuedHeading(id: String, from queues: inout [String: [PreservedHeading]]) {
        for title in Array(queues.keys) { queues[title]?.removeAll { $0.id == id } }
    }

    /// Restore `isBibliography` onto the entry rows beneath a heading that
    /// `applyPreservedHeading` just re-flagged from preserved metadata BECAUSE the fresh
    /// parse itself failed to recognise the heading (a detection mismatch) — never for a
    /// heading the parse recognised on its own. `mismatchedHeadingIndices` (built by the
    /// caller's prep loop, by comparing each heading's parser-derived `isBibliography` before
    /// `applyPreservedHeading` runs against its restored value after) is exactly that set: a
    /// healthy, parser-recognised heading's entries are already correctly flagged and need no
    /// help, and must never spend the `budget` below.
    ///
    /// WHY THIS EXISTS: `applyPreservedHeading` restores the flag onto the HEADING only.
    /// When `BlockParser.parse()` didn't recognise that heading (a custom header name since
    /// changed, a demoted heading level), every entry below it comes back unflagged. The next
    /// bibliography regeneration then deletes only the flagged heading and regenerates,
    /// leaving the old entries behind as duplicate body text in the document and in every
    /// export.
    ///
    /// TWO BOUNDS, WHICHEVER COMES FIRST — the terminator bound is ADDITIVE, it does NOT
    /// replace the next-heading rule:
    ///  - a heading stops the run, exactly as `BlockParser.sectionFlagCarriedForward` does;
    ///  - the first block after the arming heading carrying `endsBibliographyRun` stops it
    ///    too, inclusively, and can stop it EARLIER than a heading would.
    /// Reading the terminator as replacing the heading rule would let a run cross an
    /// intervening chapter heading and flag it — never do that.
    ///
    /// The terminator search MUST start strictly after the arming heading, and MUST take the
    /// FIRST match, not the last. A `lastIndex` search over the whole array lets a duplicate
    /// or stale terminator anywhere downstream extend the run over real user prose — flagged
    /// prose is dropped from every export and then deleted outright by the next regeneration.
    /// No terminator after the heading => carry NOTHING: an unbounded run is worse than an
    /// unrestored one.
    ///
    /// `assembleMarkdownForEditor` emits exactly ONE terminator per document — after the last
    /// flagged row anywhere, not one per section — so in a document with more than one
    /// bibliography-titled heading only the LAST such section is genuinely terminator-bounded.
    /// Before the bib-heading-false-positive follow-up fix to `hasGenuineBibliographyRun` (see
    /// that function's doc comment), an earlier mismatched section's forward search would find
    /// that later terminator (past its own section) and this function would fall back to
    /// bounding the carry at the next heading instead — safe, but strictly less precise than the
    /// single-section case. `hasGenuineBibliographyRun` now scans its own full candidate range
    /// for an interior heading too, so it refuses to arm a heading whose apparent run spans a
    /// LATER heading in the first place: `mismatchedHeadingIndices` never includes that earlier
    /// heading, and this function is simply never entered for it. Only the true last section —
    /// the one whose own scanned range contains no interior heading — is ever armed here in
    /// practice. This function's own next-heading/budget bounds remain necessary regardless, as
    /// defense in depth against any future caller that arms `mismatchedHeadingIndices` directly.
    ///
    /// `budget` is the second, independent bound: never flag more non-heading blocks in one
    /// call than the project currently HAS non-heading `isBibliography` rows. A pure count —
    /// no content matching against existing rows, deliberately. This caps the blast radius
    /// even if the predicate above is later changed and gets it wrong.
    ///
    /// KNOWN LIMITATION, by design: on a document ALREADY in the damaged state (heading
    /// flagged, entries not), the assembler places the terminator directly after the heading,
    /// so this arms and disarms in the same step and restores nothing. This prevents
    /// recurrence on a healthy document; it does not heal an already-broken one.
    static func carryBibliographyFlagForward(
        _ blocks: inout [Block],
        mismatchedHeadingIndices: Set<Int>,
        budget: Int
    ) {
        guard budget > 0 else { return }
        var remaining = budget
        var index = blocks.startIndex
        while index < blocks.endIndex {
            guard blocks[index].blockType == .heading, blocks[index].isBibliography,
                  mismatchedHeadingIndices.contains(index) else {
                index += 1
                continue
            }
            guard let end = bibliographyRunEnd(in: blocks, after: index) else {
                index += 1
                continue
            }
            var cursor = blocks.index(after: index)
            while cursor <= end {
                if blocks[cursor].blockType == .heading { break }
                if remaining == 0 { break }
                blocks[cursor].isBibliography = true
                remaining -= 1
                cursor = blocks.index(after: cursor)
            }
            index = cursor
        }
    }

    /// Returns the index of the first block after `headingIndex` carrying `endsBibliographyRun`
    /// — the transient marker `BlockParser.parse()` sets on the block immediately preceding a
    /// `BlockParser.bibliographyEndMarker` line — or `nil` if no such block exists (no
    /// terminator anywhere after this heading). Shared by `carryBibliographyFlagForward`
    /// (which carries the flag FORWARD onto entries beneath a restored heading) and
    /// `replaceBlocks`' restore gate, via `hasGenuineBibliographyRun` below (which decides
    /// WHETHER to restore the heading's flag at all), so the two questions — "where does this
    /// run end" and "should I restore this heading" — can never disagree about where the run
    /// ends.
    static func bibliographyRunEnd(in blocks: [Block], after headingIndex: Int) -> Int? {
        guard headingIndex < blocks.index(before: blocks.endIndex) else { return nil }
        return blocks[blocks.index(after: headingIndex)...].firstIndex(where: { $0.endsBibliographyRun })
    }

    /// Whether the heading at `headingIndex` has a genuine, non-empty, terminator-bounded run
    /// beneath it in `blocks`: a terminator exists after it (`bibliographyRunEnd` is non-nil)
    /// AND no block anywhere in `(headingIndex, end]` — not just the block immediately after
    /// the heading — is itself a heading. Mirrors `carryBibliographyFlagForward`'s own loop
    /// exactly — that loop starts flagging at `index + 1` and `break`s the moment it hits a
    /// heading, wherever in the range that heading falls — so "genuine" here means precisely
    /// "carry-forward would flag at least one block", and mirrors `BibliographyOpeningSelector`'s
    /// own tier-2 interior-heading rule (the SAME rule — ANY heading strictly between the
    /// candidate and where the run ends invalidates it — applied to the `[Block]` shape here,
    /// rather than to raw text there) so the restore gate and a fresh parse's own selection can
    /// never disagree about whether a shape counts as evidence: a heading two blocks down the
    /// run is just as disqualifying as a heading immediately after it. Deliberately NOT folded
    /// into `BibliographyOpeningSelector` itself: different question (where does a run end,
    /// given `[Block]` with no text form) over an incompatible data shape (no terminator-carrying
    /// line/block exists here — only a transient flag on the preceding content block).
    static func hasGenuineBibliographyRun(in blocks: [Block], after headingIndex: Int) -> Bool {
        guard let end = bibliographyRunEnd(in: blocks, after: headingIndex) else { return false }
        let cursor = blocks.index(after: headingIndex)
        guard cursor <= end else { return false }
        // Scan the WHOLE run (cursor...end), not just the immediately-next block: a heading
        // ANYWHERE in that range — not only as the very first block — ends the candidate's
        // section, exactly as BibliographyOpeningSelector's tier 2 now requires (see that file's
        // doc comment). Checking only blocks[cursor] let a heading later in the same range (e.g.
        // an unrelated real "# Notes" heading two blocks down) go undetected, which could
        // resurrect a stale isBibliography flag onto a heading whose run this selector-level rule
        // would refuse to select on a fresh parse.
        return !blocks[cursor...end].contains { $0.blockType == .heading }
    }

    /// Build the pop-queue of existing headings by title (consumed occurrence-by-occurrence
    /// as `newBlocks` is walked in `replaceBlocksInRange`) plus the set of existing heading
    /// ids that must never be deleted or popped.
    ///
    /// Count how many NEW headings share each title — this is how many old occurrences of
    /// that title the pop queue below will actually reach (the 1st new heading titled T
    /// claims the 1st old occurrence titled T, the 2nd new claims the 2nd old, ...). Used to
    /// decide, per OLD occurrence, whether its own slot will ever be popped.
    ///
    /// Group existing headings by title, in existing-range order (preserves a heading's id
    /// across a re-parse that keeps its title unchanged -- the zoom ROOT itself is now matched
    /// by POSITION instead, via `resolveAnchorHeading`/`anchorHeadingId`, precisely because a
    /// rename defeats a title match; see `replaceBlocksInRange`'s doc comment), then split each
    /// title's occurrences into `protectedIds` (never
    /// deleted, never eligible to be popped) vs. `queues` (the pop queue consumed by
    /// `applyPreservedHeading`). A duplicate title gets a queue of length > 1; consuming the
    /// new parse in order pops the front of the matching title's queue, so the nth heading
    /// titled T in the new parse inherits id+metadata from the nth QUEUED heading titled T in
    /// the old rows — occurrence-index matching, not absolute position (position would churn
    /// every downstream id when a paragraph is inserted above a heading).
    ///
    /// Real invariant this provides: a machine-managed (isNotes/isBibliography) old heading
    /// is protected specifically when ITS OWN occurrence slot — its position among old
    /// headings sharing its title — falls at or beyond the new-heading count for that title,
    /// i.e. no new heading will ever reach it to pop it. A title wholly absent from newBlocks
    /// has zero consumable slots, so every occurrence of it is protected — the common case,
    /// unchanged from before. The fix only changes behavior on a COUNT MISMATCH: e.g. a plain
    /// user heading that collides in title with the machine "Notes" heading used to strip
    /// protection from every "Notes"-titled occurrence (title-only check), including the
    /// machine one, even when the machine heading's own queue slot was never going to be
    /// reached by the single colliding new heading — silently deleting the machine section
    /// with nothing to bring it back. Because protected occurrences are excluded from the
    /// queue entirely, they are never candidates to be popped in the first place; a
    /// still-protected heading's queue slot can never be popped, but that was never the
    /// actual bug — the bug was protection LAPSING (a title leaving the protected set)
    /// despite the specific machine occurrence's slot remaining unreachable. See
    /// `ZoomDataIntegrityTests`'s title-collision-with-protected-heading tests for the exact
    /// scenario this guards.
    /// - Parameter protectingNotes: Whether an isNotes heading occurrence beyond the
    ///   consumable count is ALSO protected, alongside isBibliography (always protected
    ///   regardless of this flag). Defaults to `true`. Both of `replaceBlocksInRange`'s call
    ///   site and `replaceBlocks`' bibliography+Notes preservation path pass `true` -- Notes
    ///   gets the same protection bibliography does, for the same reason (see `replaceBlocks`'
    ///   doc comment): its incoming `blocks` is guaranteed Notes-free at those call sites, so
    ///   there is nothing there for a preserved row to collide with.
    static func buildHeadingQueues(
        existing: [Block],
        newBlocks: [Block],
        protectingNotes: Bool = true
    ) -> (queues: [String: [PreservedHeading]], protectedIds: Set<String>) {
        var newHeadingCountByTitle: [String: Int] = [:]
        for block in newBlocks where block.blockType == .heading {
            newHeadingCountByTitle[headingTitleKey(block.textContent), default: 0] += 1
        }

        var existingHeadingsByTitle: [String: [Block]] = [:]
        for block in existing where block.blockType == .heading {
            existingHeadingsByTitle[headingTitleKey(block.textContent), default: []].append(block)
        }
        var protectedHeadingIds: Set<String> = []
        var headingsByTitle: [String: [PreservedHeading]] = [:]
        for (title, occurrences) in existingHeadingsByTitle {
            let consumable = newHeadingCountByTitle[title, default: 0]
            for (index, block) in occurrences.enumerated() {
                if ((protectingNotes && block.isNotes) || block.isBibliography) && index >= consumable {
                    protectedHeadingIds.insert(block.id)
                    continue
                }
                headingsByTitle[title, default: []].append(PreservedHeading(from: block))
            }
        }
        return (headingsByTitle, protectedHeadingIds)
    }

    // MARK: replaceBlocksInRange-only helpers

    /// Build a footnote-label -> existing-row lookup from existing isNotes blocks, used to
    /// merge a same-label incoming Notes row into its existing DB row instead of inserting a
    /// duplicate (see `handleMachineManagedBlock`) -- plus a parallel label -> ORDERED
    /// continuation-rows lookup for the paragraphs that continue a multi-paragraph footnote
    /// definition. Deliberately `[String: [Block]]` for continuations, NOT one-to-one: a
    /// three-paragraph footnote has TWO continuation rows under one label, and a one-to-one
    /// index would collide/clobber -- silently keeping only the last continuation and
    /// reproducing the exact duplication bug this index exists to close (see
    /// `handleMachineManagedBlock`'s consumption of it).
    ///
    /// Continuation ownership is POSITIONAL, walking `existing` isNotes blocks (headings
    /// included, for run-boundary detection -- see below) in `sortOrder` order: any
    /// non-heading block that does NOT itself parse as a `[^N]:` definition is attributed to
    /// the most recently seen definition's label. This is a second, independent
    /// implementation of the same rule `FootnoteSyncService`'s own `notesOwnershipMap`
    /// applies (different file, different call shape -- this one only needs the
    /// continuation buckets, not the full heading/definition/userProse classification) --
    /// keep the two in sync if the shared definition of "continuation" ever changes.
    ///
    /// RUN-BOUNDARY RESET: `currentOwnerLabel` resets to `nil` at every heading encountered
    /// in the walk. `sectionFlagCarriedForward` can re-open the isNotes flag more than once
    /// per document (two separate "# Notes" runs separated by ordinary body text); without
    /// this reset, a second run's leading content (e.g. the user's own hand-typed prose
    /// above their footnotes in THAT run) would silently inherit ownership from the FIRST
    /// run's last footnote, just because non-Notes content sits between them and isn't part
    /// of this filtered walk. Mirrors `FootnoteSyncService`'s `notesOwnershipMap` and
    /// `BlockParser+Assembly.swift`'s `classifyNotesRuns` -- keep all three in sync.
    ///
    /// EXCLUDES isBibliography == true rows entirely: a legacy heading whose configured
    /// bibliography-opening title collides with "Notes" can leave bibliography entries
    /// flagged isNotes too (see docs/deferred/bibliography-heading-collision-ambiguity.md).
    /// Those rows belong to BibliographySyncService, never to this index -- letting one
    /// through here could make it either wrongly "own" real continuations that follow it,
    /// or get wrongly consumed/claimed/deleted as if it were a continuation itself.
    static func buildNotesRowIndex(from existing: [Block]) -> (byLabel: [String: Block], continuationsByOwner: [String: [Block]]) {
        var notesRowByLabel: [String: Block] = [:]
        var continuationsByOwner: [String: [Block]] = [:]
        var currentOwnerLabel: String?

        let notesRows = existing
            .filter { $0.isNotes && !$0.isBibliography }
            .sorted { a, b in
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                return (a.blockType == .heading ? 0 : 1) < (b.blockType == .heading ? 0 : 1)
            }

        for block in notesRows {
            if block.blockType == .heading {
                currentOwnerLabel = nil
                continue
            }
            if let label = FootnoteSyncService.parseNotesLabel(from: block.markdownFragment)?.label {
                notesRowByLabel[label] = block
                currentOwnerLabel = label
            } else if let owner = currentOwnerLabel {
                continuationsByOwner[owner, default: []].append(block)
            }
        }
        return (notesRowByLabel, continuationsByOwner)
    }

}
