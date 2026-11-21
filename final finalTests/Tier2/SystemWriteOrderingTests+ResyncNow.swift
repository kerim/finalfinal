//
//  SystemWriteOrderingTests+ResyncNow.swift
//  final finalTests
//
//  The `resyncNow` half of SystemWriteOrderingTests (Phase 2, t-94369a83, §6): on both sync services `resyncNow` must not drop
//  a pending debounced update, nor clobber a write that is still in flight, when it cannot reach `.idle` within its own wait,
//  and the bibliography's `resyncNow` must respect the manually-edited-bibliography guard.
//
//  An extension of the same suite as SystemWriteOrderingTests.swift: it inherits that suite's `.serialized` trait, its
//  one-minute time limit and its MainActor isolation. It is a separate file only because of SwiftLint's file_length /
//  type_body_length caps (t-86353f71).
//

import Foundation
import GRDB
import Testing
@testable import final_final

/// MainActor-isolated one-shot gate -- `wait()` parks until `release()` is called (or
/// returns immediately if already released). Inverse of `StartSignal`
/// (it went with the deleted BlockSyncPollWatchdogTests.swift): used to hold a production run deterministically
/// "in flight" via a test hook, instead of a wall-clock sleep or a blocked database
/// writer lock (see `resyncNow_doesNotClobberStateWhenStillInFlight`'s own doc comment
/// for why the latter was flaky).
@MainActor
private final class ReleaseSignal {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        guard !released else { return }
        released = true
        continuation?.resume()
        continuation = nil
    }
}

extension SystemWriteOrderingTests {

    // Review finding #5: resyncNow used to unconditionally clear debounceTask/
    // pendingUpdate/syncGeneration after its 2s wait even when state was STILL
    // `.syncing`, discarding a pending debounced update and superseding the
    // still-in-flight run's own write.
    @Test("""
        resyncNow does not drop a pending debounced update, and does not clobber an in-flight write, when it cannot reach .idle \
        within its own 2s wait
        """)
    func resyncNow_doesNotClobberStateWhenStillInFlight() async throws {
        let itemJSON = """
        {"id":"resyncbibkey2026","type":"book","title":"Resync Test A","author":[{"family":"Doe","given":"Jane"}],"issued":{"date-parts":[[2020]]}}
        """
        let item2JSON = """
        {"id":"resyncbibkeyB2026","type":"book","title":"Resync Test B","author":[{"family":"Smith","given":"Sam"}],"issued":{"date-parts":[[2021]]}}
        """
        let item = try JSONDecoder().decode(CSLItem.self, from: Data(itemJSON.utf8))
        let item2 = try JSONDecoder().decode(CSLItem.self, from: Data(item2JSON.utf8))
        ZoteroService.shared.isConnected = true
        ZoteroService.shared.loadItem(item)
        ZoteroService.shared.loadItem(item2)
        defer {
            ZoteroService.shared.isConnected = false
            ZoteroService.shared.clearCache()
        }

        let stack = try makeStack(content: "Citing [@resyncbibkey2026] here.")
        let service = BibliographySyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)

        // A genuinely pending debounced update, scheduled while idle -- must survive.
        service.checkAndUpdateBibliography(currentCitekeys: ["resyncbibkey2026"], projectId: stack.pid)
        #expect(service.testHasPendingUpdate)

        // Hold the in-flight run deterministically suspended via the production-side
        // test hook --
        // NOT a real wall-clock sleep or a blocked database writer lock. An earlier
        // version of this test held the writer lock busy via `Thread.sleep` inside a
        // `Task`, which starved Swift concurrency's cooperative thread pool badly
        // enough that the EARLIER debounce Task above (a real 1s timer) sometimes
        // still got a chance to fire and clear `pendingUpdate` before
        // `regenerateBibliography`'s own cancellation took effect -- a genuine flake,
        // not a fix bug. The hook removes that race entirely.
        let releaseSignal = ReleaseSignal()
        service.testInFlightHook = { await releaseSignal.wait() }

        // The in-flight run: `regenerateBibliography` cancels the debounce but --
        // unlike `checkAndUpdateBibliography` -- never touches `pendingUpdate`,
        // exactly the real path that leaves a genuinely pending update sitting
        // alongside an in-flight run.
        let inFlightTask = Task { @MainActor in
            await service.regenerateBibliography(projectId: stack.pid, citekeys: ["resyncbibkeyB2026"])
        }
        for _ in 0..<200 {
            if service.state == .syncing { break }
            await Task.yield()
        }
        #expect(service.state == .syncing, "the in-flight run must have started before resyncNow is called")
        #expect(service.testHasPendingUpdate, Comment(rawValue:
                "the earlier pending update must still be sitting here, untouched by regenerateBibliography"))

        // resyncNow's own 2s wait times out with state still `.syncing` (the in-flight
        // run stays held until we release it below) -- it must not drop the pending
        // update or bump the generation out from under the in-flight run.
        await service.resyncNow(citekeys: ["resyncbibkeyC2026"], projectId: stack.pid)

        #expect(service.testHasPendingUpdate,
                "resyncNow must not have cleared the pending debounced update just because it could not itself run")

        releaseSignal.release()
        await inFlightTask.value

        let afterInFlight = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
        #expect(afterInFlight.contains { $0.markdownFragment.contains("Smith") },
                "the in-flight run's own write must still have landed -- resyncNow must not have superseded it")

        // Traced (per the coordinator's ask, not guessed): the pending update captured
        // in step 1 (generation 1) is, by the time we get here, LEGITIMATELY stale --
        // `regenerateBibliography` bumped `syncGeneration` to 2 of its own accord (its
        // own doc comment: "supersede any debounced rebuild scheduled before now"),
        // which is correct, INTENDED behavior completely independent of `resyncNow`.
        // `flushPendingSync` below still calls `performBibliographyUpdate` with the
        // pending update's ORIGINAL captured generation (1); `performBibliographyUpdate`'s
        // own entry guard (`scheduledGeneration == syncGeneration`) then correctly
        // refuses it as superseded -- the EXACT SAME staleness rejection
        // `BibliographySyncTests.staleGenerationRejectedCurrentGenerationWrites`
        // already covers for the ordinary (non-resyncNow) debounce path. This is not a
        // resyncNow bug: `resyncNow`'s own contract (verified above, and by
        // `testHasPendingUpdate` staying true through its early return) is that it must
        // not ITSELF clear `pendingUpdate` or bump `syncGeneration` when it can't run --
        // it says nothing about guaranteeing an already-superseded update still applies
        // later, and it must not: reapplying it here WOULD be the real bug (clobbering
        // the in-flight run's newer, correct "Smith" content with stale "Doe" content).
        await service.flushPendingSync()
        let afterFlush = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
        #expect(afterFlush.contains { $0.markdownFragment.contains("Smith") }, Comment(rawValue:
                "the in-flight run's newer content must survive the flush attempt -- the stale pending update " +
                "must not have overwritten it"))
        #expect(!afterFlush.contains { $0.markdownFragment.contains("Doe") }, Comment(rawValue:
                "the pending update captured BEFORE regenerateBibliography's own (unrelated, correct) generation " +
                "bump is now legitimately superseded -- it must be rejected as stale, not silently reapplied " +
                "over newer content"))
    }

    // Review finding #8: resyncNow bypassed the "don't overwrite a manually-edited
    // bibliography" guard that checkAndUpdateBibliography has.
    @Test("resyncNow respects the manually-edited-bibliography guard, same as checkAndUpdateBibliography")
    func resyncNow_respectsManualEditGuard() async throws {
        let itemJSON = """
        {"id":"resyncguardkey2026","type":"book","title":"Guard Test","author":[{"family":"Doe","given":"Jane"}],"issued":{"date-parts":[[2020]]}}
        """
        let item = try JSONDecoder().decode(CSLItem.self, from: Data(itemJSON.utf8))
        ZoteroService.shared.isConnected = true
        ZoteroService.shared.loadItem(item)
        defer {
            ZoteroService.shared.isConnected = false
            ZoteroService.shared.clearCache()
        }

        let stack = try makeStack(content: "Citing [@resyncguardkey2026] here.")
        let service = BibliographySyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)
        service.markAsManuallyEdited()

        await service.resyncNow(citekeys: ["resyncguardkey2026"], projectId: stack.pid)

        let bibBlocks = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
        #expect(bibBlocks.isEmpty, "resyncNow must not overwrite a manually-edited bibliography")
    }

    // "Also required" item, review round 3: `BibliographySyncService.resyncNow` got
    // `resyncNow_doesNotClobberStateWhenStillInFlight` above, proving it doesn't drop a
    // pending debounced update or clobber an in-flight write when it can't itself reach
    // `.idle` within its own 2s wait. `FootnoteSyncService.resyncNow`'s fix (mirrors the
    // same `if state == .syncing { wait up to 2s }` / `guard state == .idle else { ...
    // return }` shape) was identically shaped but had no equivalent test at all --
    // `FootnoteSyncService.testInFlightHook` (mirroring
    // `BibliographySyncService.testInFlightHook`) added specifically to let this test
    // hold a run deterministically in flight.
    @Test("""
        FootnoteSyncService.resyncNow does not drop a pending debounced update, and does not clobber an in-flight write, when it \
        cannot reach .idle within its own 2s wait
        """)
    func footnoteResyncNow_doesNotClobberStateWhenStillInFlight() async throws {
        let seed = """
        Body[^1].

        # Notes

        [^1]: First real text.
        """
        let db = try TestFixtureFactory.createTemporary(content: seed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)

        let service = FootnoteSyncService()
        service.configure(database: db, projectId: projectId)

        // A genuinely pending debounced update, scheduled while idle -- must survive.
        // Adds ref "2" (distinct from the in-flight run below, which REMOVES all refs)
        // so the two effects are unambiguous to tell apart afterward.
        let pendingContent = "Body[^1] and[^2].\n\n# Notes\n\n[^1]: First real text."
        service.checkAndUpdateFootnotes(footnoteRefs: ["1", "2"], projectId: projectId, fullContent: pendingContent)
        #expect(service.testHasPendingUpdate)

        // Hold the in-flight run deterministically suspended via the production-side
        // test hook -- same precedent as `resyncNow_doesNotClobberStateWhenStillInFlight`
        // above. The in-flight run removes ALL footnotes (refs: []) -- a distinct,
        // easily-checkable effect ("Notes section is gone entirely") from the pending
        // update's own effect ("def 2 was added").
        let releaseSignal = ReleaseSignal()
        service.testInFlightHook = { await releaseSignal.wait() }

        let inFlightTask = Task { @MainActor in
            await service.performFootnoteUpdate(
                refs: [], projectId: projectId, fullContent: "Body with no refs at all.", scheduledGeneration: 0)
        }
        for _ in 0..<200 {
            if service.state == .syncing { break }
            await Task.yield()
        }
        #expect(service.state == .syncing, "the in-flight run must have started before resyncNow is called")
        #expect(service.testHasPendingUpdate, Comment(rawValue:
                "the earlier pending update must still be sitting here, untouched by the in-flight run"))

        // resyncNow's own 2s wait times out with state still `.syncing` (the in-flight
        // run stays held until we release it below) -- it must not drop the pending
        // update or bump the generation out from under the in-flight run.
        await service.resyncNow(footnoteRefs: ["1", "3"], projectId: projectId, fullContent: "Body[^1] and[^3].")

        #expect(service.testHasPendingUpdate,
                "resyncNow must not have cleared the pending debounced update just because it could not itself run")

        releaseSignal.release()
        await inFlightTask.value

        let afterInFlight = try TestFixtureFactory.fetchBlocks(from: db)
            .filter { $0.isNotes && $0.blockType == .paragraph }
        #expect(afterInFlight.isEmpty, Comment(rawValue:
                "the in-flight run's own removal must still have landed -- resyncNow must not have superseded it, " +
                "and must not have run its own (different) refs instead"))
    }
}
