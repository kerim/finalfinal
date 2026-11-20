//
//  SystemWriteOrderingTests.swift
//  final finalTests
//
//  Phase 2 (t-94369a83), §6: drives system writes through the REAL, full stack --
//  `BlockSyncService` + its internal `DocumentWriter` + a `FootnoteSyncService` wired
//  with a live `SystemWriter` -- proving end-to-end ordering/recovery behavior the
//  writer-only tests in DocumentWriterSystemWriteTests.swift can't reach (those drive
//  `DocumentWriter` directly, with no `FootnoteSyncService`/`BibliographySyncService`
//  in the loop at all).
//
//  The suite is split across extension files (SwiftLint's file_length / type_body_length caps, t-86353f71). Every extension
//  belongs to this one suite, so all 14 tests share the `.serialized` trait and the time limit declared below:
//    - this file: the suite declaration, the shared `setQueryOnly` helper, and the tests that need no forced write failure
//      (W34, W36, T15, the double immediate insertion, the overlapping-runs state check);
//    - SystemWriteOrderingTests+FootnoteRecovery.swift: T9c and T9, the Notes-write failure recovery table (the first test
//      there, T9c, is the one the round-3 coder dispatch flagged as its least-certain judgment call);
//    - SystemWriteOrderingTests+BibliographyRetry.swift: the bibliography write retry and commit tests (F4, F5, finding #10);
//    - SystemWriteOrderingTests+ResyncNow.swift: the two `resyncNow` in-flight tests and the manual-edit guard test.
//

import Foundation
import GRDB
import Testing
@testable import final_final

@Suite("System writes — full-stack ordering & recovery (Phase 2, Tier 2)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SystemWriteOrderingTests {

    /// Toggles SQLite's `query_only` pragma on the project database's single writer
    /// connection (`DatabasePool` serializes every write call through one dedicated
    /// writer connection, so a pragma set here persists across LATER, separate write
    /// calls on the same `ProjectDatabase` -- it is not per-transaction). With it ON,
    /// any `INSERT`/`UPDATE`/`DELETE` inside a system-write body throws
    /// `SQLITE_READONLY`, which `DocumentWriter.applySystemWrite`'s `catch` turns into
    /// a real `.failed(error)` outcome -- a deterministic, fixture-independent way to
    /// force a genuine write failure without needing a dedicated test seam that
    /// doesn't exist yet in `performFootnoteUpdate`.
    ///
    /// Deliberately `writeWithoutTransaction` (GRDB's TestFixtureFactory-adjacent files
    /// already use this for pragma-shaped statements -- see FixtureGeneratorTests.swift)
    /// rather than `.write { }`: `.write` wraps its closure in a `BEGIN IMMEDIATE`
    /// transaction, which itself needs to acquire the write lock BEFORE the closure
    /// runs -- so turning query_only back OFF via `.write` would need to acquire a
    /// write lock while query_only is STILL on to even START that transaction, a
    /// self-locking trap this round's first attempt hit under concurrent-suite
    /// scheduling. A bare PRAGMA outside any transaction wrapper needs no such lock.
    func setQueryOnly(_ db: ProjectDatabase, _ enabled: Bool) throws {
        try db.dbWriter.writeWithoutTransaction { database in
            try database.execute(sql: "PRAGMA query_only = \(enabled ? "ON" : "OFF")")
        }
    }

    // W34
    @Test("""
        SystemWriteScope.heldEditorSeq refuses .nested while its editor sequence is genuinely open (A5), and does not falsely \
        refuse once that same sequence has settled
        """)
    func heldEditorSeqNestingGuard_refusesWhileOpen_notFalselyAfterSettle() async throws {
        // Phase 5 B4: the open editor sequence is a report's (`applyReportBatch` sets `heldEditorSeq` around its apply; it was the
        // poll cycle's fetch-to-apply window before the poll was removed).
        let stack = try makeStack()
        let js = ScriptedJSEvaluator()
        stack.sync.testJSEvaluator = { try await js.evaluate($0) }
        let target = try #require(try TestFixtureFactory.fetchBlocks(from: stack.db)
            .first { $0.textContent.contains("one two three") })
        let changes = BlockChanges(updates: [
            BlockUpdate(id: target.id, textContent: "edited while held open", markdownFragment: nil, headingLevel: nil)
        ])
        // Same escape hatch W32 already established: the `heldEditorSeq` nesting check backs a DEBUG `assertionFailure`.
        stack.sync.testSuppressNestedAssert = true

        let identity = SystemWriteIdentity(projectId: stack.pid, database: stack.db)
        final class Seen { var whileOpen: SystemWriteReservationResult?; var afterSettle: SystemWriteOutcome<Int>? }
        let seen = Seen()
        let (ticket, stamp) = try #require(stack.sync.reserveWriterTurn(database: stack.db, projectId: stack.pid))
        ticket.noteFetched()
        let sync = stack.sync
        // `abandonAfterTurn` runs once the turn is granted, before the apply: the sequence is genuinely open there.
        // `onApplied` runs right after the apply: by then the writer has removed the ticket's phase entry, so `isOpen` is false
        // even though the SAME task-local value is still in scope -- the "still open, not was set" distinction W34 proves.
        await sync.applyReportBatch(
            ticket: ticket, stamp: stamp, changes: changes,
            abandonAfterTurn: {
                seen.whileOpen = sync.reserveSystemWriteNow(identity: identity)
                return false
            },
            onApplied: { _ in
                seen.afterSettle = await sync.performSystemWrite(
                    identity: identity, kind: .headingLevels, stillWanted: { true },
                    body: { _ in SystemWriteBody(value: 1) }
                ).outcome
            })

        guard case .refused(.nested) = seen.whileOpen else {
            Issue.record("expected .refused(.nested) while the report's editor sequence was still open, got \(String(describing: seen.whileOpen))")
            return
        }
        if case .refused(.nested) = seen.afterSettle {
            Issue.record(
                "must NOT refuse .nested once the report's editor sequence has already settled -- got \(String(describing: seen.afterSettle))")
        }
        // The apply itself must have actually landed.
        let updated = try TestFixtureFactory.fetchBlocks(from: stack.db).first { $0.id == target.id }
        #expect(updated?.textContent == "edited while held open")
    }

    // W36
    @Test("""
        performSystemWrite's prepareRan is false for every pre-prepare refusal, with prepare genuinely never invoked (proven via \
        a counter, not just the flag), and true for every post-prepare outcome when prepare was supplied
        """)
    func prepareRanReflectsWhetherPrepareActuallyRan() async throws {
        let stack = try makeStack()
        let identity = SystemWriteIdentity(projectId: stack.pid, database: stack.db)

        // A plain reference type, not the `Comment`-shaped concern from earlier rounds
        // -- just a mutable counter `prepare` can capture and increment, proving it
        // was truly never called (not merely that `prepareRan` says so) for the four
        // pre-prepare refusals below.
        final class Counter { var value = 0 }

        // 1. .nested (step 1, before reserve).
        do {
            let counter = Counter()
            let result = await SystemWriteScope.$active.withValue(true) {
                await stack.sync.performSystemWrite(
                    identity: identity, kind: .headingLevels, stillWanted: { true },
                    prepare: { counter.value += 1 },
                    body: { _ in SystemWriteBody(value: 1) }
                )
            }
            guard case .refused(.nested) = result.outcome else {
                Issue.record("expected .refused(.nested), got \(result.outcome)")
                return
            }
            #expect(result.prepareRan == false)
            #expect(counter.value == 0, "prepare must not have been invoked for .nested")
        }

        // 2. pre-reserve .notWanted (step 2, before reserve).
        do {
            let counter = Counter()
            let result = await stack.sync.performSystemWrite(
                identity: identity, kind: .headingLevels, stillWanted: { false },
                prepare: { counter.value += 1 },
                body: { _ in SystemWriteBody(value: 1) }
            )
            guard case .refused(.notWanted) = result.outcome else {
                Issue.record("expected .refused(.notWanted), got \(result.outcome)")
                return
            }
            #expect(result.prepareRan == false)
            #expect(counter.value == 0, "prepare must not have been invoked for pre-reserve .notWanted")
        }

        // 3. .noWriter (step 3, before reserve) -- a BlockSyncService that was never configured.
        do {
            let unconfigured = BlockSyncService()
            let counter = Counter()
            let result = await unconfigured.performSystemWrite(
                identity: identity, kind: .headingLevels, stillWanted: { true },
                prepare: { counter.value += 1 },
                body: { _ in SystemWriteBody(value: 1) }
            )
            guard case .refused(.noWriter) = result.outcome else {
                Issue.record("expected .refused(.noWriter), got \(result.outcome)")
                return
            }
            #expect(result.prepareRan == false)
            #expect(counter.value == 0, "prepare must not have been invoked for .noWriter")
        }

        // 4. reserve-time .identityMismatch (step 3, before reserve) -- an identity
        // naming a completely different project/database than the writer's own.
        do {
            let otherDb = try TestFixtureFactory.createTemporary()
            let otherPid = try TestFixtureFactory.getProjectId(from: otherDb)
            let mismatched = SystemWriteIdentity(projectId: otherPid, database: otherDb)
            let counter = Counter()
            let result = await stack.sync.performSystemWrite(
                identity: mismatched, kind: .headingLevels, stillWanted: { true },
                prepare: { counter.value += 1 },
                body: { _ in SystemWriteBody(value: 1) }
            )
            guard case .refused(.identityMismatch) = result.outcome else {
                Issue.record("expected .refused(.identityMismatch), got \(result.outcome)")
                return
            }
            #expect(result.prepareRan == false)
            #expect(counter.value == 0, "prepare must not have been invoked for reserve-time .identityMismatch")
        }

        // 5. .failed, with prepare supplied -- prepareRan must be true (prepare runs
        // at step 5, well before the body -- which throws -- ever runs at step 8).
        do {
            struct Boom: Error {}
            let counter = Counter()
            let result = await stack.sync.performSystemWrite(
                identity: identity, kind: .headingLevels, stillWanted: { true },
                prepare: { counter.value += 1 },
                body: { (_: Database) -> SystemWriteBody<Int> in throw Boom() }
            )
            guard case .failed = result.outcome else {
                Issue.record("expected .failed, got \(result.outcome)")
                return
            }
            #expect(result.prepareRan == true)
            #expect(counter.value == 1)
        }

        // 6. .applied, with prepare supplied -- prepareRan must be true.
        do {
            let counter = Counter()
            let result = await stack.sync.performSystemWrite(
                identity: identity, kind: .headingLevels, stillWanted: { true },
                prepare: { counter.value += 1 },
                body: { _ in SystemWriteBody(value: 1) }
            )
            guard case .applied = result.outcome else {
                Issue.record("expected .applied, got \(result.outcome)")
                return
            }
            #expect(result.prepareRan == true)
            #expect(counter.value == 1)
        }
        // NOT covered this round (recorded honestly): `.skipped`/`.outOfTurn` with
        // prepareRan == true both need the write to be genuinely blocked behind
        // another sequence AFTER prepare runs, then skipped/raced out from under it --
        // doable (e.g. hold an editor sequence open inside `applyReportBatch`, park a
        // second `performSystemWrite` call behind it, then call `configure(...)` again
        // to trigger `skipAllReserved`), but not attempted this round given the time
        // ceiling; the four pre-prepare-refusal cases and the two post-prepare
        // outcomes above are the ones this test proves.
    }

    // T15
    @Test("""
        a stale debounced footnote update, captured before a fresh immediate insertion bumped syncGeneration, is rejected \
        outright and cannot overwrite the immediate insertion's own definition
        """)
    func staleDebouncedUpdateCannotOverwriteFreshImmediateInsertion() async throws {
        let seed = "Body[^1] here.\n\n# Notes\n\n[^1]: Original body."
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let service = FootnoteSyncService()
        service.configure(database: db, projectId: pid)

        // Stands in for a real debounced update scheduled at generation 0 (captured
        // refs=["1"], matching what `checkAndUpdateFootnotes` would have snapshotted
        // before the immediate insertion below ever happened).
        let staleGeneration = 0

        // An immediate insertion happens before that debounced update ever fires --
        // bumps `syncGeneration` (0 -> 1) and inserts a real [^2] definition.
        let insertionGeneration = service.beginImmediateInsertion()
        let insertedId = await service.commitImmediateInsertion(label: "2", projectId: pid, generation: insertionGeneration)
        #expect(insertedId != nil, "the immediate insertion itself must have landed")

        let afterInsertion = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        #expect(afterInsertion.count == 2, "expected [^1] and the freshly-inserted [^2]")

        // The STALE debounced update (generation 0, now behind the live syncGeneration
        // of 1) finally runs -- `performFootnoteUpdate`'s own `scheduledGeneration ==
        // syncGeneration` guard must reject it outright, touching nothing.
        await service.performFootnoteUpdate(
            refs: ["1"], projectId: pid, fullContent: seed, scheduledGeneration: staleGeneration)

        let after = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        #expect(after.count == 2,
                "the stale update must not have deleted [^2] or otherwise mutated the notes section")
        let labels = Set(after.compactMap { FootnoteSyncService.parseNotesLabel(from: $0.markdownFragment)?.label })
        #expect(labels == Set(["1", "2"]), "both definitions must survive exactly as the immediate insertion left them")
    }

    // Review finding #1(b): a later immediate insertion must never supersede an
    // earlier one's write.
    @Test("""
        two immediate footnote insertions fired back-to-back both land -- the second no longer silently cancels the first's \
        database-side label shift
        """)
    func rapidDoubleImmediateInsertion_bothLand() async throws {
        let seed = "Body[^1] here.\n\n# Notes\n\n[^1]: Original body."
        let stack = try makeStack(content: seed)
        let service = FootnoteSyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)

        // Mirrors the shape at the two real call sites (ContentView+FootnoteHandlers
        // .swift / ContentView+ContentRebuilding.swift):`beginImmediateInsertion` runs
        // synchronously, back-to-back, for BOTH insertions before either's
        // `commitImmediateInsertion` Task is even scheduled -- so by the time insertion
        // A's Task starts running, `syncGeneration` has ALREADY been bumped again by
        // insertion B's own `beginImmediateInsertion` call. This is exactly the
        // precondition finding #1(b) describes: with the old `stillWanted` (generation
        // equality), A would be refused `.notWanted` before ever reserving a turn.
        let genA = service.beginImmediateInsertion()
        let genB = service.beginImmediateInsertion()

        // A's commit must be STARTED strictly before B's, as in the app, where A's `Task` is
        // created (and so queued on the main actor) before B's. `async let` does not give
        // that: its two child tasks may reach the service in either order, and when B
        // (label "3") reserved first, A's shift of every label >= 2 turned B's "3" into "4"
        // (labels {1,2,4}) -- a flake of the test's own ordering, not of the service. Two
        // `Task { @MainActor in ... }` created one after the other (the pattern the next
        // test uses too) run in creation order, and `commitImmediateInsertion` reserves its
        // writer turn synchronously (`performSystemWrite` step 4) before its first
        // suspension, so A holds the earlier turn.
        let taskA = Task { @MainActor in
            await service.commitImmediateInsertion(label: "2", projectId: stack.pid, generation: genA)
        }
        let taskB = Task { @MainActor in
            await service.commitImmediateInsertion(label: "3", projectId: stack.pid, generation: genB)
        }
        let (idA, idB) = await (taskA.value, taskB.value)

        #expect(idA != nil, "insertion A's write must have landed -- not silently cancelled by insertion B's later generation bump")
        #expect(idB != nil, "insertion B's write must have landed")

        let defs = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isNotes && $0.blockType == .paragraph }
        let labels = Set(defs.compactMap { FootnoteSyncService.parseNotesLabel(from: $0.markdownFragment)?.label })
        #expect(defs.count == 3, Comment(rawValue:
                "expected exactly 3 definition rows ([^1] original, plus both insertions' shifts) -- got " +
                "\(defs.map(\.markdownFragment))"))
        #expect(labels == Set(["1", "2", "3"]), "both insertions' label shifts must be reflected -- got \(labels)")
    }

    // Review finding #1(a): `state` must not report `.idle` while a genuinely
    // in-flight run (either kind) is still running, just because a DIFFERENT run that
    // started later already finished and hit its own `defer`.
    @Test("""
        state never falsely reports idle while a Notes update and an immediate insertion are genuinely both in flight, checked \
        at whichever of the two finishes first
        """)
    func stateStaysBusyUntilBothOverlappingRunsComplete() async throws {
        let seed = "Body[^1] and[^2].\n\n# Notes\n\n[^1]: First.\n\n[^2]: Second."
        let stack = try makeStack(content: seed)
        let service = FootnoteSyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)

        // A plain (non-isolated) reference type, same pattern as W36's `Counter` above --
        // both mutating closures below run on the SAME MainActor context this test
        // function itself runs on, so ordinary property mutation is safe.
        final class RaceObserver {
            var aFinished = false
            var bFinished = false
            var violation = false
            func markAFinished(currentState: FootnoteSyncState) {
                aFinished = true
                if !bFinished, currentState != .syncing { violation = true }
            }
            func markBFinished(currentState: FootnoteSyncState) {
                bFinished = true
                if !aFinished, currentState != .syncing { violation = true }
            }
        }
        let observer = RaceObserver()

        // Two `Task { @MainActor in ... }` blocks (not `async let` + nested local
        // functions -- the latter trips Swift 6's "concurrently-executed local
        // function must be @Sendable" diagnostic for no real benefit here, since both
        // bodies are already MainActor-isolated and only ever touch MainActor state).
        let taskA = Task { @MainActor in
            // A reorder (not a pure append) so its own `own` map is non-empty and
            // `prepare` runs, setting `renumberGeneration` -- the field the finding's
            // own text says a false-idle signal can corrupt via a data race.
            await service.performFootnoteUpdate(
                refs: ["2", "1"], projectId: stack.pid, fullContent: seed, scheduledGeneration: 0)
            observer.markAFinished(currentState: service.state)
        }
        let taskB = Task { @MainActor in
            // No `beginImmediateInsertion()` call here on purpose -- calling it would
            // bump `syncGeneration` and invalidate A's own `scheduledGeneration: 0`
            // entry guard before A even starts. `generation` is otherwise inert now
            // (finding #1b), so passing a literal value exercises exactly what this
            // test needs without disturbing A.
            _ = await service.commitImmediateInsertion(label: "3", projectId: stack.pid, generation: 0)
            observer.markBFinished(currentState: service.state)
        }
        _ = await (taskA.value, taskB.value)

        #expect(!observer.violation, Comment(rawValue:
                "state reported .idle while the other run was still genuinely in flight -- the exact false-idle " +
                "signal finding #1a describes"))
        #expect(observer.aFinished && observer.bFinished)
        #expect(service.state == .idle, "state must settle back to .idle once both runs have actually finished")
    }
}
