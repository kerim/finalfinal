//
//  SystemWriteOrderingTests+FootnoteRecovery.swift
//  final finalTests
//
//  The Notes-write failure recovery table of SystemWriteOrderingTests (Phase 2, t-94369a83, §6): a Notes system write is
//  forced to FAIL (`setQueryOnly`) through the real, full stack, and the tests check how `FootnoteSyncService` carries or
//  inverts its rename maps -- T9c with a newer update pending, T9 with none.
//
//  T9c is this file's first (and highest-priority) test: it verifies the ONE judgment
//  call the round-3 coder dispatch flagged as its own least-certain -- exactly how
//  `FootnoteSyncService.composeRenameMaps(carried:own:)` chains two rename maps
//  together when a Notes system write fails while a newer Notes update is already
//  pending. See that function's own doc comment (FootnoteSyncService.swift) for the
//  claimed rule ("own wins on shared source labels; a carried entry whose target is
//  itself an own source label chains through to own's final target") -- this test
//  proves that rule against real `reconcileNotesBlocks` behavior, not just against the
//  rule's own prose.
//
//  An extension of the same suite as SystemWriteOrderingTests.swift: it inherits that suite's `.serialized` trait, its
//  one-minute time limit and its MainActor isolation. It is a separate file only because of SwiftLint's file_length /
//  type_body_length caps (t-86353f71).
//

import Foundation
import GRDB
import Testing
@testable import final_final

/// Thread-safe recorder of every `.renumberFootnotes` notification's `"mapping"`
/// payload. Mirrors `WriterEventRecorder` (DocumentWriterTests.swift)'s NSLock-guarded
/// shape: `NotificationCenter.addObserver(forName:object:queue:using:)`'s `using`
/// closure is `@Sendable`, so a plain captured `var` can't be mutated from inside it
/// under Swift 6 concurrency checking, and `queue: nil` delivers synchronously on the
/// posting thread anyway (no `Task`-hop race to guard against), so a plain NSLock is
/// both correct and simpler than the `Task { @MainActor in ... }` wrapping other files
/// in this target use for cross-thread posts.
private final class RenumberNotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var mappings: [[String: String]] = []
    func note(_ mapping: [String: String]) {
        lock.withLock { mappings.append(mapping) }
    }
    var all: [[String: String]] { lock.withLock { mappings } }
}

extension SystemWriteOrderingTests {

    // T9c -- REWRITTEN (review round, t-94369a83 Phase 2, finding #3): the original
    // version of this test used deliberately unusual starting labels (10/20/30) so the
    // editor-space keys 1/2/3 that end up in `composed` never collided with a real
    // database row. That let it verify the CHAINING arithmetic in isolation, but it
    // could not (and did not) catch the real bug found in review: `composeRenameMaps`
    // mixing database-space and editor-space labels, which only produces observable
    // corruption when a rename's target label collides with a database row that is
    // still sitting at that label. This version uses realistic 1/2/3 labels
    // specifically so that collision happens, and asserts the FINAL DATABASE STATE
    // rather than `composeRenameMaps`'s own intermediate dictionary value (whose exact
    // shape is an implementation detail, not the contract this test exists to hold).
    @Test("""
        a failed Notes write with a newer update pending, followed by that newer update deleting the row still sitting at its \
        original label, ends with exactly the surviving definition under its correct final label and original body -- no \
        duplicates, nothing resurrected (review findings #2/#3)
        """)
    func notesWrite_realisticLabelCollision_endsWithCorrectSurvivorNoDuplicates() async throws {
        let seed = """
        Body[^1] and[^2] and[^3].

        # Notes

        [^1]: Alpha body text.

        [^2]: Beta body text.

        [^3]: Gamma body text.
        """
        let stack = try makeStack(content: seed)

        let service = FootnoteSyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)

        let recorder = RenumberNotificationRecorder()
        let token = NotificationCenter.default.addObserver(forName: .renumberFootnotes, object: nil, queue: nil) { note in
            recorder.note(note.userInfo?["mapping"] as? [String: String] ?? [:])
        }
        defer { NotificationCenter.default.removeObserver(token) }

        func defRows() throws -> [Block] {
            try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isNotes && $0.blockType == .paragraph }
        }
        func defByLabel() throws -> [String: (id: String, body: String)] {
            var result: [String: (id: String, body: String)] = [:]
            for block in try defRows() {
                guard let parsed = FootnoteSyncService.parseNotesLabel(from: block.markdownFragment) else { continue }
                result[parsed.label] = (block.id, parsed.text)
            }
            return result
        }

        let originalDefs = try defByLabel()
        #expect(Set(originalDefs.keys) == Set(["1", "2", "3"]), "fixture must start with exactly the 3 seeded labels")
        let originalThreeId = try #require(originalDefs["3"]?.id, "db row [^3] (Gamma) must exist before anything runs")

        // --- Edit 1: the user deletes the reference to [^2]. Editor refs are now
        // ["1","3"] -> own={"3":"2"}. carriedRenameMap starts empty, so composed ==
        // own here (this round doesn't exercise the bug on its own -- it's what sets
        // up the carry). The write is forced to FAIL, with a NEWER Notes update
        // already pending (edit 2, scheduled below, before edit 1's own outcome is
        // known) -- this is Recovery R's own "carry forward" precondition.
        try setQueryOnly(stack.db, true)
        service.checkAndUpdateFootnotes(footnoteRefs: ["1", "3"], projectId: stack.pid, fullContent: seed)
        service.checkAndUpdateFootnotes(footnoteRefs: ["2"], projectId: stack.pid, fullContent: seed)
        await service.performFootnoteUpdate(
            refs: ["1", "3"], projectId: stack.pid, fullContent: seed, scheduledGeneration: 0)

        #expect(recorder.all.count == 1, "edit 1's own forward post -- no inverse, since a newer update is pending")
        #expect(service.testCarriedRenameMap == ["3": "2"], "round 1: composed == own since carried started empty")
        #expect(try defByLabel().keys.sorted() == ["1", "2", "3"], "edit 1's failed write must leave the DB untouched")

        // --- Edit 2 (the "newer update"): the user deletes the reference to the
        // FIRST footnote the editor currently displays -- editor refs are now just
        // ["2"] (displayed; semantically db-original row [^3], since edit 1's own
        // `prepare` already told the editor to show it as "2"). own={"2":"1"}.
        // `composeRenameMaps` must chain db-original "3" -> editor "2" -> "1", i.e.
        // {"3":"1"} -- NOT also add a bogus {"2":"1"} entry (the old bug), which would
        // rename db-original row [^2] (Beta, already orphaned by edit 1) to "1" too,
        // colliding with both the correctly-renamed [^3] row AND the untouched,
        // now-also-stale [^1] (Alpha) row. This write is allowed to succeed.
        try setQueryOnly(stack.db, false)
        await service.performFootnoteUpdate(
            refs: ["2"], projectId: stack.pid, fullContent: seed, scheduledGeneration: 0)

        #expect(recorder.all.count == 2, "edit 2's own forward post -- still never an inverse")
        #expect(service.testCarriedRenameMap.isEmpty, "a successful apply must clear the carry")

        let finalRows = try defRows()
        #expect(finalRows.count == 1, Comment(rawValue:
                "exactly one surviving definition -- got \(finalRows.map(\.markdownFragment)) (a collision leaves " +
                "extra rows sharing label \"1\")"))
        let finalDefs = try defByLabel()
        #expect(finalDefs.keys.sorted() == ["1"])
        #expect(finalDefs["1"]?.body == "Gamma body text.",
                "the survivor must be db-original [^3]'s body -- never [^1]'s (Alpha) or [^2]'s (Beta)")
        #expect(finalDefs["1"]?.id == originalThreeId, Comment(rawValue:
                "the survivor must be db-original [^3], renamed in place -- never a duplicate, and never a " +
                "resurrected [^1] or [^2]"))
    }

    // T9 (the rest of the Notes recovery table, alongside T9c above)
    @Test("""
        a failed Notes write with NO newer update pending posts the INVERSE of its composed mapping to the editor and clears the \
        carry -- the opposite branch from T9c's carry-forward
        """)
    func notesWrite_failedWithNoNewerUpdatePending_postsInverse_clearsCarry() async throws {
        let seed = """
        Body[^3] and[^1] and[^2].

        # Notes

        [^1]: Alpha body.

        [^2]: Beta body.

        [^3]: Gamma body.
        """
        let stack = try makeStack(content: seed)
        let service = FootnoteSyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)

        let recorder = RenumberNotificationRecorder()
        let token = NotificationCenter.default.addObserver(forName: .renumberFootnotes, object: nil, queue: nil) { note in
            recorder.note(note.userInfo?["mapping"] as? [String: String] ?? [:])
        }
        defer { NotificationCenter.default.removeObserver(token) }

        try setQueryOnly(stack.db, true)
        // Deliberately NOT calling `checkAndUpdateFootnotes` first -- no `pendingUpdate`,
        // so Recovery R's "no newer update pending" gate holds and it must post the
        // inverse (T9c's sibling test set `pendingUpdate` first to take the OTHER branch).
        await service.performFootnoteUpdate(
            refs: ["3", "1", "2"], projectId: stack.pid, fullContent: seed, scheduledGeneration: 0)
        try setQueryOnly(stack.db, false)

        #expect(recorder.all.count == 2, "the forward post from prepare, PLUS Recovery R's inverse post")
        guard recorder.all.count == 2 else { return }
        let forward = recorder.all[0]
        let inverse = recorder.all[1]
        #expect(!forward.isEmpty)
        let expectedInverse = Dictionary(uniqueKeysWithValues: forward.map { ($1, $0) })
        #expect(inverse == expectedInverse, "the second post must be the EXACT inverse of the first (key/value swapped)")
        #expect(service.testCarriedRenameMap.isEmpty,
                "nothing to carry forward once the inverse has been posted -- next run starts clean")
        // Round 3 (diagnosis 1): the forward post set `postedRenumberAwaitsCopy`; the inverse undid it, so a resync that reads Swift's copy
        // again must renumber it (the editor is back on the references the failed run started from).
        #expect(!service.postedRenumberAwaitsCopy && service.lastPostedRenumberRefs == nil && service.lastPostedRenumberContent == nil,
                Comment(rawValue: "the inverse post left the record of the forward post in place " +
                    "(postedRenumberAwaitsCopy=\(service.postedRenumberAwaitsCopy), " +
                    "text record kept=\(service.lastPostedRenumberContent != nil))"))

        // Confirm the DB itself was never touched by the failed write (same invariant
        // T9c checks): still the 3 original rows under their original labels.
        let stillOriginal = try TestFixtureFactory.fetchBlocks(from: stack.db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        let labels = Set(stillOriginal.compactMap { FootnoteSyncService.parseNotesLabel(from: $0.markdownFragment)?.label })
        #expect(labels == Set(["1", "2", "3"]), "the failed write must not have touched the database")
    }
}
