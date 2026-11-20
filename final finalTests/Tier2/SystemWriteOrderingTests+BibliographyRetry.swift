//
//  SystemWriteOrderingTests+BibliographyRetry.swift
//  final finalTests
//
//  The bibliography half of SystemWriteOrderingTests (Phase 2, t-94369a83, §6): a failed `BibliographySyncService` write
//  must schedule a retry that really runs (also when the citekey set is unchanged), `reset()` on a project switch must
//  cancel a pending retry, and an unresolvable citekey set must still commit `lastKnownCitekeys` on the unchanged-content
//  path.
//
//  An extension of the same suite as SystemWriteOrderingTests.swift: it inherits that suite's `.serialized` trait, its
//  one-minute time limit and its MainActor isolation. It is a separate file only because of SwiftLint's file_length /
//  type_body_length caps (t-86353f71).
//

import Foundation
import GRDB
import Testing
@testable import final_final

extension SystemWriteOrderingTests {

    // Review finding #4: a failed bibliography write's retry never actually fired.
    @Test("a failed bibliography write schedules a retry that ACTUALLY runs, not just a counter climbing while zero retries ever fire")
    func bibliographyRetry_actuallyRuns() async throws {
        let itemJSON = """
        {"id":"retrytestkey2026","type":"book","title":"Retry Test Title","author":[{"family":"Doe","given":"Jane"}],"issued":{"date-parts":[[2020]]}}
        """
        let item = try JSONDecoder().decode(CSLItem.self, from: Data(itemJSON.utf8))
        ZoteroService.shared.isConnected = true
        ZoteroService.shared.loadItem(item)
        defer {
            ZoteroService.shared.isConnected = false
            ZoteroService.shared.clearCache()
        }

        let stack = try makeStack(content: "Citing [@retrytestkey2026] here.")
        let service = BibliographySyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)

        try setQueryOnly(stack.db, true)
        await service.performBibliographyUpdate(
            citekeys: ["retrytestkey2026"], projectId: stack.pid, scheduledGeneration: 0)

        let afterFailure = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
        #expect(afterFailure.isEmpty, "the failed write must not have created a bibliography block")

        // Review round 3 (F4): the retry no longer goes through the debounced
        // `checkAndUpdateBibliography` path at all -- it now calls
        // `performBibliographyUpdate` DIRECTLY (see that fix's own doc comment on
        // `scheduleBibliographyRetryOrGiveUp`), specifically so it can force a re-run
        // regardless of whether the citekey set changed. One consequence: there is no
        // longer an observable "scheduled but not yet fired" `pendingUpdate` state to
        // poll for -- `pendingUpdate` is explicitly cleared (never set) on this path,
        // and the retry's own `Task`, once created, runs at its very next opportunity
        // with NO debounce delay at all. Polling `testHasPendingUpdate` here (this
        // test's original assertion) checks a mechanism of the OLD, since-removed
        // retry implementation, not the actual, meaningful outcome -- and doing so
        // used to also starve the test of any chance to flip `query_only` off before
        // all `maxBibliographyRetries` attempts fired back-to-back and gave up while
        // still failing. Fixed by flipping `query_only` off SYNCHRONOUSLY, with no
        // suspension point in between -- guaranteed (MainActor, no `await` yet) to
        // happen before the already-scheduled retry `Task` gets its turn -- then
        // polling for the real outcome the retry is meant to produce.
        try setQueryOnly(stack.db, false)

        var succeeded = false
        for _ in 0..<200 {
            let blocks = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
            if blocks.contains(where: { $0.markdownFragment.contains("Doe") }) {
                succeeded = true
                break
            }
            await Task.yield()
        }
        #expect(succeeded, Comment(rawValue:
                "the retry must have ACTUALLY run and written the bibliography -- the old bug's symptom was " +
                "that the retry never fired at all"))
    }

    // Review round 3, F4: the retry used to re-enter through
    // `checkAndUpdateBibliography`, whose own `currentSet != lastKnownCitekeys` guard
    // exists to decide whether a NEW check is warranted at all -- not whether a FAILED
    // write should be retried. A failed write never commits `lastKnownCitekeys`, so
    // that guard silently blocked the retry whenever the failed citekey set was
    // UNCHANGED from what was already committed: a manual `regenerateBibliography`
    // re-trigger (e.g. after Zotero metadata changed with no OTHER citation edit) or a
    // `resyncNow`-triggered retry restoring the same citekey set.
    @Test("F4: a failed write is retried even when the citekey set is UNCHANGED (e.g. Zotero metadata changed with no citation edit)")
    func bibliographyRetry_runsEvenWhenCitekeySetUnchanged() async throws {
        let originalJSON = """
        {"id":"f4retrykey2026","type":"book","title":"F4 Original Title","author":[{"family":"Doe","given":"Jane"}],"issued":{"date-parts":[[2020]]}}
        """
        let updatedJSON = """
        {"id":"f4retrykey2026","type":"book","title":"F4 Updated Title","author":[{"family":"Doe","given":"Jane"}],"issued":{"date-parts":[[2020]]}}
        """
        let originalItem = try JSONDecoder().decode(CSLItem.self, from: Data(originalJSON.utf8))
        let updatedItem = try JSONDecoder().decode(CSLItem.self, from: Data(updatedJSON.utf8))
        ZoteroService.shared.isConnected = true
        ZoteroService.shared.loadItem(originalItem)
        defer {
            ZoteroService.shared.isConnected = false
            ZoteroService.shared.clearCache()
        }

        let stack = try makeStack(content: "Citing [@f4retrykey2026] here.")
        let service = BibliographySyncService()
        service.configure(database: stack.db, projectId: stack.pid)
        service.systemWriter = SystemWriter(blockSync: stack.sync)

        // Establish `lastKnownCitekeys == {"f4retrykey2026"}` via a successful first
        // write -- the exact precondition that made the pre-fix guard block the retry.
        await service.performBibliographyUpdate(
            citekeys: ["f4retrykey2026"], projectId: stack.pid, scheduledGeneration: 0)
        let afterFirst = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
        #expect(afterFirst.contains { $0.markdownFragment.contains("F4 Original Title") })

        // Metadata changes for the SAME citekey (no citekey SET change at all), then
        // the write fails.
        ZoteroService.shared.loadItem(updatedItem)
        try setQueryOnly(stack.db, true)
        await service.performBibliographyUpdate(
            citekeys: ["f4retrykey2026"], projectId: stack.pid, scheduledGeneration: 0)

        let afterFailure = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
        #expect(afterFailure.contains { $0.markdownFragment.contains("F4 Original Title") },
            "the failed write must not have changed the committed bibliography yet")

        try setQueryOnly(stack.db, false)

        // Poll for the retry to have actually run and picked up the changed metadata --
        // under the pre-fix bug this citekey set is UNCHANGED, so routing the retry
        // through `checkAndUpdateBibliography` would silently no-op forever.
        var updated = false
        for _ in 0..<200 {
            let blocks = try TestFixtureFactory.fetchBlocks(from: stack.db).filter { $0.isBibliography }
            if blocks.contains(where: { $0.markdownFragment.contains("F4 Updated Title") }) {
                updated = true
                break
            }
            await Task.yield()
        }
        #expect(updated, Comment(rawValue:
                "the retry must have actually run even though the citekey set never changed -- only the " +
                "rendered content did"))
    }

    // Review round 3, F5: the retry's deferred `Task` wasn't cancelled by `reset()`
    // (called on project switch). A switch landing inside its deferral window let a
    // stale retry fire against the NEW project's just-reset state, see a citekey
    // mismatch there, and overwrite the new project's own legitimate pending update
    // with the OLD project's stale data.
    @Test("F5: reset() (project switch) cancels a still-pending bibliography retry so it can never fire against the new project's state")
    func bibliographyRetryTask_cancelledByReset_doesNotClobberNewProject() async throws {
        let itemAJSON = """
        {"id":"f5retrykeya2026","type":"book","title":"F5 Old Project Title",\
        "author":[{"family":"Doe","given":"Jane"}],"issued":{"date-parts":[[2020]]}}
        """
        let itemBJSON = """
        {"id":"f5retrykeyb2026","type":"book","title":"F5 New Project Title",\
        "author":[{"family":"Smith","given":"Sam"}],"issued":{"date-parts":[[2021]]}}
        """
        let itemA = try JSONDecoder().decode(CSLItem.self, from: Data(itemAJSON.utf8))
        let itemB = try JSONDecoder().decode(CSLItem.self, from: Data(itemBJSON.utf8))
        ZoteroService.shared.isConnected = true
        ZoteroService.shared.loadItem(itemA)
        ZoteroService.shared.loadItem(itemB)
        defer {
            ZoteroService.shared.isConnected = false
            ZoteroService.shared.clearCache()
        }

        let stackA = try makeStack(content: "Citing [@f5retrykeya2026] here.")
        let stackB = try makeStack(content: "Citing [@f5retrykeyb2026] here.")

        let service = BibliographySyncService()
        service.configure(database: stackA.db, projectId: stackA.pid)
        service.systemWriter = SystemWriter(blockSync: stackA.sync)

        try setQueryOnly(stackA.db, true)
        await service.performBibliographyUpdate(
            citekeys: ["f5retrykeya2026"], projectId: stackA.pid, scheduledGeneration: 0)
        try setQueryOnly(stackA.db, false)

        // Project switch, deliberately landing inside the retry's own deferral window:
        // `reset()` runs synchronously, immediately after the retry was scheduled
        // (inside `performBibliographyUpdate`, still on MainActor) and before that
        // retry `Task` has had any chance at all to run its own body -- `syncGeneration`
        // is still untouched here (the retry's own `syncGeneration += 1` sits behind
        // the very guard `reset()`'s cancel is meant to trip).
        service.reset()
        service.configure(database: stackB.db, projectId: stackB.pid)
        service.systemWriter = SystemWriter(blockSync: stackB.sync)

        // The new project's own, unrelated pending update -- this must land untouched.
        await service.performBibliographyUpdate(
            citekeys: ["f5retrykeyb2026"], projectId: stackB.pid, scheduledGeneration: 0)

        // Give the (cancelled) retry `Task` every opportunity to run its course.
        for _ in 0..<50 { await Task.yield() }

        let projectBBib = try TestFixtureFactory.fetchBlocks(from: stackB.db).filter { $0.isBibliography }
        #expect(projectBBib.contains { $0.markdownFragment.contains("F5 New Project Title") },
            "the new project's own pending update must have landed")
        #expect(!projectBBib.contains { $0.markdownFragment.contains("F5 Old Project Title") }, Comment(rawValue:
                "the cancelled retry from the OLD project must never have written anything into the new " +
                "project's database"))

        let projectABib = try TestFixtureFactory.fetchBlocks(from: stackA.db).filter { $0.isBibliography }
        #expect(projectABib.isEmpty, Comment(rawValue:
                "the old project's own failed write must never have been retried after its project switched away"))
    }

    // Review finding #10: `lastKnownCitekeys` was never committed on the
    // unchanged-rendered-content early return, so an unresolvable citekey caused every
    // later check to see a "changed" set and reschedule a full run (including a Zotero
    // fetch and a Source-Mode wholesale flush) forever.
    // The Zotero fetch these keys trigger is stubbed (`MockBBTURLProtocol`, under the shared network lock): a real Zotero on this
    // Mac, or a connection failure to it (which drops `isConnected` and ends the second run early), must never decide the outcome.
    @Test("""
        an unresolvable citekey set still commits lastKnownCitekeys on the unchanged-content path, so a later check doesn't see \
        a false 'changed' set forever
        """)
    func unresolvableCitekeys_commitOnUnchangedContentPath() async throws {
        try await ZoteroNetworkTestLock.shared.run {
            // The shared service's state as it was before this test (read before the assignment below), put back afterwards.
            let previousIsConnected = ZoteroService.shared.isConnected
            let previousConnectionError = ZoteroService.shared.connectionError
            let previousLibraries = ZoteroService.shared.cachedLibraries
            ZoteroService.shared.isConnected = true
            defer {
                ZoteroService.shared.clearCache()
                ZoteroService.shared.isConnected = previousIsConnected
                ZoteroService.shared.connectionError = previousConnectionError
                ZoteroService.shared.cachedLibraries = previousLibraries
            }
            // BBT's answer for both keys: not found (error code 0) in the personal library and, with no group libraries, in
            // every other. The fetch ends with no items and never reaches a real Zotero. Unregistered before the lock is released.
            MockBBTURLProtocol.reset()
            let notFoundJSON = #"{"jsonrpc":"2.0","result":{"errors":{"unresolvableA2026":0,"unresolvableB2026":0},"items":{}},"id":1}"#
            MockBBTURLProtocol.responses["item.pandoc_filter"] = (200, Data(notFoundJSON.utf8))
            MockBBTURLProtocol.responses["user.groups"] = (200, Data(#"{"jsonrpc":"2.0","result":[],"id":0}"#.utf8))
            URLProtocol.registerClass(MockBBTURLProtocol.self)
            defer { URLProtocol.unregisterClass(MockBBTURLProtocol.self) }

            // Deliberately never load items for these keys -- both are permanently
            // unresolvable, so `generateBibliographyMarkdown` renders "" for either set.
            let stack = try makeStack(content: "Citing [@unresolvableA2026] here.")
            let service = BibliographySyncService()
            service.configure(database: stack.db, projectId: stack.pid)
            service.systemWriter = SystemWriter(blockSync: stack.sync)

            await service.performBibliographyUpdate(
                citekeys: ["unresolvableA2026"], projectId: stack.pid, scheduledGeneration: 0)
            #expect(ZoteroService.shared.isConnected, Comment(rawValue:
                    "precondition: the stubbed Zotero call must leave the service connected; " +
                    "if not, the stub was not reached or the connection dropped"))

            // A DIFFERENT unresolvable citekey set. Content renders identically ("" either
            // way), so this must take the unchanged-content early return -- and still
            // commit `lastKnownCitekeys` to the NEW set.
            await service.performBibliographyUpdate(
                citekeys: ["unresolvableB2026"], projectId: stack.pid, scheduledGeneration: 0)

            // Proven indirectly: checking again with the SAME (just-seen) set must schedule
            // NOTHING, because `currentSet == lastKnownCitekeys` now holds. Under the old
            // bug, `lastKnownCitekeys` would still be stuck at the FIRST set, so this would
            // look "changed" and schedule a pending update every single time.
            service.checkAndUpdateBibliography(currentCitekeys: ["unresolvableB2026"], projectId: stack.pid)
            #expect(MockBBTURLProtocol.capturedRequests.contains(where: { $0.method == "item.pandoc_filter" }),
                    "the fetch must have gone to the stub, never to a real Zotero")
            #expect(!service.testHasPendingUpdate, Comment(rawValue:
                    "lastKnownCitekeys must have been committed on the unchanged-content path -- otherwise " +
                    "checkAndUpdateBibliography sees a 'changed' set every time and reschedules forever"))
        }
    }
}
