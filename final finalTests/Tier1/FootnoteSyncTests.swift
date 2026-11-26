//
//  FootnoteSyncTests.swift
//  final finalTests
//
//  Tier 1: Silent Killers
//  Tests for footnote sync: reference extraction, definition parsing,
//  and Notes section stripping. Lost footnote definitions corrupt documents.
//

import Testing
import Foundation
import GRDB
@testable import final_final

@Suite("Footnote Sync — Tier 1: Silent Killers")
struct FootnoteSyncTests {

    // MARK: - extractFootnoteRefs

    @Test("extractFootnoteRefs finds single ref")
    func extractFootnoteRefsSingleRef() {
        let refs = FootnoteSyncService.extractFootnoteRefs(from: "Text[^1] more")
        #expect(refs == ["1"])
    }

    @Test("extractFootnoteRefs finds multiple refs in order")
    func extractFootnoteRefsMultipleRefs() {
        let refs = FootnoteSyncService.extractFootnoteRefs(from: "A[^1] B[^2] C[^3]")
        #expect(refs == ["1", "2", "3"])
    }

    @Test("extractFootnoteRefs deduplicates repeated refs")
    func extractFootnoteRefsDeduplicates() {
        let refs = FootnoteSyncService.extractFootnoteRefs(from: "A[^1] B[^1]")
        #expect(refs == ["1"])
    }

    @Test("extractFootnoteRefs excludes definitions")
    func extractFootnoteRefsExcludesDefinitions() {
        let markdown = """
        Text[^1] here.

        # Notes

        [^1]: This is a definition
        """
        let refs = FootnoteSyncService.extractFootnoteRefs(from: markdown)
        #expect(refs == ["1"], "Should find the ref but not count the definition as a ref")
    }

    @Test("extractFootnoteRefs excludes refs in Notes section")
    func extractFootnoteRefsExcludesNotesSection() {
        let markdown = """
        Body text[^1] here.

        # Notes

        [^1]: Definition that mentions[^2] another ref
        """
        let refs = FootnoteSyncService.extractFootnoteRefs(from: markdown)
        #expect(refs == ["1"], "Refs inside Notes section should be excluded")
    }

    // MARK: - extractFootnoteDefinitions

    @Test("extractFootnoteDefinitions parses single and multi-paragraph definitions")
    func extractFootnoteDefinitions() {
        let notesContent = """
        # Notes

        [^1]: Simple definition.

        [^2]: First paragraph.
            Second paragraph with 4-space indent.
        """
        let defs = FootnoteSyncService.extractFootnoteDefinitions(from: notesContent)
        #expect(defs["1"] == "Simple definition.")
        #expect(defs["2"]?.contains("First paragraph.") == true)
        #expect(defs["2"]?.contains("Second paragraph with 4-space indent.") == true)
    }

    // MARK: - stripNotesSection

    @Test("stripNotesSection removes Notes but preserves other headings")
    func stripNotesSectionRemovesNotesOnly() {
        let markdown = """
        # Intro

        Introduction text.

        # Notes

        [^1]: A definition.

        # References

        Some references.
        """
        let stripped = FootnoteSyncService.stripNotesSection(from: markdown)
        #expect(stripped.contains("# Intro"), "Should preserve Intro heading")
        #expect(stripped.contains("Introduction text"), "Should preserve Intro content")
        #expect(!stripped.contains("# Notes"), "Should remove Notes heading")
        #expect(!stripped.contains("[^1]:"), "Should remove Notes content")
        #expect(stripped.contains("# References"), "Should preserve References heading")
        #expect(stripped.contains("Some references"), "Should preserve References content")
    }

    // MARK: - Immediate/debounced race (duplicate definition guard)

    @Test("Stale debounced rebuild after an immediate insertion is superseded (no lost/duplicate definition)")
    @MainActor
    func immediateInsertionSupersedesStaleDebounce() async throws {
        // Seed a document whose Notes section already has one real definition ([^1]).
        let seed = """
        Body text[^1] here.

        # Notes

        [^1]: Real definition one.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // Capture [^1]'s block id before anything runs — the upsert must never delete
        // and recreate a label it doesn't touch.
        let originalOneId = try #require(
            try TestFixtureFactory.fetchBlocks(from: db)
                .first { $0.isNotes && $0.markdownFragment.hasPrefix("[^1]:") }
        ).id

        // A debounced rebuild was scheduled with the pre-insertion snapshot (generation 0, refs=["1"]).

        // 1. Immediate insertion of [^2] (as if the user ran /footnote). Rebuilds Notes to
        //    [^1] real + [^2] empty, and bumps syncGeneration 0 -> 1.
        // Phase 2 (t-94369a83), §2.4: split into begin/commit.
        let insertionGeneration1 = service.beginImmediateInsertion()
        _ = await service.commitImmediateInsertion(label: "2", projectId: projectId, generation: insertionGeneration1)

        // 2. The stale debounced rebuild now fires. It must bail because the immediate
        //    insertion superseded it. Without the fix it deletes/empties the fresh [^2].
        await service.performFootnoteUpdate(
            refs: ["1"], projectId: projectId, fullContent: seed, scheduledGeneration: 0
        )

        // 3. DB must hold exactly two definition blocks: [^1] (real) and [^2] (empty placeholder),
        //    with no duplicate and no data loss.
        let defs = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let frags = defs.map(\.markdownFragment)

        #expect(defs.count == 2, "Expected exactly [^1] and [^2]; got \(frags)")
        #expect(frags.filter { $0.hasPrefix("[^1]:") }.count == 1, "Exactly one [^1] block")
        #expect(frags.filter { $0.hasPrefix("[^2]:") }.count == 1, "Exactly one [^2] block (not destroyed)")
        #expect(frags.contains { $0.contains("Real definition one.") }, "[^1] real text preserved")

        // 4. [^1] must be the SAME row throughout — proves handleImmediateInsertion no
        //    longer delete-and-recreates labels it never touched.
        let survivingOne = defs.first { $0.markdownFragment.hasPrefix("[^1]:") }
        #expect(survivingOne?.id == originalOneId, "[^1] must keep its original block id")
    }

    @Test("A current-generation debounced rebuild still runs (guard does not over-block)")
    @MainActor
    func currentGenerationDebounceStillRuns() async throws {
        let seed = """
        A[^1] B[^2].

        # Notes

        [^1]: First.

        [^2]: Second.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // No immediate insertion happened, so the debounce's captured generation (0) still matches.
        await service.performFootnoteUpdate(
            refs: ["1", "2"], projectId: projectId, fullContent: seed, scheduledGeneration: 0
        )

        let defs = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        #expect(defs.count == 2, "Legitimate debounced rebuild must still produce both definitions")
    }

    // MARK: - reconcileNotesBlocks (per-label-safe upsert)

    @Test("reconcileNotesBlocks leaves unrelated labels byte-identical (same id, same updatedAt)")
    @MainActor
    func reconcileNotesBlocksLeavesUnrelatedLabelsUntouched() throws {
        let seed = """
        Body[^1] and[^2].

        # Notes

        [^1]: First real text.

        [^2]: Second real text.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let before = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let beforeById = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })

        // Append a brand-new [^3] — no rename needed, so [^1] and [^2] are never
        // fetched-for-write.
        try db.write { database in
            try FootnoteSyncService.reconcileNotesBlocks(
                db: database, projectId: projectId, targetRefs: ["1", "2", "3"]
            )
        }

        let after = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        #expect(after.count == 3, "Expected [^1], [^2] (untouched) plus new [^3]")

        for (id, beforeBlock) in beforeById {
            let afterBlock = after.first { $0.id == id }
            #expect(afterBlock != nil, "Untouched block \(id) must still exist under the same id")
            #expect(
                afterBlock?.updatedAt == beforeBlock.updatedAt,
                "Untouched block \(id) must keep its original updatedAt — proves zero writes"
            )
            #expect(
                afterBlock?.markdownFragment == beforeBlock.markdownFragment,
                "Untouched block \(id) must keep its original text"
            )
        }

        #expect(after.contains { $0.markdownFragment.hasPrefix("[^3]:") }, "New [^3] block must be inserted")
    }

    @Test("handleImmediateInsertion preserves block identity and text across a rename")
    @MainActor
    func handleImmediateInsertionPreservesIdentityAcrossRename() async throws {
        let seed = """
        Body[^1] and[^2].

        # Notes

        [^1]: First real text.

        [^2]: Second real text.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let before = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let originalOne = try #require(before.first { $0.markdownFragment.hasPrefix("[^1]:") })
        let originalTwo = try #require(before.first { $0.markdownFragment.hasPrefix("[^2]:") })

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // JS computed pivot "1" — inserting a new footnote before both existing ones
        // forces 1->2, 2->3.
        let insertionGeneration = service.beginImmediateInsertion()
        _ = await service.commitImmediateInsertion(label: "1", projectId: projectId, generation: insertionGeneration)

        let after = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        #expect(after.count == 3, "Expected [^1] (new, empty), [^2] (was [^1]), [^3] (was [^2])")

        let renamedOne = after.first { $0.id == originalOne.id }
        let renamedTwo = after.first { $0.id == originalTwo.id }

        #expect(
            renamedOne?.markdownFragment == "[^2]: First real text.",
            "Original [^1] block survives rename to [^2] under the same id, with its original text intact"
        )
        #expect(
            renamedTwo?.markdownFragment == "[^3]: Second real text.",
            "Original [^2] block survives rename to [^3] under the same id, with its original text intact"
        )

        let newBlock = try #require(after.first { $0.markdownFragment.hasPrefix("[^1]:") })
        #expect(
            newBlock.id != originalOne.id && newBlock.id != originalTwo.id,
            "The new [^1] placeholder is a genuinely new row, not a reused id"
        )
    }

    // MARK: - E6 (Stage E): handleImmediateInsertion's returned blockId is the PIVOT's row,
    // not just any row reconcileNotesBlocks touched in the same call.
    //
    // Same rename-shift scenario as handleImmediateInsertionPreservesIdentityAcrossRename
    // above (both existing definitions get renamed in the same reconciliation pass that
    // inserts the new one), but asserts on the RETURN VALUE this time. This is the exact
    // seam Stage D's diagnostic logs showed working only by label-search luck: before E1,
    // reconcileNotesBlocks's step-6 insert id was discarded entirely, so the cursor-placement
    // notification had no way to name a row at all -- E1 makes it a guarantee by returning
    // the id keyed by label, and this test proves handleImmediateInsertion picks the PIVOT's
    // key out of that map (String(pivot)), not e.g. the first/any entry, and never one of the
    // renamed (pre-existing, real-text) rows that were also written to in this same call.
    @Test("handleImmediateInsertion returns the block id of the label the user actually inserted, not a renamed pre-existing row")
    @MainActor
    func handleImmediateInsertionReturnsPivotBlockIdNotRenamedRow() async throws {
        let seed = """
        Body[^1] and[^2].

        # Notes

        [^1]: First real text.

        [^2]: Second real text.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let before = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let originalOne = try #require(before.first { $0.markdownFragment.hasPrefix("[^1]:") })
        let originalTwo = try #require(before.first { $0.markdownFragment.hasPrefix("[^2]:") })

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // Pivot "1": both pre-existing definitions get renamed (1->2, 2->3) in the SAME
        // reconciliation pass that inserts the new blank [^1] row -- exactly the shape where
        // "any row this call touched" and "the row the user actually inserted" diverge.
        let insertionGeneration = service.beginImmediateInsertion()
        let insertedBlockId = await service.commitImmediateInsertion(
            label: "1", projectId: projectId, generation: insertionGeneration)

        let after = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let newBlock = try #require(after.first { $0.markdownFragment.hasPrefix("[^1]:") })
        let renamedOne = try #require(after.first { $0.id == originalOne.id }) // now "[^2]:"
        let renamedTwo = try #require(after.first { $0.id == originalTwo.id }) // now "[^3]:"

        #expect(insertedBlockId == newBlock.id, "Must name the genuinely-new [^1] row")
        #expect(
            insertedBlockId != renamedOne.id && insertedBlockId != renamedTwo.id,
            "Must NOT name either renamed pre-existing row, even though reconcileNotesBlocks wrote to them in the same call"
        )
        #expect(newBlock.markdownFragment == "[^1]: ", "Sanity: the named row really is the new blank definition")
        #expect(renamedOne.markdownFragment == "[^2]: First real text.")
        #expect(renamedTwo.markdownFragment == "[^3]: Second real text.")
    }

    @Test("handleImmediateInsertion returns the correct pivot id on a pure append (no renames in play)")
    @MainActor
    func handleImmediateInsertionReturnsPivotBlockIdOnAppend() async throws {
        let seed = """
        Body[^1].

        # Notes

        [^1]: Only definition.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // Pivot "2": appends after the existing [^1], nothing to rename.
        let insertionGeneration = service.beginImmediateInsertion()
        let insertedBlockId = try #require(
            await service.commitImmediateInsertion(label: "2", projectId: projectId, generation: insertionGeneration))

        let after = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let newBlock = try #require(after.first { $0.markdownFragment.hasPrefix("[^2]:") })
        let untouchedOne = try #require(after.first { $0.markdownFragment.hasPrefix("[^1]:") })

        #expect(insertedBlockId == newBlock.id)
        #expect(insertedBlockId != untouchedOne.id)
    }
}

// MARK: - Continuation ownership (multi-paragraph footnote fix)
//
// Split into its own extension (rather than growing the primary struct body further) to
// stay under swiftlint's type_body_length threshold — SwiftLint counts an extension's body
// separately from the type's own declaration.
extension FootnoteSyncTests {
    @Test("reconcileNotesBlocks: continuation ownership survives a rename of its owning label")
    @MainActor
    func reconcileNotesBlocksContinuationOwnershipSurvivesRename() throws {
        let seed = """
        Body[^1] and[^2].

        # Notes

        [^1]: First definition.

        [^2]: Second definition.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let seeded = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let def1 = try #require(seeded.first { $0.markdownFragment.hasPrefix("[^1]:") })
        let def2 = try #require(seeded.first { $0.markdownFragment.hasPrefix("[^2]:") })

        // Manually seed a continuation paragraph directly after each definition -- exactly
        // the shape a real reparse produces for a multi-paragraph footnote (isNotes: true,
        // no "[^N]:" prefix of its own). Constructed directly (bypassing the insert-path and
        // replace-path fixes) so this test exercises ONLY reconcileNotesBlocks' own
        // ownership logic, per this task's independence requirement.
        var continuationOfOne = Block(
            projectId: projectId, sortOrder: def1.sortOrder + 0.1, blockType: .paragraph,
            textContent: "Continuation that belongs to the first footnote.",
            markdownFragment: "Continuation that belongs to the first footnote.",
            isNotes: true
        )
        var continuationOfTwo = Block(
            projectId: projectId, sortOrder: def2.sortOrder + 0.1, blockType: .paragraph,
            textContent: "Continuation that belongs to the second footnote.",
            markdownFragment: "Continuation that belongs to the second footnote.",
            isNotes: true
        )
        try db.write { database in
            try continuationOfOne.insert(database)
            try continuationOfTwo.insert(database)
        }
        let continuationOfOneId = continuationOfOne.id
        let continuationOfTwoId = continuationOfTwo.id

        // Rename BOTH labels in one call -- the load-bearing scenario: ownership must
        // survive even when both owning definitions move to new labels simultaneously (an
        // overlapping shift, same as reconcileNotesBlocks' other rename tests).
        try db.write { database in
            try FootnoteSyncService.reconcileNotesBlocks(
                db: database, projectId: projectId,
                targetRefs: ["3", "4"], renameMap: ["1": "3", "2": "4"]
            )
        }

        let after = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes }
            .sorted { $0.sortOrder < $1.sortOrder }

        // Neither continuation was deleted by the renamed-label reconciliation.
        #expect(after.contains { $0.id == continuationOfOneId }, "Continuation of [^1] must survive the rename")
        #expect(after.contains { $0.id == continuationOfTwoId }, "Continuation of [^2] must survive the rename")

        // Ownership survived the rename: each continuation must still sit IMMEDIATELY after
        // its (renamed) owning definition, in final sortOrder order -- proving `sortOrder`
        // positional adjacency (the load-bearing assumption) held through the rename.
        let renamedThreeIndex = try #require(after.firstIndex { $0.markdownFragment.hasPrefix("[^3]:") })
        let renamedFourIndex = try #require(after.firstIndex { $0.markdownFragment.hasPrefix("[^4]:") })

        #expect(renamedThreeIndex + 1 < after.count)
        if renamedThreeIndex + 1 < after.count {
            #expect(
                after[renamedThreeIndex + 1].id == continuationOfOneId,
                "The continuation that belonged to [^1] must still immediately follow it under its new label [^3]"
            )
        }

        #expect(renamedFourIndex + 1 < after.count)
        if renamedFourIndex + 1 < after.count {
            #expect(
                after[renamedFourIndex + 1].id == continuationOfTwoId,
                "The continuation that belonged to [^2] must still immediately follow it under its new label [^4]"
            )
        }
    }

    @Test("reconcileNotesBlocks cascade-delete never touches dual-flagged (isBibliography) rows")
    @MainActor
    func reconcileNotesBlocksCascadeDeleteExcludesBibliographyRows() throws {
        // A legacy shape: a heading whose configured bibliography-opening title collided
        // with "Notes" can leave bibliography entries flagged BOTH isNotes and
        // isBibliography (see docs/deferred/bibliography-heading-collision-ambiguity.md and
        // BlockParser.swift's independent inBibliographySection/inNotesSection tracking).
        // Hand-constructed directly (bypassing real parse/settings) to isolate exactly this
        // shape: a real footnote followed, in sortOrder, by dual-flagged rows that do NOT
        // parse as "[^N]:" -- exactly where an ownership walk with no isBibliography
        // exclusion would (wrongly) attribute them to the footnote as its continuations.
        let db = try TestFixtureFactory.createTemporary(content: "Just a plain document.")
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        try db.write { database in
            try Block.filter(Block.Columns.projectId == projectId).deleteAll(database)
        }

        var notesHeading = Block(
            projectId: projectId, sortOrder: 1, blockType: .heading, textContent: "Notes",
            markdownFragment: "# Notes", headingLevel: 1, isNotes: true
        )
        var def1 = Block(
            projectId: projectId, sortOrder: 2, blockType: .paragraph,
            textContent: "A real footnote.", markdownFragment: "[^1]: A real footnote.", isNotes: true
        )
        var bibEntry1 = Block(
            projectId: projectId, sortOrder: 3, blockType: .paragraph,
            textContent: "Smith, J. (2023). A bibliography entry.",
            markdownFragment: "Smith, J. (2023). A bibliography entry.",
            isBibliography: true, isNotes: true
        )
        var bibEntry2 = Block(
            projectId: projectId, sortOrder: 4, blockType: .paragraph,
            textContent: "Jones, K. (2022). Another entry.",
            markdownFragment: "Jones, K. (2022). Another entry.",
            isBibliography: true, isNotes: true
        )
        try db.write { database in
            try notesHeading.insert(database)
            try def1.insert(database)
            try bibEntry1.insert(database)
            try bibEntry2.insert(database)
        }

        // Remove [^1] from the target set -- the user deleted its reference. Cascade-delete
        // must remove ONLY [^1]'s own row, never the bibliography entries sitting after it.
        try db.write { database in
            try FootnoteSyncService.reconcileNotesBlocks(db: database, projectId: projectId, targetRefs: [])
        }

        let after = try TestFixtureFactory.fetchBlocks(from: db)
        #expect(
            after.contains { $0.id == bibEntry1.id },
            "A dual-flagged bibliography entry must survive [^1]'s deletion -- it is never [^1]'s continuation"
        )
        #expect(
            after.contains { $0.id == bibEntry2.id },
            "A dual-flagged bibliography entry must survive [^1]'s deletion -- it is never [^1]'s continuation"
        )
        #expect(
            !after.contains { $0.id == def1.id },
            "[^1] itself must still be deleted -- it was correctly removed from the target set"
        )
    }

    @Test("A debounced rebuild with already-correct refs performs zero writes")
    @MainActor
    func debouncedUpdateNotesBlockIsNoOpWhenNothingChanged() async throws {
        let seed = """
        Body[^1] and[^2].

        # Notes

        [^1]: First real text.

        [^2]: Second real text.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        let before = try TestFixtureFactory.fetchBlocks(from: db).filter { $0.isNotes }
        let beforeById = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })

        // Refs already match the DB exactly (sequential, no renumbering needed) — a
        // debounced rebuild scheduled for this state must be a pure no-op at the write level.
        await service.performFootnoteUpdate(
            refs: ["1", "2"], projectId: projectId, fullContent: seed, scheduledGeneration: 0
        )

        let after = try TestFixtureFactory.fetchBlocks(from: db).filter { $0.isNotes }
        #expect(after.count == before.count, "No blocks should be added or removed")
        for (id, beforeBlock) in beforeById {
            let afterBlock = after.first { $0.id == id }
            #expect(
                afterBlock?.updatedAt == beforeBlock.updatedAt,
                "Block \(id) must be untouched (same updatedAt) when nothing actually changed"
            )
        }
    }

    @Test("Guaranteed resync recovers a debounce that an unrelated immediate insertion silently cancelled")
    @MainActor
    func guaranteedResyncRunsUnrelatedDroppedDebounce() async throws {
        // Body already contains [^1] (defined) and a freshly pasted [^2] ref with no
        // definition yet — its debounce (refs=["1","2"]) hasn't fired.
        let seed = """
        Body[^1] and pasted[^2] ref.

        # Notes

        [^1]: Real definition one.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // 1. That paste would have scheduled a debounce for refs=["1","2"] at generation 0.
        //    Not simulated as a real Task here — the existing race tests already establish
        //    that a cancelled/stale debounce never reaches performFootnoteUpdate at all.

        // 2. Before it fires, an unrelated immediate insertion happens elsewhere in the
        //    live document. JS's live scan finds both [^1] and [^2] positioned before the
        //    cursor, so it computes pivot "3" (a pure append). This cancels the pending
        //    debounce and bumps syncGeneration — but handleImmediateInsertion only reads
        //    the DB's Notes blocks (which don't have [^2] yet), so its own delta creates
        //    [^3] without ever learning [^2] exists.
        let bodyAfterInsertion = """
        Body[^1] and pasted[^2] ref. New footnote[^3] too.

        # Notes

        [^1]: Real definition one.
        """
        let insertionGeneration = service.beginImmediateInsertion()
        _ = await service.commitImmediateInsertion(label: "3", projectId: projectId, generation: insertionGeneration)

        let midway = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let midwayLabels = Set(midway.compactMap { FootnoteSyncService.parseNotesLabel(from: $0.markdownFragment)?.label })
        #expect(
            midwayLabels == Set(["1", "3"]),
            "handleImmediateInsertion's own delta knows nothing about [^2] — it's silently missing here without the fix"
        )

        // 3. Guaranteed resync: ContentView calls checkAndUpdateFootnotes again with the
        //    live document's fresh content once contentState returns to idle — this is the
        //    fix under test. Without it, nothing else re-triggers a check (onChange was
        //    suppressed for the whole immediate-insertion flow), so [^2] would stay missing
        //    forever.
        let refreshedRefs = FootnoteSyncService.extractFootnoteRefs(from: bodyAfterInsertion)
        service.checkAndUpdateFootnotes(
            footnoteRefs: refreshedRefs, projectId: projectId, fullContent: bodyAfterInsertion
        )
        // Drive the newly-scheduled debounce synchronously (avoids a real 3s sleep in the
        // test) via `flushPendingSync()` -- NOT a second, manual `performFootnoteUpdate`
        // call with a hand-matched generation, which left the REAL debounce `Task`
        // `checkAndUpdateFootnotes` just scheduled alive and uncancelled, asleep for a
        // real 3 seconds past this test's own return (round 3 review: harmless today,
        // since it captures `[weak self]` and no-ops once `service` deallocates, but a
        // latent source of cross-test scheduler noise). `flushPendingSync()` cancels
        // that same `Task` AND drives the identical pending snapshot (refs, projectId,
        // fullContent, and the generation `checkAndUpdateFootnotes` captured at
        // schedule time -- 1, matching syncGeneration after the immediate insertion
        // above) -- functionally identical to the old manual call, without leaking a
        // live Task.
        await service.flushPendingSync()

        let after = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        #expect(after.count == 3, "Expected exactly [^1], [^2], [^3] — no duplicates")
        let afterLabels = Set(after.compactMap { FootnoteSyncService.parseNotesLabel(from: $0.markdownFragment)?.label })
        #expect(afterLabels == Set(["1", "2", "3"]), "Guaranteed resync recovers the dropped [^2] entry")
    }
}

// MARK: - Out-of-order references after a committed write (t-e5a271c1 / t-8dc76a0b, reproducer R1)
//
// A section move (drag in the Outline sidebar) changes the ORDER of the footnote references in the text but not which labels exist. The
// renumber the service would make ends in 1..N, the same list it last committed. `performFootnoteUpdate` hashes that AFTER-renumber list
// and returned at its `contentHash != lastRenumberedHash` guard, so a reorder that nothing had made the service forget (a zoomed drag, a
// timer check after a move, the settle of a second command) was skipped for good: references and Notes stayed out of reading order. The
// guard must skip only when there is nothing to renumber AND the labels equal the committed ones.

/// The `.renumberFootnotes` notifications posted while it is alive, with their mappings (the same recorder as ReorderFootnoteSettleTests
/// keeps private). Observed without a queue, so a post made on the main thread has been recorded when `post` returns.
private final class FootnoteSyncRenumberLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String: String]] = []
    private var token: NSObjectProtocol?

    init() {
        token = NotificationCenter.default.addObserver(forName: .renumberFootnotes, object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            let mapping = (note.userInfo?["mapping"] as? [String: String]) ?? [:]
            self.lock.lock()
            self.recorded.append(mapping)
            self.lock.unlock()
        }
    }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }

    var mappings: [[String: String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

extension FootnoteSyncTests {
    @Test("""
        R1: after a write committed [1,2,3], a resync whose references read [3,1,2] (the chapter holding [^3] was moved to the top) \
        renumbers them to 1,2,3 and moves each Notes definition with its reference, instead of being skipped as "nothing changed"
        """)
    @MainActor
    func outOfOrderRefsAfterCommittedWriteStillRenumber() async throws {
        let original = """
        Alpha[^1] beta[^2] gamma[^3].

        # Notes

        [^1]: Text of A.

        [^2]: Text of B.

        [^3]: Text of C.
        """
        // The text after a move that put the paragraph with [^3] first. A move never touches the editor's Notes.
        let moved = """
        Gamma[^3] alpha[^1] beta[^2].

        # Notes

        [^1]: Text of A.

        [^2]: Text of B.

        [^3]: Text of C.
        """
        let db = try TestFixtureFactory.createTemporary(content: original)
        let projectId = try TestFixtureFactory.getProjectId(from: db)
        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // The write every session starts with (the open-time check): [1,2,3] is committed, the Notes already match.
        await service.resyncNow(footnoteRefs: ["1", "2", "3"], projectId: projectId, fullContent: original)
        #expect(service.lastKnownRefs == ["1", "2", "3"], "precondition: [1,2,3] is committed")
        let log = FootnoteSyncRenumberLog()

        // The move's resync. The references read in the new order; the rule (renumber into reading order) says 3->1, 1->2, 2->3.
        await service.resyncNow(footnoteRefs: ["3", "1", "2"], projectId: projectId, fullContent: moved)

        let expectedMapping = ["3": "1", "1": "2", "2": "3"]
        let ours = log.mappings.filter { $0 == expectedMapping }
        #expect(
            ours.count == 1,
            "the editor was never told to renumber [3,1,2] into [1,2,3] (the lastRenumberedHash guard skipped it): posted \(log.mappings)")

        // Row k holds the note of the reference that now reads k-th: C, A, B.
        let definitions = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.markdownFragment)
        #expect(
            definitions == ["[^1]: Text of C.", "[^2]: Text of A.", "[^3]: Text of B."],
            "the Notes did not follow the references into reading order: \(definitions)")
        #expect(service.lastKnownRefs == ["1", "2", "3"], "the service must hold 1,2,3 afterwards: \(service.lastKnownRefs)")
    }
}

// MARK: - A renumber the editor could not apply is not posted again (t-8dc76a0b, review F4)
//
// Since fix A1 `performFootnoteUpdate` no longer skips references that read out of order just because their renumbered list equals the
// committed one. If the editor cannot apply a mapping (a `[^9]` inside inline code is read by the service's scanner but is no reference in
// the editor), the references still read the same at the next check, and every debounced burst would post the same mapping again. The
// service remembers the references the last POSTED mapping was computed from (`lastPostedRenumberRefs`) and skips a debounced renumber for
// those very references; any check that reads different references (the editor moved on) forgets it, so a later real move with the same
// reference order is renumbered again. An explicit resync (`resyncNow`, a structural command's settle) always renumbers once (R1 above).

extension FootnoteSyncTests {
    @Test("""
        F4: a renumber posted for the references [3,1,2] that left them reading [3,1,2] (the editor could not apply it) is not posted \
        again by the next debounced burst; once a check has read different references, the same out-of-order list is renumbered again
        """)
    @MainActor
    func renumberIsNotPostedAgainForReferencesTheEditorCouldNotApply() async throws {
        let original = "Alpha[^1] beta[^2] gamma[^3].\n\n# Notes\n\n[^1]: Text of A.\n\n[^2]: Text of B.\n\n[^3]: Text of C."
        let moved = "Gamma[^3] alpha[^1] beta[^2].\n\n# Notes\n\n[^1]: Text of A.\n\n[^2]: Text of B.\n\n[^3]: Text of C."
        let db = try TestFixtureFactory.createTemporary(content: original)
        let projectId = try TestFixtureFactory.getProjectId(from: db)
        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)
        await service.resyncNow(footnoteRefs: ["1", "2", "3"], projectId: projectId, fullContent: original)
        #expect(service.lastKnownRefs == ["1", "2", "3"], "precondition: [1,2,3] is committed")
        let log = FootnoteSyncRenumberLog()
        let expectedMapping = ["3": "1", "1": "2", "2": "3"]

        // Burst 1: the references read [3,1,2]; the renumber is posted once.
        service.checkAndUpdateFootnotes(footnoteRefs: ["3", "1", "2"], projectId: projectId, fullContent: moved)
        await service.flushPendingSync()
        #expect(log.mappings.filter { $0 == expectedMapping }.count == 1, "premise: the first burst posts the renumber once: \(log.mappings)")

        // The editor could not apply it: the next check reads the same references and the next burst fires. Nothing new may be posted.
        service.checkAndUpdateFootnotes(footnoteRefs: ["3", "1", "2"], projectId: projectId, fullContent: moved)
        await service.flushPendingSync()
        #expect(
            log.mappings.filter { $0 == expectedMapping }.count == 1,
            "the same renumber was posted again onto an editor that could not apply it (every burst would repeat it): \(log.mappings)")

        // The editor applied a renumber after all: a check reads [1,2,3]. Later the user moves a section again and the references read
        // [3,1,2] once more: that is a real move and is renumbered.
        service.checkAndUpdateFootnotes(footnoteRefs: ["1", "2", "3"], projectId: projectId, fullContent: original)
        service.checkAndUpdateFootnotes(footnoteRefs: ["3", "1", "2"], projectId: projectId, fullContent: moved)
        await service.flushPendingSync()
        #expect(
            log.mappings.filter { $0 == expectedMapping }.count == 2,
            "a later real move with the same reference order was skipped as already posted: \(log.mappings)")
    }
}

// MARK: - A resync that reads Swift's lagging copy does not renumber a second time (round 3, diagnosis 1)
//
// In Rich Text a posted renumber never reaches Swift's copy of the text (`EditorViewState.content`): the page applies the mapping without
// sending a content push, and the copy catches up only when the Notes rebuild the post's write starts assigns the database's text. A second
// command's resync (`resyncNow(read:)`, which reads that copy) that waited for the first one's post therefore read the very text the first
// had read and renumbered it again: the mapping hit the page twice (the VM article run read [1,2,3,4,7,5,6] for [1,2,3,4,6,7,5]).
// The post sets a flag at post time (`postedRenumberAwaitsCopy`: "a renumber was posted and Swift's copy has not been replaced since");
// `resyncNow(read:)` skips while it is set, whatever text the read returns, and every place that replaces Swift's copy clears it
// (`noteSwiftCopyReplaced`, called beside each assignment of `content`). A replacement BEFORE the post is overwritten by the post.

private enum LaggingCopyDoc {
    static let original = "Alpha[^1] beta[^2] gamma[^3].\n\n# Notes\n\n[^1]: Text of A.\n\n[^2]: Text of B.\n\n[^3]: Text of C."
    /// The text after a move that put the paragraph with [^3] first: the references read [3,1,2], the editor's Notes are untouched.
    static let moved = "Gamma[^3] alpha[^1] beta[^2].\n\n# Notes\n\n[^1]: Text of A.\n\n[^2]: Text of B.\n\n[^3]: Text of C."
    /// What the references [3,1,2] renumber to, in reading order.
    static let mapping = ["3": "1", "1": "2", "2": "3"]
}

/// What `committedService()` hands each test: the temporary database, its project id and the committed service.
private struct LaggingCopyRig {
    let db: ProjectDatabase
    let projectId: String
    let service: FootnoteSyncService
}

extension FootnoteSyncTests {
    /// A service with [1,2,3] committed over `LaggingCopyDoc.original` (the write every session starts with).
    @MainActor
    private func committedService() async throws -> LaggingCopyRig {
        let db = try TestFixtureFactory.createTemporary(content: LaggingCopyDoc.original)
        let projectId = try TestFixtureFactory.getProjectId(from: db)
        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)
        await service.resyncNow(footnoteRefs: ["1", "2", "3"], projectId: projectId, fullContent: LaggingCopyDoc.original)
        #expect(service.lastKnownRefs == ["1", "2", "3"], "precondition: [1,2,3] is committed")
        return LaggingCopyRig(db: db, projectId: projectId, service: service)
    }

    /// The `read:` a structural command's settle passes: Swift's copy of the text, which a test keeps stale on purpose.
    private func swiftCopyRead(_ text: String) -> () -> (refs: [String], content: String) {
        { (refs: FootnoteSyncService.extractFootnoteRefs(from: text), content: text) }
    }

    @MainActor
    private func notesRows(_ db: ProjectDatabase) throws -> [String] {
        try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.markdownFragment)
    }

    @Test("""
        Round 3: a second resync that reads the very text the first one's post was computed from (Swift's copy lags the page: the page applied \
        the renumber and sent no content) is skipped: no second mapping is posted and the Notes are not renamed a second time
        """)
    @MainActor
    func aResyncReadingTheTextAlreadyRenumberedDoesNotRenumberAgain() async throws {
        let rig = try await committedService()
        let log = FootnoteSyncRenumberLog()
        let read = swiftCopyRead(LaggingCopyDoc.moved)

        // The first command's resync reads [3,1,2], posts 3->1, 1->2, 2->3 and writes the Notes in reading order.
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1, "premise: the first resync posts the renumber: \(log.mappings)")
        #expect(rig.service.postedRenumberAwaitsCopy, "the post did not record that Swift's copy now lags the page")

        // The second command's resync (a delete's settle) reads Swift's copy again. Nothing reached it in between, so it reads the same text.
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1,
            "the second resync renumbered text the page had already renumbered (the mapping reached the page twice): \(log.mappings)")
        let rows = try notesRows(rig.db)
        #expect(rows == ["[^1]: Text of C.", "[^2]: Text of A.", "[^3]: Text of B."], "the Notes were renamed a second time: \(rows)")
        #expect(rig.service.lastKnownRefs == ["1", "2", "3"], "the service must hold 1,2,3: \(rig.service.lastKnownRefs)")
    }

    @Test("""
        Round 3 (the VM run that failed again, second guard): a replacement of Swift's copy that leaves the SAME stale text clears the flag but \
        not the text of the post, so the next read of that text is still skipped (the page already carries the renumber)
        """)
    @MainActor
    func aReplacementThatLeavesTheSameTextDoesNotLetTheNextReadRenumberAgain() async throws {
        let rig = try await committedService()
        let log = FootnoteSyncRenumberLog()
        let read = swiftCopyRead(LaggingCopyDoc.moved)
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1, "premise: the first resync posts the renumber: \(log.mappings)")
        #expect(rig.service.lastPostedRenumberContent == LaggingCopyDoc.moved, "the post did not record the text it was computed from")

        // Some site replaced the copy with the very same (still pre-renumber) text, e.g. a rebuild's assignment of text read from the database.
        rig.service.noteSwiftCopyReplaced()
        #expect(!rig.service.postedRenumberAwaitsCopy, "noteSwiftCopyReplaced must clear the flag")
        #expect(rig.service.lastPostedRenumberContent == LaggingCopyDoc.moved, "an ordinary replacement must not forget the text of the post")
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", forgetCommittedHash: true, read: read)

        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1,
            "the second resync renumbered the same stale text the first one had read, after a replacement cleared the flag: \(log.mappings)")
        let rows = try notesRows(rig.db)
        #expect(rows == ["[^1]: Text of C.", "[^2]: Text of A.", "[^3]: Text of B."], "the Notes were renamed a second time: \(rows)")
    }

    @Test("""
        Round 3: a copy replaced with DIFFERENT text after the post (new typing, a rebuild's merge) makes the next resync renumber what it reads: \
        neither guard applies to text the post was not computed from
        """)
    @MainActor
    func aReplacementWithDifferentTextLetsTheNextReadRenumber() async throws {
        let rig = try await committedService()
        let log = FootnoteSyncRenumberLog()
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: swiftCopyRead(LaggingCopyDoc.moved))
        #expect(log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1, "premise: the first resync posts the renumber: \(log.mappings)")

        let different = LaggingCopyDoc.moved.replacingOccurrences(of: "\n\n# Notes", with: "\n\nA later paragraph.\n\n# Notes")
        rig.service.noteSwiftCopyReplaced()
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: swiftCopyRead(different))

        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 2,
            "a read of text different from the one the post was computed from, after the copy was replaced, was skipped: \(log.mappings)")
    }

    @Test("""
        Round 3: a resync that hands over its own text (no read) is never skipped by the lagging-copy guard, even while the flag says a renumber \
        was posted and the copy has not been replaced; neither is one that may not renumber (allowRenumber: false, the lifecycle refresh)
        """)
    @MainActor
    func aResyncWithItsOwnTextOrWithoutRenumberIsNeverSkipped() async throws {
        let rig = try await committedService()
        let log = FootnoteSyncRenumberLog()
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: swiftCopyRead(LaggingCopyDoc.moved))
        #expect(rig.service.postedRenumberAwaitsCopy, "premise: the post set the flag")
        #expect(log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1, "premise: the first resync posted the renumber: \(log.mappings)")

        // A caller that hands over its own text (no `read`) renumbers it, whatever was posted last.
        await rig.service.resyncNow(footnoteRefs: ["3", "1", "2"], projectId: rig.projectId, fullContent: LaggingCopyDoc.moved)
        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 2,
            "a resync with its own text (no read) was skipped by the lagging-copy guard: \(log.mappings)")

        // The lifecycle refresh (allowRenumber: false) posts nothing and is not skipped either: it runs and leaves the flag alone.
        rig.service.postedRenumberAwaitsCopy = true
        await rig.service.resyncNow(
            footnoteRefs: [], projectId: rig.projectId, fullContent: "", allowRenumber: false, read: swiftCopyRead(LaggingCopyDoc.moved))
        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 2,
            "a resync that may not renumber posted a mapping: \(log.mappings)")
    }

    @Test("""
        Round 3: reset(), forgetCommittedNotesState() and noteSwiftCopyRestored() clear the flag AND the text of the last post (a quick undo's \
        restore, a project switch, a structural swap: the same text coming back is a real request)
        """)
    @MainActor
    func resetForgetAndRestoreClearThePostedFlagAndText() {
        let service = FootnoteSyncService()
        let clears: [(name: String, run: () -> Void)] = [
            ("forgetCommittedNotesState (the Notes rows were put back)", { service.forgetCommittedNotesState() }),
            ("reset() (a project close or switch)", { service.reset() }),
            ("noteSwiftCopyRestored (a structural swap or put-back)", { service.noteSwiftCopyRestored() })
        ]
        for clear in clears {
            service.postedRenumberAwaitsCopy = true
            service.lastPostedRenumberContent = LaggingCopyDoc.moved
            clear.run()
            #expect(!service.postedRenumberAwaitsCopy, "\(clear.name) kept the flag")
            #expect(service.lastPostedRenumberContent == nil, "\(clear.name) kept the text of the last post")
        }
    }

    @Test("""
        Round 3: every place on the editor state that replaces Swift's copy of the text (an accepted page report in either editor, a rebuild's \
        merge, the project reset) makes the footnote service forget the text of its last post
        """)
    @MainActor
    func theEditorStateForgetsThePostedTextWhereItReplacesItsCopy() {
        let service = FootnoteSyncService()
        let state = EditorViewState()
        state.footnoteSyncService = service
        let sites: [(name: String, replace: () -> Void)] = [
            ("noteEditorReport", { state.noteEditorReport("page text") }),
            ("richTextReportAccepted (Rich Text, an accepted page report)", { state.richTextReportAccepted("page text", wasUndo: false) }),
            ("sourceReportAccepted (Markdown, an accepted page report)", { state.sourceReportAccepted("page text", wasUndo: false) }),
            ("markRebuildMerge (the rebuilds, the footnote insertion, the managed-region re-push)", { state.markRebuildMerge("merged text") }),
            ("resetRebuildMergeState (the project reset)", { state.resetRebuildMergeState() }),
            ("noteSwiftCopyReplaced", { state.noteSwiftCopyReplaced() })
        ]
        for site in sites {
            service.postedRenumberAwaitsCopy = true
            service.lastPostedRenumberContent = LaggingCopyDoc.moved
            site.replace()
            #expect(!service.postedRenumberAwaitsCopy, "\(site.name) did not make the footnote service forget the posted renumber")
            // The text of the post is the second guard: an ordinary replacement must leave it (a replacement with the same stale text is the case).
            #expect(
                service.lastPostedRenumberContent == LaggingCopyDoc.moved,
                "\(site.name) forgot the text of the post; only a restore, a forget and reset() may")
        }
    }

    @Test("""
        Round 3 (review finding 1): a page report accepted while the first resync waits in the writer (after its read, before its post) changes \
        Swift's copy but not the fact that the page then receives the renumber: the second resync, which reads that newer copy, is still skipped
        """)
    @MainActor
    func aReportAcceptedBeforeThePostDoesNotLetTheNextReadRenumberAgain() async throws {
        let rig = try await committedService()
        let state = EditorViewState()
        state.footnoteSyncService = rig.service
        state.currentProjectId = rig.projectId
        state.content = LaggingCopyDoc.moved
        let log = FootnoteSyncRenumberLog()
        let read = state.liveFootnoteRead(projectId: rig.projectId)
        // The same document with a paragraph without a reference added (the delete's or one typed letter's report): its references still
        // read [3,1,2], as the page's text does until the renumber reaches it. The hook runs after the first resync's read and before its post.
        let later = LaggingCopyDoc.moved.replacingOccurrences(of: "\n\n# Notes", with: "\n\nA later paragraph.\n\n# Notes")
        #expect(later != LaggingCopyDoc.moved, "set-up: the report's text differs from the text the first resync read")
        rig.service.testInFlightHook = {
            state.content = later
            state.richTextReportAccepted(later, wasUndo: false)
        }

        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        rig.service.testInFlightHook = nil
        #expect(log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1, "premise: the first resync posted the renumber: \(log.mappings)")
        #expect(state.content == later, "set-up: Swift's copy holds the report accepted during the wait")
        #expect(rig.service.postedRenumberAwaitsCopy, "the post must set the flag at post time, overwriting the clear the earlier report made")

        // The second command's resync reads the report's text (not the text the first one read): the page already carries the renumber.
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1,
            Comment(rawValue: "the second resync renumbered text the page had already renumbered (the report accepted " +
                "during the first one's wait made it read a text other than the one the first read): \(log.mappings)"))
        let rows = try notesRows(rig.db)
        #expect(rows == ["[^1]: Text of C.", "[^2]: Text of A.", "[^3]: Text of B."], "the Notes were renamed a second time: \(rows)")
    }

    @Test("""
        Round 3: through the editor state, a page report of DIFFERENT text accepted after a post makes the next resync that reads Swift's copy \
        renumber it; without a report, and with a report that leaves the same text, the next resync is skipped
        """)
    @MainActor
    func anAcceptedPageReportOfDifferentTextMakesTheNextReadRenumberAgain() async throws {
        let rig = try await committedService()
        let state = EditorViewState()
        state.footnoteSyncService = rig.service
        state.currentProjectId = rig.projectId
        state.content = LaggingCopyDoc.moved
        let log = FootnoteSyncRenumberLog()
        let read = state.liveFootnoteRead(projectId: rig.projectId)

        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1, "premise: the first resync posts the renumber: \(log.mappings)")

        // Nothing reached Swift's copy: skipped.
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1,
            "no report was accepted, yet the second resync posted again: \(log.mappings)")

        // A report that leaves the same stale text clears the flag but not the text of the post: still skipped (second guard).
        state.content = LaggingCopyDoc.moved
        state.richTextReportAccepted(LaggingCopyDoc.moved, wasUndo: false)
        #expect(!rig.service.postedRenumberAwaitsCopy, "the accepted report must clear the flag")
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 1,
            "a report that left the same text let the next resync renumber it a second time: \(log.mappings)")

        // A report of different text (the user typed; the page's own new text): the copy is new, so the next read renumbers.
        let typed = LaggingCopyDoc.moved.replacingOccurrences(of: "\n\n# Notes", with: "\n\nTyped.\n\n# Notes")
        state.content = typed
        state.richTextReportAccepted(typed, wasUndo: false)
        await rig.service.resyncNow(footnoteRefs: [], projectId: rig.projectId, fullContent: "", read: read)
        #expect(
            log.mappings.filter { $0 == LaggingCopyDoc.mapping }.count == 2,
            "a resync after an accepted report of different text was skipped as already renumbered: \(log.mappings)")
    }
}
