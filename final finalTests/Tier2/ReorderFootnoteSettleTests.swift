//
//  ReorderFootnoteSettleTests.swift
//  final finalTests
//
//  Tier 2 (t-0b70d1e9, a defect the VM runs found; EVERYDAY): moving a chapter that has footnotes. After the move the references in the
//  TEXT are out of reading order (the moved chapter's 10..18 now come before 1..9), and the footnote service must renumber them into
//  1..N and put the Notes definitions in the same order. The settle's footnote resync is what does it, and it did nothing: a move changes
//  the ORDER of the references but not which labels exist, so the renumber it would make ends in 1..N, the very list the service last
//  committed, and `FootnoteSyncService.performFootnoteUpdate` returned at its `contentHash != lastRenumberedHash` guard ("nothing
//  changed"). A delete or a duplicate changes the label list, so they never met it. `editorFirstJobSettled` therefore asks the footnote
//  resync of a reorder's settle to clear the committed hash itself (`resyncAfterEditorFirstDelete(forgetsCommittedNotes:)`, which passes
//  `resyncNow(forgetCommittedHash: true)`; t-f1a22aa7, Phase 4c, FIX-E / FIX-G: the resync runs `forgetCommittedNotesState()` after its
//  idle wait and just before it writes). Before Phase 4c the settle's first step (`settleReorderOverlay`) cleared it.
//
//  The unit rig's own footnote service never saw it because nothing had committed a hash before the move. These tests use a REAL
//  `FootnoteSyncService` (written through the writer's queue in the first, direct in the second) over a document with 21 footnotes in
//  three chapters, the middle one (labels 10 to 18) moved to the top, and they commit the hash first, as every earlier resync does.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import GRDB
import Testing
@testable import final_final

/// The `.renumberFootnotes` notifications posted while it is alive, with their mappings. Observed without a queue, so a post made on the
/// main thread has been recorded when `post` returns.
private final class RenumberLog: @unchecked Sendable {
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

    /// Whether a mapping that sends label 10 to 1 and 1 to 10 was posted: the move's own renumber (the notification is global, so another
    /// test's post must not count).
    var postedTheMoveRenumber: Bool {
        mappings.contains { $0["10"] == "1" && $0["1"] == "10" && $0["18"] == "9" && $0["9"] == "18" }
    }
}

@Suite("Reorder settle: footnotes renumbered into reading order (Tier 2)", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct ReorderFootnoteSettleTests {

    // MARK: - The document

    private static let labelCount = 21

    /// A chapter whose paragraphs each carry one reference, in the order of `labels`.
    private static func chapter(_ title: String, _ labels: [Int]) -> String {
        (["# \(title)"] + labels.map { "Claim \($0) rests on a source[^\($0)]." }).joined(separator: "\n\n")
    }

    /// The Notes section as the editor holds it (and as the database held it before the move): definition k is "Note k text."
    private static var notesSection: String {
        (["# Notes"] + (1...labelCount).map { "[^\($0)]: Note \($0) text." }).joined(separator: "\n\n")
    }

    private static let one = Array(1...9)
    private static let two = Array(10...18)
    private static let three = Array(19...21)

    /// Chapters in reading order, references 1..21, the Notes in the same order.
    private static var original: String {
        [chapter("Chapter One", one), chapter("Chapter Two", two), chapter("Chapter Three", three), notesSection].joined(separator: "\n\n")
    }

    /// Chapter Two moved to the top: the references now read 10..18, 1..9, 19..21. The editor's Notes section is untouched by a move.
    private static var moved: String {
        [chapter("Chapter Two", two), chapter("Chapter One", one), chapter("Chapter Three", three), notesSection].joined(separator: "\n\n")
    }

    /// The labels in reading order after the move.
    private static var movedLabels: [String] { (two + one + three).map(String.init) }
    private static var sequentialLabels: [String] { (1...labelCount).map(String.init) }

    /// The Notes definition rows of the database in document order.
    private func noteFragments(_ db: ProjectDatabase, _ pid: String) throws -> [String] {
        try db.fetchBlocks(projectId: pid)
            .filter { $0.isNotes && $0.blockType != .heading }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.markdownFragment)
    }

    /// What the rows must read once the Notes follow the text: row i is labelled i+1 and holds the note that was labelled `movedLabels[i]`.
    private func expectNotesFollowTheText(_ fragments: [String], _ roadName: String) {
        #expect(fragments.count == Self.labelCount, "\(roadName): \(fragments.count) Notes rows instead of \(Self.labelCount)")
        for (index, old) in Self.movedLabels.enumerated() where index < fragments.count {
            let fragment = fragments[index]
            let wanted = "[^\(index + 1)]:"
            #expect(
                fragment.hasPrefix(wanted) && fragment.contains("Note \(old) text."),
                "\(roadName): Notes row \(index + 1) should be '\(wanted) Note \(old) text.', it is '\(fragment)'")
        }
    }

    // MARK: - The settle

    // The settle after an editor-first reorder of Chapter Two (nine footnotes among 21): the service has committed 1..21; the editor's
    // text now reads 10..18, 1..9, 19..21. The settle must make the service renumber (notify the editor with the mapping) and put the
    // Notes definitions in reading order. Before the fix the resync was skipped as "nothing changed" and the Notes stayed 1..21.
    @Test("aMovedChapterWithFootnotesIsRenumberedIntoReadingOrderBySettle")
    func aMovedChapterWithFootnotesIsRenumberedIntoReadingOrderBySettle() async throws {
        let rig = try EditorFirstRig(markdown: Self.original, lifecycleServices: true)
        await rig.footnotes.resyncNow(footnoteRefs: Self.sequentialLabels, projectId: rig.pid, fullContent: Self.original)
        #expect(rig.footnotes.lastKnownRefs == Self.sequentialLabels, "precondition: the service has committed 1..\(Self.labelCount)")
        #expect(
            try noteFragments(rig.db, rig.pid).first?.hasPrefix("[^1]: Note 1 text.") == true,
            "precondition: the Notes start in the original order")
        // The editor has moved the chapter: its text is the moved text, and that is what the settle adopts.
        rig.editorState.content = Self.moved
        rig.quickEditorText = Self.moved
        rig.editorText = Self.moved
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: Self.moved) == Self.movedLabels,
            "precondition: the moved text reads its references 10..18, 1..9, 19..21")
        let log = RenumberLog()

        await rig.controller.editorFirstJobSettled(opId: UUID(), outcome: .applied, removedLeaders: [], kind: .sectionReorder)

        expectNotesFollowTheText(try noteFragments(rig.db, rig.pid), "after the settle")
        #expect(
            rig.footnotes.lastKnownRefs == Self.sequentialLabels,
            "the service does not hold 1..\(Self.labelCount) afterwards: \(rig.footnotes.lastKnownRefs)")
        #expect(log.postedTheMoveRenumber, "the editor was never told to renumber its references: \(log.mappings)")
    }

    // MARK: - The guard, on the service alone

    // The committed-state guard, pinned on its own (t-e5a271c1, fix A1 changed what it skips). After the service has committed 1..21, a second
    // resync is skipped only when there is nothing to renumber AND the list equals the committed one: the same in-order references again
    // (a retype of the same text) write nothing, post no renumber and leave the Notes untouched. A second resync whose references are only
    // REORDERED (10..18, 1..9, 19..21) renumbers to 1..21 again and so hashes to the committed value, but it DOES need a renumber: the old
    // guard skipped it (and only the settle's `forgetCommittedHash: true` saved a drag), so a path that did not clear the hash (a zoomed drag,
    // a second command's settle) left the references out of order for good. The guard must no longer skip it, with the hash NOT forgotten.
    @Test("theCommittedStateGuardSkipsOnlyTheSameInOrderReferencesAndNoLongerAMoveThatOnlyReordersThem")
    func theCommittedStateGuardSkipsOnlyTheSameInOrderReferencesAndNoLongerAMoveThatOnlyReordersThem() async throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.original)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let service = FootnoteSyncService()
        service.configure(database: db, projectId: pid)
        await service.resyncNow(footnoteRefs: Self.sequentialLabels, projectId: pid, fullContent: Self.original)
        #expect(service.lastKnownRefs == Self.sequentialLabels, "precondition: 1..\(Self.labelCount) is committed")
        let before = try noteFragments(db, pid)
        let log = RenumberLog()

        // Committed: the same in-order references change nothing.
        await service.resyncNow(footnoteRefs: Self.sequentialLabels, projectId: pid, fullContent: Self.original)
        #expect(try noteFragments(db, pid) == before, "the guard let a resync of the same in-order references write")
        #expect(!log.postedTheMoveRenumber, "a renumber was posted although the guard should have skipped the resync")

        // Reordered, the committed state NOT forgotten: the references need a renumber, so the resync renumbers and reorders the Notes.
        await service.resyncNow(footnoteRefs: Self.movedLabels, projectId: pid, fullContent: Self.moved)
        expectNotesFollowTheText(try noteFragments(db, pid), "without forgetting the committed state")
        #expect(log.postedTheMoveRenumber, "the renumber was not posted for references that only read out of order: \(log.mappings)")
        #expect(service.lastKnownRefs == Self.sequentialLabels)
    }
}

// MARK: - A second command's settle reads its references after the wait, and a zoomed drag leaves the Notes alone (t-e5a271c1, t-8dc76a0b)

/// Holds the FIRST run of `performFootnoteUpdate` that gets past its entry guards (through `testInFlightHook`) until the test opens the gate.
@MainActor
private final class FirstRunHold {
    let gate = LifecycleEntryHarness.Gate()
    private var calls = 0

    func enter() async {
        calls += 1
        if calls == 1 { await gate.wait() }
    }
}

extension ReorderFootnoteSettleTests {

    // Six footnotes in three chapters of two: A (1, 2), B (3, 4), C (5, 6). Note k reads "Note k text.".
    private static var pairNotes: String { (["# Notes"] + (1...6).map { "[^\($0)]: Note \($0) text." }).joined(separator: "\n\n") }
    private static var pairOriginal: String {
        [chapter("Chapter A", [1, 2]), chapter("Chapter B", [3, 4]), chapter("Chapter C", [5, 6]), pairNotes].joined(separator: "\n\n")
    }

    /// What Swift's copy of the text holds in the real app for R2: the text after the drag AND the delete (Chapter C, Chapter A; Chapter B is
    /// gone). The delete's page report reached Swift long before either command's footnote resync read it.
    private static var laggingAfterDragAndDelete: String {
        [chapter("Chapter C", [5, 6]), chapter("Chapter A", [1, 2]), pairNotes].joined(separator: "\n\n")
    }

    /// The text the page shows once it has applied the first command's renumber and the user has dragged Chapter A above Chapter C: its
    /// references read [3,4,1,2] (Chapter A kept the labels 3 and 4 the renumber gave it), the Notes are the first command's.
    private static var secondDragAfterTheRenumber: String {
        let notes = (["# Notes"] + [(1, 5), (2, 6), (3, 1), (4, 2)].map { "[^\($0.0)]: Note \($0.1) text." }).joined(separator: "\n\n")
        return [chapter("Chapter A", [3, 4]), chapter("Chapter C", [1, 2]), notes].joined(separator: "\n\n")
    }

    // R2 (t-e5a271c1, round 3 diagnosis 1: the model of the real app). A drag of Chapter C above Chapter A, then at once Delete Section on
    // Chapter B: the drag's settle and the delete's settle both read `editorState.content`, Swift's copy, and in Rich Text a posted renumber
    // NEVER reaches that copy (the page applies the mapping without sending a content push; the copy catches up only when the Notes rebuild
    // the post's write starts assigns the database's text, about 600 ms later). The delete's settle waits for the drag's resync, then reads
    // the copy again: the very text the drag's post was computed from ([5,6,1,2]). The old test flipped the copy to the renumbered text
    // while the settle waited, an echo the real app never sends (so it passed while the VM article run read [1, 2, 3, 4, 7, 5, 6]: the same
    // mapping applied to the page twice). Here the copy stays stale throughout: the delete's settle must post no second `.renumberFootnotes`
    // and write no second rename map; the Notes hold the four survivors in reading order after both.
    @Test("R2: a delete settle that waited for a drag's footnote resync, while Swift's copy still lags the page (no echo), posts no second renumber")
    func deleteSettleReadsRefsAfterInFlightRenumber() async throws {
        let rig = try EditorFirstRig(markdown: Self.pairOriginal, lifecycleServices: true)
        let pid = rig.pid
        let labels = (1...6).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: pid, fullContent: Self.pairOriginal)
        #expect(rig.footnotes.lastKnownRefs == labels, "precondition: 1..6 is committed")

        let lagging = Self.laggingAfterDragAndDelete
        let mapping = ["5": "1", "6": "2", "1": "3", "2": "4"]
        rig.editorState.content = lagging
        #expect(FootnoteSyncService.extractFootnoteRefs(from: lagging) == ["5", "6", "1", "2"], "precondition: Swift's copy reads [5,6,1,2]")

        // The drag's resync reads Swift's copy (as the settle does) and is held in flight after it passed its guards.
        let hold = FirstRunHold()
        rig.footnotes.testInFlightHook = { await hold.enter() }
        let log = RenumberLog()
        let dragResync = Task { @MainActor in
            await rig.footnotes.resyncNow(
                footnoteRefs: [], projectId: pid, fullContent: "", forgetCommittedHash: true,
                read: rig.editorState.liveFootnoteRead(projectId: pid))
        }
        let started = await gateWaitUntil({ rig.footnotes.state == .syncing }, iterations: 2000)
        #expect(started, "the drag's footnote resync must be in flight (test set-up)")

        // The delete's settle starts now and, like the real one, reads Swift's copy (twice: citekeys, then references) before its wait.
        let lookupsBefore = rig.editorState.scanMemo.missCount
        let settle = Task { @MainActor in
            await rig.controller.resyncAfterEditorFirstDelete(editorState: rig.editorState, opId: UUID(), epoch: 0)
        }
        let readCopy = await gateWaitUntil({ rig.editorState.scanMemo.missCount >= lookupsBefore + 2 }, iterations: 2000)
        try #require(readCopy, "set-up: the delete settle must have read Swift's copy before the drag's resync ends")
        // NO echo: Swift's copy is not touched while the drag's resync posts, writes and ends, and while the settle's wait ends.
        hold.gate.open()
        await dragResync.value
        await settle.value

        let ours = log.mappings.filter { $0["5"] == "1" && $0["6"] == "2" }
        #expect(
            ours == [mapping],
            "the delete settle renumbered a second time from text the page had already renumbered (only the drag's \(mapping) is right): \(ours)")
        let notesAfter = try noteFragments(rig.db, pid)
        #expect(
            notesAfter == ["[^1]: Note 5 text.", "[^2]: Note 6 text.", "[^3]: Note 1 text.", "[^4]: Note 2 text."],
            "the Notes must hold the four survivors in reading order with their own text (Chapter C's, then Chapter A's): \(notesAfter)")
        #expect(rig.footnotes.lastKnownRefs == ["1", "2", "3", "4"], "the service must hold 1..4: \(rig.footnotes.lastKnownRefs)")
    }

    // The guard must not swallow a renumber that is genuinely new. Same two commands, but between them the page sends a report (the user
    // dragged Chapter A back above Chapter C after the first renumber): Swift's copy is replaced through the editor state's accepted-report
    // path, which forgets the text of the first post, and the second command's settle renumbers the new text.
    @Test("R2b: a page report accepted between a drag's resync and the next settle is renumbered by that settle (the guard does not suppress it)")
    func settleAfterAnAcceptedReportRenumbersTheNewText() async throws {
        let rig = try EditorFirstRig(markdown: Self.pairOriginal, lifecycleServices: true)
        let pid = rig.pid
        let labels = (1...6).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: pid, fullContent: Self.pairOriginal)
        rig.editorState.content = Self.laggingAfterDragAndDelete
        let log = RenumberLog()
        await rig.footnotes.resyncNow(
            footnoteRefs: [], projectId: pid, fullContent: "", forgetCommittedHash: true,
            read: rig.editorState.liveFootnoteRead(projectId: pid))
        let first = ["5": "1", "6": "2", "1": "3", "2": "4"]
        #expect(log.mappings.filter { $0 == first }.count == 1, "precondition: the first resync posted \(first): \(log.mappings)")

        // The page reports its new text; Swift's copy takes it.
        let next = Self.secondDragAfterTheRenumber
        rig.editorState.content = next
        rig.editorState.richTextReportAccepted(next, wasUndo: false)
        #expect(FootnoteSyncService.extractFootnoteRefs(from: next) == ["3", "4", "1", "2"], "precondition: the new text reads [3,4,1,2]")
        await rig.controller.resyncAfterEditorFirstDelete(editorState: rig.editorState, opId: UUID(), epoch: 0)

        let second = ["3": "1", "4": "2", "1": "3", "2": "4"]
        #expect(log.mappings.filter { $0 == second }.count == 1, "the second settle did not renumber the new text [3,4,1,2]: \(log.mappings)")
        #expect(log.mappings.filter { $0 == first }.count == 1, "the first mapping must have been posted exactly once: \(log.mappings)")
        let notesAfter = try noteFragments(rig.db, pid)
        #expect(
            notesAfter == ["[^1]: Note 1 text.", "[^2]: Note 2 text.", "[^3]: Note 5 text.", "[^4]: Note 6 text."],
            "the Notes must follow the new text (Chapter A's, then Chapter C's): \(notesAfter)")
    }

    // The text after the drag of Chapter C above Chapter A on `pairOriginal` (the references read [5,6,1,2,3,4]).
    private static var pairAfterDrag: String {
        [chapter("Chapter C", [5, 6]), chapter("Chapter A", [1, 2]), chapter("Chapter B", [3, 4]), pairNotes].joined(separator: "\n\n")
    }

    // `pairOriginal` with a flat section WITHOUT footnotes after Chapter C: deleting it changes the text and no reference (as section 1.5 of
    // the VM's article does), so the page's report of that delete reads the same references as the page held before it.
    private static let flatTail = "# Chapter D\n\nPlain text, no footnote."
    private static var flatTailOriginal: String {
        [chapter("Chapter A", [1, 2]), chapter("Chapter B", [3, 4]), chapter("Chapter C", [5, 6]), flatTail, pairNotes].joined(separator: "\n\n")
    }
    private static var flatTailAfterDrag: String {
        [chapter("Chapter C", [5, 6]), chapter("Chapter A", [1, 2]), chapter("Chapter B", [3, 4]), flatTail, pairNotes].joined(separator: "\n\n")
    }
    private static var flatTailAfterDragAndDelete: String { pairAfterDrag }

    // R2e (t-e5a271c1, review finding 1): the drag's resync read Swift's copy and waits for its turn in the writer; the delete's own page report
    // is accepted in that wait (the section deleted has no footnote, so the references still read [5,6,1,2,3,4]; the page has not been
    // renumbered yet, the post comes after). Swift's copy is now a text the first resync never read. The post then renumbers the page and
    // sets the flag at post time, overwriting the clear the earlier report made; the delete's settle reads the report's text and must not
    // renumber it again (the VM article test passed only because its 3.9 s hold made the report land BEFORE the drag's read).
    @Test("R2e: a page report accepted while the drag's resync waits in the writer does not let the delete's settle renumber a second time")
    func reportAcceptedBeforeThePostDoesNotLetTheDeleteSettleRenumberTwice() async throws {
        let rig = try EditorFirstRig(markdown: Self.flatTailOriginal, lifecycleServices: true)
        let pid = rig.pid
        let labels = (1...6).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: pid, fullContent: Self.flatTailOriginal)
        #expect(rig.footnotes.lastKnownRefs == labels, "precondition: 1..6 is committed")

        let dragMapping = ["5": "1", "6": "2", "1": "3", "2": "4", "3": "5", "4": "6"]
        let afterDrag = Self.flatTailAfterDrag
        let afterDelete = Self.flatTailAfterDragAndDelete
        rig.editorState.content = afterDrag
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: afterDrag) == ["5", "6", "1", "2", "3", "4"]
                && FootnoteSyncService.extractFootnoteRefs(from: afterDelete) == ["5", "6", "1", "2", "3", "4"] && afterDelete != afterDrag,
            "precondition: both texts read [5,6,1,2,3,4] and they differ (Chapter D is gone from the second)")

        // The drag's resync reads Swift's copy (afterDrag) and is held in flight after that read, before its post.
        let hold = FirstRunHold()
        rig.footnotes.testInFlightHook = { await hold.enter() }
        let log = RenumberLog()
        let dragResync = Task { @MainActor in
            await rig.footnotes.resyncNow(
                footnoteRefs: [], projectId: pid, fullContent: "", forgetCommittedHash: true,
                read: rig.editorState.liveFootnoteRead(projectId: pid))
        }
        let started = await gateWaitUntil({ rig.footnotes.state == .syncing }, iterations: 2000)
        #expect(started, "the drag's footnote resync must be in flight (test set-up)")

        // The delete's own report is accepted now: Swift's copy is afterDelete, still pre-renumber.
        rig.editorState.content = afterDelete
        rig.editorState.richTextReportAccepted(afterDelete, wasUndo: false)

        // The delete's settle starts: it reads afterDelete and waits for the drag's resync.
        let lookupsBefore = rig.editorState.scanMemo.missCount
        let settle = Task { @MainActor in
            await rig.controller.resyncAfterEditorFirstDelete(editorState: rig.editorState, opId: UUID(), epoch: 0)
        }
        let readCopy = await gateWaitUntil({ rig.editorState.scanMemo.missCount >= lookupsBefore + 2 }, iterations: 2000)
        try #require(readCopy, "set-up: the delete settle must have read Swift's copy before the drag's resync ends")
        hold.gate.open()
        await dragResync.value
        await settle.value

        let ours = log.mappings.filter { $0["5"] == "1" && $0["6"] == "2" }
        #expect(
            ours == [dragMapping],
            Comment(rawValue: "the delete settle renumbered a second time from text the page had already renumbered " +
                "(the report accepted during the drag's wait made its text differ from the one the drag read; " +
                "only the drag's \(dragMapping) is right): \(ours)"))
        let notesAfter = try noteFragments(rig.db, pid)
        #expect(
            notesAfter == [
                "[^1]: Note 5 text.", "[^2]: Note 6 text.", "[^3]: Note 1 text.", "[^4]: Note 2 text.", "[^5]: Note 3 text.", "[^6]: Note 4 text."
            ],
            "the Notes must hold all six definitions in reading order (Chapter C's, A's, B's): \(notesAfter)")
        #expect(rig.footnotes.lastKnownRefs == labels, "the service must hold 1..6: \(rig.footnotes.lastKnownRefs)")
    }

    // R2c: a restore that lands on the very text the post was computed from must renumber. After the drag's post the Notes rows are put back
    // (the quick undo's settle runs `forgetCommittedNotesState`, or a slow swap calls `noteSwiftCopyRestored`) and the redo brings the page to
    // the same text again: Swift's copy equals the text the first resync read, but the page no longer carries the renumber, so the next
    // settle's read is a real request. The text of the last post is the second guard (a replacement that leaves the same stale text must NOT
    // let a read renumber again, R2g); a restore is the one case that has to forget it. Fails if `forgetCommittedNotesState` stops clearing
    // `lastPostedRenumberContent`: the settle is then skipped as already renumbered.
    @Test("R2c: after a restore (forgetCommittedNotesState) the very text the drag's post was computed from is renumbered by the next settle")
    func settleAfterARestoreToTheSameTextRenumbersAgain() async throws {
        let rig = try EditorFirstRig(markdown: Self.pairOriginal, lifecycleServices: true)
        let pid = rig.pid
        let labels = (1...6).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: pid, fullContent: Self.pairOriginal)
        let afterDrag = Self.pairAfterDrag
        rig.editorState.content = afterDrag
        let log = RenumberLog()
        await rig.footnotes.resyncNow(
            footnoteRefs: [], projectId: pid, fullContent: "", forgetCommittedHash: true,
            read: rig.editorState.liveFootnoteRead(projectId: pid))
        let dragMapping = ["5": "1", "6": "2", "1": "3", "2": "4", "3": "5", "4": "6"]
        #expect(log.mappings.filter { $0 == dragMapping }.count == 1, "precondition: the drag's resync posted \(dragMapping): \(log.mappings)")

        // The quick undo's settle puts the Notes rows back and forgets what was committed; the redo's text is the very same text again.
        rig.footnotes.forgetCommittedNotesState()
        rig.editorState.content = afterDrag
        rig.editorState.richTextReportAccepted(afterDrag, wasUndo: false)
        await rig.controller.resyncAfterEditorFirstDelete(editorState: rig.editorState, opId: UUID(), epoch: 0)

        #expect(
            log.mappings.filter { $0 == dragMapping }.count == 2,
            "the settle after a restore to the same text was skipped as already renumbered: \(log.mappings)")
    }

    // R2f (the VM run that failed again, run-1795309620-21093): the settles ran in the REVERSE order of R2. The DELETE's settle posts first;
    // the drag's settle (the reorder's, `forgetsCommittedNotes: true`) started waiting at once and reads Swift's copy when the first has
    // finished: the same, unchanged, pre-renumber text. It must post nothing and write nothing (the first settle's write already stored the
    // Notes for these references); before the fix it posted the same mapping a second time and the page read [1,2,3,4,7,5,6].
    @Test("R2f: the delete's settle posts first; the reorder's settle that waited for it reads the same stale text and renumbers nothing")
    func reorderSettleAfterTheDeleteSettleReadsTheSameStaleTextAndPostsNothing() async throws {
        let rig = try EditorFirstRig(markdown: Self.pairOriginal, lifecycleServices: true)
        let pid = rig.pid
        let labels = (1...6).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: pid, fullContent: Self.pairOriginal)
        let stale = Self.pairAfterDrag
        let mapping = ["5": "1", "6": "2", "1": "3", "2": "4", "3": "5", "4": "6"]
        rig.editorState.content = stale

        // The delete's settle runs first and is held in flight after its footnote resync passed its guards and read the copy.
        let hold = FirstRunHold()
        rig.footnotes.testInFlightHook = { await hold.enter() }
        let log = RenumberLog()
        let deleteSettle = Task { @MainActor in
            await rig.controller.resyncAfterEditorFirstDelete(editorState: rig.editorState, opId: UUID(), epoch: 0)
        }
        let started = await gateWaitUntil({ rig.footnotes.state == .syncing }, iterations: 2000)
        #expect(started, "the delete's footnote resync must be in flight (test set-up)")

        // The drag's settle starts and reads the copy (twice: citekeys, then references) before it waits for the first.
        let lookupsBefore = rig.editorState.scanMemo.missCount
        let dragSettle = Task { @MainActor in
            await rig.controller.resyncAfterEditorFirstDelete(
                editorState: rig.editorState, opId: UUID(), epoch: 0, forgetsCommittedNotes: true)
        }
        let readCopy = await gateWaitUntil({ rig.editorState.scanMemo.missCount >= lookupsBefore + 2 }, iterations: 2000)
        try #require(readCopy, "set-up: the drag's settle must have read Swift's copy before the delete's resync ends")
        hold.gate.open()
        await deleteSettle.value
        await dragSettle.value

        #expect(
            log.mappings.filter { $0 == mapping }.count == 1,
            "the reorder's settle renumbered a second time from the stale text the delete's settle had already renumbered: \(log.mappings)")
        let notesAfter = try noteFragments(rig.db, pid)
        #expect(
            notesAfter == [
                "[^1]: Note 5 text.", "[^2]: Note 6 text.", "[^3]: Note 1 text.", "[^4]: Note 2 text.", "[^5]: Note 3 text.", "[^6]: Note 4 text."
            ],
            "the Notes must hold all six definitions in reading order (Chapter C's, A's, B's): \(notesAfter)")
        #expect(rig.footnotes.lastKnownRefs == labels, "the service must hold 1..6: \(rig.footnotes.lastKnownRefs)")
    }

    // R2g: the second guard on its own. The first settle posts; some site then replaces Swift's copy with the SAME text (the flag is cleared,
    // the text is unchanged: a rebuild's assignment of text read from a database the page has not yet reported its renumber to); the reorder's
    // settle reads it. The flag says nothing now, the text of the post does: no second renumber.
    @Test("R2g: a replacement that leaves the same stale text clears the flag, but the reorder's settle that reads it is still skipped")
    func replacementOfTheSameStaleTextDoesNotLetTheReorderSettleRenumberAgain() async throws {
        let rig = try EditorFirstRig(markdown: Self.pairOriginal, lifecycleServices: true)
        let pid = rig.pid
        let labels = (1...6).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: pid, fullContent: Self.pairOriginal)
        let stale = Self.pairAfterDrag
        let mapping = ["5": "1", "6": "2", "1": "3", "2": "4", "3": "5", "4": "6"]
        rig.editorState.content = stale
        let log = RenumberLog()

        await rig.controller.resyncAfterEditorFirstDelete(editorState: rig.editorState, opId: UUID(), epoch: 0)
        #expect(log.mappings.filter { $0 == mapping }.count == 1, "precondition: the first settle posted \(mapping): \(log.mappings)")
        #expect(rig.footnotes.postedRenumberAwaitsCopy, "precondition: the post set the flag")

        rig.editorState.noteSwiftCopyReplaced()   // the replacement: same text, flag cleared
        #expect(!rig.footnotes.postedRenumberAwaitsCopy, "set-up: the replacement must have cleared the flag")
        #expect(rig.editorState.content == stale, "set-up: the copy still holds the text the first settle read")
        await rig.controller.resyncAfterEditorFirstDelete(
            editorState: rig.editorState, opId: UUID(), epoch: 0, forgetsCommittedNotes: true)

        #expect(
            log.mappings.filter { $0 == mapping }.count == 1,
            "the reorder's settle renumbered the same stale text again after a replacement cleared the flag: \(log.mappings)")
        let notesAfter = try noteFragments(rig.db, pid)
        #expect(
            notesAfter == [
                "[^1]: Note 5 text.", "[^2]: Note 6 text.", "[^3]: Note 1 text.", "[^4]: Note 2 text.", "[^5]: Note 3 text.", "[^6]: Note 4 text."
            ],
            "the Notes were renamed a second time: \(notesAfter)")
    }

    // R2d: the zoom swaps replace Swift's copy through real `EditorViewState` code (a page-less unit rig): after each the flag is clear.
    @Test("R2d: the zoom in and the zoom out replace Swift's copy and make the footnote service forget the posted renumber")
    func zoomSwapsClearThePostedFlag() async throws {
        let reorder = try await ReorderRig.make(markdown: Self.pairOriginal)
        let rig = reorder.rig
        rig.editorState.footnoteSyncService = rig.footnotes
        let chapterB = try #require(rig.editorState.sections.first { $0.title == "Chapter B" }, "set-up: the sidebar lists Chapter B")

        rig.footnotes.postedRenumberAwaitsCopy = true
        await rig.editorState.zoomToSection(chapterB.id)
        try #require(rig.editorState.zoomedSectionId == chapterB.id, "set-up: the editor must be zoomed into Chapter B")
        #expect(!rig.footnotes.postedRenumberAwaitsCopy, "the zoom in replaced Swift's copy but the footnote service still holds the flag")

        rig.footnotes.postedRenumberAwaitsCopy = true
        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        #expect(!rig.footnotes.postedRenumberAwaitsCopy, "the zoom out replaced Swift's copy but the footnote service still holds the flag")
    }

    // The variant where the echo DOES reach Swift (the old R2, now in the order the real app has): a drag of Chapter C above Chapter A; the
    // drag's resync (the settle's, which clears the committed hash itself: `forgetCommittedHash: true`) renumbers the references
    // [5,6,1,2,3,4] to 1..6 and tells the editor; then the page's report of its renumbered text (Chapter B already deleted, [1,2,3,4]) is
    // accepted, so Swift's copy holds it; then the delete's settle reads that copy: references that need no renumber, so only Chapter B's
    // two notes go. A copy that DID take the page's text after the post must be read as it is (the flag the post set is cleared by the
    // accepted report). The drag's resync is handed `afterDrag` (no `read:`).
    @Test("R2 (echo): a delete settle that reads the page's renumbered text after an accepted report posts no second renumber")
    func deleteSettleReadsRefsAfterInFlightRenumberWhenTheEchoReachedSwift() async throws {
        let rig = try EditorFirstRig(markdown: Self.pairOriginal)
        let pid = rig.pid
        let labels = (1...6).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: pid, fullContent: Self.pairOriginal)
        #expect(rig.footnotes.lastKnownRefs == labels, "precondition: 1..6 is committed")

        let dragMapping = ["5": "1", "6": "2", "1": "3", "2": "4", "3": "5", "4": "6"]
        // The text after the drag (Chapter C first) and, with Chapter B deleted as well, what the delete's settle reads at its start.
        let afterDrag = [Self.chapter("Chapter C", [5, 6]), Self.chapter("Chapter A", [1, 2]), Self.chapter("Chapter B", [3, 4]), Self.pairNotes]
            .joined(separator: "\n\n")
        let staleAfterDelete = [Self.chapter("Chapter C", [5, 6]), Self.chapter("Chapter A", [1, 2]), Self.pairNotes].joined(separator: "\n\n")
        // What the editor shows once it has applied the drag's renumber: the same text with the labels renamed (a text of 1..4).
        let freshAfterDelete = EditorFirstFootnoteLifecycleTests.applyRenumbering(staleAfterDelete, mapping: dragMapping)
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: staleAfterDelete) == ["5", "6", "1", "2"]
                && FootnoteSyncService.extractFootnoteRefs(from: freshAfterDelete) == ["1", "2", "3", "4"],
            "precondition: the stale text reads [5,6,1,2], the renumbered one [1,2,3,4]")

        // Round 3 (review finding 1): this test used to flip `editorState.content` to the renumbered text while the settle waited, BEFORE the
        // drag's resync had posted. That order cannot happen (the page's echo of a renumber comes after the post), and with the flag that
        // the post sets (`postedRenumberAwaitsCopy`) a report accepted before the post is rightly overwritten by it (see R2 above and the
        // finding-1 tests in FootnoteSyncTests). The real echo order is: the drag's resync posts and writes, THEN the page's report of the
        // renumbered text is accepted (through the accepted-report path, which clears the flag), THEN the delete's settle reads it.
        rig.editorState.footnoteSyncService = rig.footnotes
        let log = RenumberLog()
        await rig.footnotes.resyncNow(
            footnoteRefs: ["5", "6", "1", "2", "3", "4"], projectId: pid, fullContent: afterDrag, forgetCommittedHash: true)
        #expect(rig.footnotes.postedRenumberAwaitsCopy, "precondition: the drag's resync posted its renumber")
        rig.editorState.content = freshAfterDelete
        rig.editorState.noteEditorReport(freshAfterDelete)
        #expect(!rig.footnotes.postedRenumberAwaitsCopy, "the accepted report must end the lag: the copy now holds the page's text")
        await rig.controller.resyncAfterEditorFirstDelete(editorState: rig.editorState, opId: UUID(), epoch: 0)

        let ours = log.mappings.filter { $0["5"] == "1" && $0["6"] == "2" }
        #expect(
            ours == [dragMapping],
            "the delete settle renumbered a second time from references it read before the wait (only the drag's \(dragMapping) is right): \(ours)")
        let notesAfter = try noteFragments(rig.db, pid)
        #expect(
            notesAfter == ["[^1]: Note 5 text.", "[^2]: Note 6 text.", "[^3]: Note 1 text.", "[^4]: Note 2 text."],
            "the Notes must hold the four survivors in reading order with their own text (Chapter C's, then Chapter A's): \(notesAfter)")
        #expect(rig.footnotes.lastKnownRefs == ["1", "2", "3", "4"], "the service must hold 1..4: \(rig.footnotes.lastKnownRefs)")
    }

    // R1b (t-8dc76a0b). The sidebar drag while zoomed takes the old whole-document path (`.allowWhileZoomed`), whose footnote resync read
    // `editorState.content`: while zoomed that is only the zoomed chapter plus a mini Notes list, so the service saw a PARTIAL reference
    // list ([3,4]), renumbered that subset and reconciled the Notes down to the definitions it listed. The drag must leave the Notes alone,
    // and zooming out must leave the references reading 1..N in reading order through the ordinary zoom-out footnote check.
    //
    // What a unit test cannot do: `ContentView.performUserZoomOut` and its `.didZoomOut` handler need the SwiftUI view, so the test calls
    // `EditorViewState.zoomOut()` (the real zoom-out) and then makes the same footnote check `handleDidZoomOut` makes
    // (`checkAndUpdateFootnotes` with the full text, the timer replaced by `flushPendingSync`). That the real handler runs on both zoom-out
    // routes while idle, and the editor applying the posted renumber to its own text, are left to the VM test (E2).
    @Test("R1b: a drag while zoomed keeps every Notes definition, and zooming out renumbers the references into 1...N")
    func zoomedOldPathDragKeepsAllNotesAndRenumbersOnZoomOut() async throws {
        let small = [
            Self.chapter("Chapter One", [1, 2]), Self.chapter("Chapter Two", [3, 4]), Self.chapter("Chapter Three", [5, 6, 7]),
            (["# Notes"] + (1...7).map { "[^\($0)]: Note \($0) text." }).joined(separator: "\n\n")
        ].joined(separator: "\n\n")
        let reorder = try await ReorderRig.make(markdown: small)
        let rig = reorder.rig
        let labels = (1...7).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: rig.pid, fullContent: small)
        #expect(rig.footnotes.lastKnownRefs == labels, "precondition: 1..7 is committed")
        let originalNotes = (1...7).map { "[^\($0)]: Note \($0) text." }
        #expect(try noteFragments(rig.db, rig.pid) == originalNotes, "precondition: the Notes start in order")

        // The drop is planned against the full sidebar list, before the zoom; the controller plans it again under its gate.
        let planCards = rig.editorState.sections
        let request = try reorder.request(moving: "Chapter Three", after: nil)
        let chapterTwo = try #require(planCards.first { $0.title == "Chapter Two" })
        await rig.editorState.zoomToSection(chapterTwo.id)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: rig.editorState.content) == ["3", "4"],
            "set-up: the zoomed text must hold only Chapter Two's references")
        let log = RenumberLog()

        // Chapter Three is dragged above Chapter One while zoomed: the old whole-document path.
        let dropped = await rig.controller.performSectionReorderDetailed(sections: planCards, request: request)
        #expect(dropped.outcome == .performed && !dropped.editorFirst, "set-up: a zoomed drag takes the old path and succeeds: \(dropped)")
        #expect(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the drag leaves the zoom as it was")
        let notesAfterDrag = try noteFragments(rig.db, rig.pid)
        #expect(
            notesAfterDrag == originalNotes,
            Comment(rawValue: "\(notesAfterDrag.count) Notes definitions are left instead of \(originalNotes.count): the drag while " +
                "zoomed reconciled the Notes to a partial reference list: \(notesAfterDrag)"))

        // Round 2 (item 5): the zoomed drag skipped both resyncs and must have recorded that BOTH are owed at the zoom-out (deleting either
        // line in `forceResyncDerivedContent`'s zoomed branch fails here).
        #expect(rig.editorState.bibliographyResyncOwedAtZoomOut, "the zoomed drag did not owe the bibliography check to the zoom-out")
        #expect(rig.editorState.footnoteRenumberOwedAtZoomOut, "the zoomed drag did not owe the footnote renumber to the zoom-out")

        // Zoom out through the real zoom-out, with nothing typed in between, then the zoom-out handler's derived-content step
        // (`EditorViewState.syncDerivedContentAfterZoomOut`, the very function `ContentView.handleDidZoomOut` calls).
        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        let content = rig.editorState.content
        let refs = FootnoteSyncService.extractFootnoteRefs(from: content)
        #expect(refs == ["5", "6", "7", "1", "2", "3", "4"], "the full text after the drag reads Chapter Three's references first: \(refs)")
        defer { rig.bibliography.reset() }   // the forced bibliography check schedules a 1 s update; cancel its timer
        // Round 2 (G4): the renumber is AT ONCE, not after the 3 s burst: the task of the resync is all this waits for (no `flushPendingSync`,
        // no clock), and no burst is left waiting.
        let resync = rig.editorState.syncDerivedContentAfterZoomOut(
            bibliographyService: rig.bibliography, footnoteService: rig.footnotes, projectId: rig.pid)
        #expect(resync != nil, "the zoom-out took the ordinary check (a 3 s burst) although the drag owed an immediate renumber")
        if let resync { await resync.value }
        #expect(rig.footnotes.pendingUpdate == nil, "a burst is still waiting after the zoom-out's renumber")
        #expect(
            !rig.editorState.footnoteRenumberOwedAtZoomOut && !rig.editorState.bibliographyResyncOwedAtZoomOut,
            "the zoom-out did not consume the owed flags")

        let wanted = ["5": "1", "6": "2", "7": "3", "1": "4", "2": "5", "3": "6", "4": "7"]
        let posted = log.mappings.last { Set($0.keys).isSubset(of: Set(labels)) && !$0.isEmpty }
        #expect(posted == wanted, "the editor was never told to renumber the references into reading order: \(log.mappings)")
        let renamed = EditorFirstFootnoteLifecycleTests.applyRenumbering(content, mapping: posted ?? [:])
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: renamed) == labels,
            "after the posted renumber the references must read 1...7 in reading order")
        let order = [5, 6, 7, 1, 2, 3, 4]
        let notesAfterZoomOut = try noteFragments(rig.db, rig.pid)
        #expect(
            notesAfterZoomOut == order.enumerated().map { "[^\($0.offset + 1)]: Note \($0.element) text." },
            "the Notes must follow the references: row k holds the note of the reference that now reads k-th: \(notesAfterZoomOut)")
    }
}

// MARK: - A drag made while zoomed pushes only the zoomed chapter and recomputes its range (t-8dc76a0b)

/// Raised by a task that has no result to look at, so a test can wait for it with `gateWaitUntil` (bounded) instead of awaiting it.
@MainActor
private final class FinishedFlag {
    var finished = false
}

// The sidebar drag while zoomed takes the old whole-document path (`.allowWhileZoomed`). Its step 7 used to push the WHOLE book into the
// zoomed editor and leave `zoomedBlockRange` at the numbers from before the drag (`reorderAllBlocks` renumbers every row without logging
// it). The next zoomed save, or the zoom out's own flush, then wrote that text over the wrong rows: a chapter twice, a stray Notes row.
// Now the zoomed chapter is rebuilt from the rows (`buildZoomInTarget`, with the mode the zoom in used, `zoomedMode`), the range is
// recomputed from the new row order and only the zoomed rows are pushed (Rich Text: `setContentWithBlockIds(zoomMode: true)`; Markdown: the
// zoom-in text through `setContent`, and the per-block writer is told what the page holds).
//
// The book: three chapters, Chapter Two with sub-sections 2.1 and 2.2 (a footnote in each), seven footnotes in reading order.
extension ReorderFootnoteSettleTests {

    private static var zoomDragNotes: String { (["# Notes"] + (1...7).map { "[^\($0)]: Note \($0) text." }).joined(separator: "\n\n") }

    private static var zoomDragOriginal: String {
        [
            chapter("Chapter One", [1, 2]), chapter("Chapter Two", [3]),
            "## Section 2.1\n\nClaim 4 rests on a source[^4].", "## Section 2.2\n\nClaim 5 rests on a source[^5].",
            chapter("Chapter Three", [6, 7]), zoomDragNotes
        ].joined(separator: "\n\n")
    }

    private static let zoomDragHeadings = ["Chapter One", "Chapter Two", "Section 2.1", "Section 2.2", "Chapter Three", "Notes"]

    /// A drop of the sub-section `title` right after the Chapter Two card, as a child of it, made while the editor is zoomed.
    private func dropBelowChapterTwo(
        _ reorder: ReorderRig, _ title: String
    ) async throws -> (outcome: StructuralUndoController.StructuralOpOutcome, editorFirst: Bool) {
        let request = try reorder.request(moving: title, after: "Chapter Two", level: 2, asChildOf: "Chapter Two")
        return await reorder.rig.controller.performSectionReorderDetailed(sections: reorder.rig.editorState.sections, request: request)
    }

    /// What the zoomed editor must hold after a drag made while zoomed into Chapter Two, in either mode: the zoomed text is that chapter
    /// alone (its headings in `titles`, the references of its paragraphs in `refs`), `zoomedBlockRange` is current for the new row order (it
    /// starts at Chapter Two's heading and ends at the heading titled `endTitle`, and the rows between those numbers are exactly the rows
    /// between those two headings), and the Notes are untouched. Returns the ids of the zoomed rows.
    @discardableResult
    private func expectZoomedChapterTwoAfterDrag(
        _ reorder: ReorderRig, titles: [String], refs: [String], endTitle: String, step: String
    ) throws -> [String] {
        let rig = reorder.rig
        let editorState = rig.editorState
        let zoomed = SectionSyncService.stripZoomNotes(from: editorState.content).stripped
        #expect(
            ReorderRig.headingTitles(in: zoomed) == titles && !editorState.content.contains("# Chapter One")
                && !editorState.content.contains("# Chapter Three"),
            "\(step): the zoomed editor must hold only Chapter Two, with its headings \(titles); it holds \(ReorderRig.headingTitles(in: zoomed))")
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: zoomed) == refs,
            "\(step): the zoomed text must read its references \(refs): \(FootnoteSyncService.extractFootnoteRefs(from: zoomed))")

        let rows = try rig.db.fetchBlocks(projectId: rig.pid).sorted { $0.sortOrder < $1.sortOrder }
        let startIndex = try #require(rows.firstIndex { $0.blockType == .heading && $0.textContent == "Chapter Two" })
        let endIndex = try #require(rows.firstIndex { $0.blockType == .heading && $0.textContent == endTitle })
        try #require(endIndex > startIndex, "\(step): '\(endTitle)' does not follow Chapter Two in the rows: \(rows.map(\.textContent))")
        let chapterRows = rows[startIndex..<endIndex].filter { !$0.isNotes && !$0.isBibliography }
        let range = try #require(editorState.zoomedBlockRange, "\(step): the zoom range was dropped")
        #expect(
            range.start == rows[startIndex].sortOrder && range.end == rows[endIndex].sortOrder,
            "\(step): the range \(range) is not Chapter Two's heading \(rows[startIndex].sortOrder) up to '\(endTitle)' \(rows[endIndex].sortOrder)")
        let rangeEnd = range.end ?? .infinity
        let idsInRange = rows.filter { $0.sortOrder >= range.start && $0.sortOrder < rangeEnd && !$0.isNotes && !$0.isBibliography }.map(\.id)
        #expect(idsInRange == chapterRows.map(\.id), "\(step): the rows inside the range are not the zoomed chapter's rows")
        return chapterRows.map(\.id)
    }

    private var zoomDragOriginalNotes: [String] { (1...7).map { "[^\($0)]: Note \($0) text." } }

    // Rich Text. Zoomed into Chapter Two, Section 2.2 is dragged above Section 2.1 (the old path), then Section 2.1 back. After each drag the
    // editor must show only Chapter Two (the pushes of the drag carry only its rows, with no managed ids), and `zoomedBlockRange` must be
    // current. Then the zoomed save the editor makes (`applyZoomedRangeWrite` with the zoomed text) and the zoom out must leave every
    // heading once, in the original order, the seven Notes rows with their text, and the references reading 1..7.
    // Fails on the code before the change at the first check after the first drag: the editor holds the whole book ("# Chapter One").
    @Test("zoomedOldPathDragKeepsEditorZoomedAndRangeCurrent: a sub-section drag while zoomed pushes only that chapter and keeps its range current")
    func zoomedOldPathDragKeepsEditorZoomedAndRangeCurrent() async throws {
        let reorder = try await ReorderRig.make(markdown: Self.zoomDragOriginal)
        let rig = reorder.rig
        let labels = (1...7).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: rig.pid, fullContent: Self.zoomDragOriginal)
        let titlesBefore = try reorder.databaseHeadingTitles()
        try #require(titlesBefore == Self.zoomDragHeadings, "precondition: the book's headings are \(Self.zoomDragHeadings): \(titlesBefore)")
        #expect(try noteFragments(rig.db, rig.pid) == zoomDragOriginalNotes, "precondition: the Notes start in order")

        let chapterTwo = try #require(rig.editorState.sections.first { $0.title == "Chapter Two" })
        await rig.editorState.zoomToSection(chapterTwo.id)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")

        // Section 2.2 above Section 2.1, while zoomed.
        let pushesBeforeFirst = rig.pushes.count
        let first = try await dropBelowChapterTwo(reorder, "Section 2.2")
        #expect(first.outcome == .performed && !first.editorFirst, "set-up: a zoomed drag takes the old path and succeeds: \(first)")
        #expect(rig.editorState.zoomedSectionId == chapterTwo.id, "the drag must leave the zoom as it was")
        let afterFirst = try expectZoomedChapterTwoAfterDrag(
            reorder, titles: ["Chapter Two", "Section 2.2", "Section 2.1"], refs: ["3", "5", "4"], endTitle: "Chapter Three",
            step: "after the first drag")
        let pushes = Array(rig.pushes.dropFirst(pushesBeforeFirst))
        #expect(!pushes.isEmpty, "the drag pushed nothing to the editor")
        for push in pushes {
            #expect(
                !push.blockIds.isEmpty && Set(push.blockIds).isSubset(of: Set(afterFirst)) && push.managedBlockIds.isEmpty
                    && !push.preserveUserBlocks && !push.markdown.contains("# Chapter One") && !push.markdown.contains("# Chapter Three"),
                "the drag's push must carry only Chapter Two's rows (\(afterFirst.count) ids), no managed ids and no Notes of the book: \(push)")
        }
        #expect(pushes.last?.markdown == rig.editorState.content, "the zoomed text the editor holds is not the text the drag pushed")
        #expect(try noteFragments(rig.db, rig.pid) == zoomDragOriginalNotes, "the drag while zoomed changed the Notes")
        // Round 2 (item 5): the drag recorded that both derived-content resyncs it skipped are owed at the zoom-out.
        #expect(rig.editorState.bibliographyResyncOwedAtZoomOut, "the zoomed drag did not owe the bibliography check to the zoom-out")
        #expect(rig.editorState.footnoteRenumberOwedAtZoomOut, "the zoomed drag did not owe the footnote renumber to the zoom-out")

        // Round 2 (T-2): the zoomed save the editor makes after the FIRST drag, before the second one: the zoomed text over the range the
        // first drag recomputed. A stale range would write the chapter over other rows here, and the second drag below would then start
        // from damaged rows. The rows keep the first drag's order, every row once.
        try rig.editorState.applyZoomedRangeWrite(text: rig.editorState.content, db: rig.db, pid: rig.pid)
        let expectedAfterFirstDrag = ["Chapter One", "Chapter Two", "Section 2.2", "Section 2.1", "Chapter Three", "Notes"]
        let titlesAfterFirstSave = try reorder.databaseHeadingTitles()
        #expect(
            titlesAfterFirstSave == expectedAfterFirstDrag,
            "the zoomed save after the first drag wrote over the wrong rows: \(titlesAfterFirstSave)")
        let bookAfterFirstSave = BlockParser.assembleMarkdown(from: BlockParser.assemblySorted(try rig.blocks().filter { !$0.isNotes }))
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: bookAfterFirstSave) == ["1", "2", "3", "5", "4", "6", "7"],
            Comment(rawValue: "the rows after the first save must read every reference once, in the first drag's order: " +
                "\(FootnoteSyncService.extractFootnoteRefs(from: bookAfterFirstSave))"))
        #expect(try noteFragments(rig.db, rig.pid) == zoomDragOriginalNotes, "the zoomed save after the first drag changed the Notes")

        // Section 2.1 back above Section 2.2.
        let pushesBeforeSecond = rig.pushes.count
        let second = try await dropBelowChapterTwo(reorder, "Section 2.1")
        #expect(second.outcome == .performed && !second.editorFirst, "set-up: the second zoomed drag takes the old path and succeeds: \(second)")
        let afterSecond = try expectZoomedChapterTwoAfterDrag(
            reorder, titles: ["Chapter Two", "Section 2.1", "Section 2.2"], refs: ["3", "4", "5"], endTitle: "Chapter Three",
            step: "after the second drag")
        let secondPush = try #require(rig.pushes.dropFirst(pushesBeforeSecond).last, "the second drag pushed nothing to the editor")
        #expect(
            Set(secondPush.blockIds).isSubset(of: Set(afterSecond)) && !secondPush.markdown.contains("# Chapter One")
                && !secondPush.markdown.contains("# Chapter Three"),
            "the second drag's push must carry only Chapter Two's rows: \(secondPush)")

        // The zoomed save the editor makes: the zoomed text over the range. With a range that names the wrong rows it wrote the chapter, or
        // the book, over another chapter.
        try rig.editorState.applyZoomedRangeWrite(text: rig.editorState.content, db: rig.db, pid: rig.pid)
        let titlesAfterSave = try reorder.databaseHeadingTitles()
        #expect(titlesAfterSave == Self.zoomDragHeadings, "the zoomed save wrote over the wrong rows: \(titlesAfterSave)")
        #expect(try noteFragments(rig.db, rig.pid) == zoomDragOriginalNotes, "the zoomed save changed the Notes")

        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        let content = rig.editorState.content
        #expect(
            ReorderRig.headingTitles(in: content) == Self.zoomDragHeadings,
            "after the zoom out every heading must be there once, in order: \(ReorderRig.headingTitles(in: content))")
        let titlesAfterZoomOut = try reorder.databaseHeadingTitles()
        #expect(titlesAfterZoomOut == Self.zoomDragHeadings, "the rows after the zoom out hold the headings \(titlesAfterZoomOut)")
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: content) == labels,
            "the references must read 1...7: \(FootnoteSyncService.extractFootnoteRefs(from: content))")
        let notesAfterZoomOut = try noteFragments(rig.db, rig.pid)
        #expect(notesAfterZoomOut == zoomDragOriginalNotes, "the seven Notes, each with its text, must be there once: \(notesAfterZoomOut)")
    }

    // Markdown mode. The same two drags while zoomed, then the zoomed Markdown save (`saveZoomedMarkdownText`), then the zoom out. Besides
    // the checks above: the page was given the zoomed text (the direct `setContent` push carries Chapter Two only), the Markdown editor's
    // source text is that text, and the per-block writer was told what the page holds (`noteLoaded`: its `loadedText`).
    // Fails on the code before the change at the first check after the first drag (the whole book in `content`, `loadedText` nil).
    @Test("zoomedOldPathDragInMarkdownModeKeepsTheChapterZoomedAndASavedChapterOverItsOwnRows")
    func zoomedOldPathDragInMarkdownModeKeepsTheChapterZoomedAndASavedChapterOverItsOwnRows() async throws {
        let reorder = try await ReorderRig.make(markdown: Self.zoomDragOriginal)
        let rig = reorder.rig
        rig.editorState.editorMode = .source
        let labels = (1...7).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: rig.pid, fullContent: Self.zoomDragOriginal)
        #expect(try noteFragments(rig.db, rig.pid) == zoomDragOriginalNotes, "precondition: the Notes start in order")

        let chapterTwo = try #require(rig.editorState.sections.first { $0.title == "Chapter Two" })
        await rig.editorState.zoomToSection(chapterTwo.id)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")

        for (index, step) in [("Section 2.2", "the first"), ("Section 2.1", "the second")].enumerated() {
            let dropped = try await dropBelowChapterTwo(reorder, step.0)
            #expect(dropped.outcome == .performed && !dropped.editorFirst, "set-up: \(step.1) zoomed drag takes the old path: \(dropped)")
            let titles = index == 0 ? ["Chapter Two", "Section 2.2", "Section 2.1"] : ["Chapter Two", "Section 2.1", "Section 2.2"]
            let refs = index == 0 ? ["3", "5", "4"] : ["3", "4", "5"]
            try expectZoomedChapterTwoAfterDrag(reorder, titles: titles, refs: refs, endTitle: "Chapter Three", step: "after \(step.1) drag")
            let editorState = rig.editorState
            let sourcePush = rig.events.items.last { $0.hasPrefix("js ") && $0.contains("window.FinalFinal.setContent(") }
            #expect(
                sourcePush.map { $0.contains("# Chapter Two") && !$0.contains("# Chapter One") && !$0.contains("# Chapter Three") } == true,
                "\(step.1) drag: the page was not given the zoomed chapter alone: \(sourcePush ?? "no setContent push")")
            #expect(
                !editorState.sourceContent.contains("# Chapter One") && !editorState.sourceContent.contains("# Chapter Three"),
                "\(step.1) drag: the Markdown source text holds more than the zoomed chapter")
            #expect(
                editorState.markdownWriter.loadedText == editorState.sourceContent,
                "\(step.1) drag: the per-block writer was not told what the page holds: \(editorState.markdownWriter.loadedText ?? "nil")")
        }

        // The zoomed Markdown save, bounded: it writes the zoomed text over the recomputed range.
        let saved = FinishedFlag()
        Task { @MainActor in
            await rig.editorState.saveZoomedMarkdownText(projectId: rig.pid)
            saved.finished = true
        }
        let saveEnded = await gateWaitUntil({ saved.finished }, iterations: 2000)
        try #require(saveEnded, "the zoomed Markdown save did not finish in 10 s")
        let titlesAfterSave = try reorder.databaseHeadingTitles()
        #expect(titlesAfterSave == Self.zoomDragHeadings, "the zoomed save wrote over the wrong rows: \(titlesAfterSave)")
        #expect(try noteFragments(rig.db, rig.pid) == zoomDragOriginalNotes, "the zoomed save changed the Notes")

        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        let content = rig.editorState.content
        #expect(
            ReorderRig.headingTitles(in: content) == Self.zoomDragHeadings,
            "after the zoom out every heading must be there once, in order: \(ReorderRig.headingTitles(in: content))")
        let titlesAfterZoomOut = try reorder.databaseHeadingTitles()
        #expect(titlesAfterZoomOut == Self.zoomDragHeadings, "the rows after the zoom out hold the headings \(titlesAfterZoomOut)")
        let notesAfterZoomOut = try noteFragments(rig.db, rig.pid)
        #expect(notesAfterZoomOut == zoomDragOriginalNotes, "the seven Notes, each with its text, must be there once: \(notesAfterZoomOut)")
    }

    // The stored zoom mode is the one the rebuild uses. Zoomed SHALLOW into Chapter Two (its own text up to the very next heading), Section
    // 2.2 is dragged above Section 2.1: the chapter's own paragraph is all the editor shows, and the range ends at the heading that now
    // follows it (Section 2.2), not at Chapter Three as a full zoom's would.
    // Fails on the code before the change (the editor holds the whole book) and on a rebuild that ignores the mode (the sub-sections appear).
    @Test("zoomedOldPathDragKeepsTheShallowZoomShallow")
    func zoomedOldPathDragKeepsTheShallowZoomShallow() async throws {
        let reorder = try await ReorderRig.make(markdown: Self.zoomDragOriginal)
        let rig = reorder.rig
        let chapterTwo = try #require(rig.editorState.sections.first { $0.title == "Chapter Two" })
        await rig.editorState.zoomToSection(chapterTwo.id, mode: .shallow)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")
        #expect(rig.editorState.zoomedMode == .shallow, "the zoom in did not store its mode")

        let pushesBefore = rig.pushes.count
        let dropped = try await dropBelowChapterTwo(reorder, "Section 2.2")
        #expect(dropped.outcome == .performed && !dropped.editorFirst, "set-up: a zoomed drag takes the old path: \(dropped)")

        let ids = try expectZoomedChapterTwoAfterDrag(
            reorder, titles: ["Chapter Two"], refs: ["3"], endTitle: "Section 2.2", step: "after the drag of a shallow zoom")
        #expect(ids.count == 2, "a shallow zoom holds Chapter Two's heading and its paragraph: \(ids.count) rows")
        let push = try #require(rig.pushes.dropFirst(pushesBefore).last, "the drag pushed nothing to the editor")
        #expect(Set(push.blockIds) == Set(ids), "the push must carry exactly the two rows of the shallow zoom: \(push.blockIds)")
        #expect(rig.editorState.zoomedMode == .shallow, "the drag changed the stored mode")

        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        #expect(rig.editorState.zoomedMode == .full, "the zoom out did not put the stored mode back")
        let titlesAfterZoomOut = try reorder.databaseHeadingTitles()
        let expectedAfterDrag = ["Chapter One", "Chapter Two", "Section 2.2", "Section 2.1", "Chapter Three", "Notes"]
        #expect(
            titlesAfterZoomOut == expectedAfterDrag,
            "after the zoom out every heading must be there once, with the drag applied: \(titlesAfterZoomOut)")
        #expect(ReorderRig.headingTitles(in: rig.editorState.content) == expectedAfterDrag, "the editor holds other headings than the rows")
    }

    // MARK: - A waiting footnote burst stands aside while the editor is zoomed (round 2, G3)

    // The zoom-out's own footnote check can arm a 3 s burst (the references differ from the committed ones), and the user's next Cmd-click
    // zooms into another chapter well inside those 3 s. The burst holds the WHOLE book's text and Notes rows; fired while zoomed it renamed
    // the Notes for the whole book while the renumber reached only the zoomed chapter's markers (the others kept their old labels, wrong
    // note text, no self-heal). It must stand aside while zoomed, keep its snapshot, and write after the next zoom-out.
    //
    // The book is the one above (seven footnotes). In Chapter Two the user deletes the marker [^3] and the zoomed save writes it; the
    // zoom-out's step (the function `handleDidZoomOut` calls) arms the burst; the editor zooms into Chapter Three; the deadline then
    // arrives (`startBurstTimer` with a short deadline: the very timer task `fireBurst` runs from, without a 3 s wait, and with no race
    // against how long the zoom-in takes). Every wait below is on a condition, bounded.
    // Fails on the code before the change: the burst fires while zoomed (`testBurstDueDuringStructuralWorkCount` stays 0) and posts the
    // whole-book renumber.
    @Test("aWaitingFootnoteBurstStandsAsideWhileTheEditorIsZoomedAndWritesAfterTheZoomOut")
    func aWaitingFootnoteBurstStandsAsideWhileTheEditorIsZoomedAndWritesAfterTheZoomOut() async throws {
        let reorder = try await ReorderRig.make(markdown: Self.zoomDragOriginal)
        let rig = reorder.rig
        defer {
            rig.footnotes.reset()   // cancels the burst's timer whatever happened
            rig.bibliography.reset()
        }
        let labels = (1...7).map(String.init)
        await rig.footnotes.resyncNow(footnoteRefs: labels, projectId: rig.pid, fullContent: Self.zoomDragOriginal)
        try #require(rig.footnotes.lastKnownRefs == labels, "precondition: 1..7 is committed")
        rig.footnotes.debounceInterval = 30   // the natural deadline never comes during the test; the test brings it
        rig.footnotes.standAsideRecheck = 0.05
        let chapterTwo = try #require(rig.editorState.sections.first { $0.title == "Chapter Two" })
        let chapterThree = try #require(rig.editorState.sections.first { $0.title == "Chapter Three" })

        // In Chapter Two the user deletes the marker [^3] and the zoomed save writes it; then the zoom out, and its derived-content step.
        await rig.editorState.zoomToSection(chapterTwo.id)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")
        let typed = rig.editorState.content.replacingOccurrences(of: "Claim 3 rests on a source[^3].", with: "Claim 3 rests on a source.")
        try #require(typed != rig.editorState.content, "set-up: the zoomed text must hold Chapter Two's marker [^3]")
        rig.editorState.content = typed
        try rig.editorState.applyZoomedRangeWrite(text: typed, db: rig.db, pid: rig.pid)
        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        let survivors = ["1", "2", "4", "5", "6", "7"]
        try #require(
            FootnoteSyncService.extractFootnoteRefs(from: rig.editorState.content) == survivors,
            "set-up: the whole text after the zoom out must read the references without [^3]")
        let resync = rig.editorState.syncDerivedContentAfterZoomOut(
            bibliographyService: rig.bibliography, footnoteService: rig.footnotes, projectId: rig.pid)
        #expect(resync == nil, "set-up: nothing was owed, so the zoom-out makes the ordinary check")
        try #require(rig.footnotes.pendingUpdate?.refs == survivors, "set-up: the zoom-out's check must have armed a burst for the new references")

        // The Cmd-click on Chapter Three comes before the 3 s are over: the editor is zoomed when the deadline arrives.
        await rig.editorState.zoomToSection(chapterThree.id)
        try #require(rig.editorState.zoomedSectionId == chapterThree.id, "set-up: the editor must be zoomed into Chapter Three")
        let log = RenumberLog()
        rig.footnotes.startBurstTimer(deadline: ContinuousClock.now + .milliseconds(50))
        let settled = await gateWaitUntil({
            rig.footnotes.testBurstDueDuringStructuralWorkCount >= 2 || rig.footnotes.pendingUpdate == nil
        }, iterations: 2000)
        _ = await gateWaitUntil({ rig.footnotes.state == .idle }, iterations: 2000)
        #expect(settled, "the burst's deadline was never checked (10 s)")
        #expect(
            rig.footnotes.testBurstDueDuringStructuralWorkCount >= 2,
            Comment(rawValue: "the burst did not stand aside while the editor was zoomed (it fired at once, or was never checked again): checks " +
                "\(rig.footnotes.testBurstDueDuringStructuralWorkCount)"))
        #expect(rig.footnotes.pendingUpdate?.refs == survivors, "the stand-aside must keep the waiting snapshot")
        #expect(log.mappings.filter { $0["4"] == "3" }.isEmpty, "the whole-book renumber was posted to the zoomed editor: \(log.mappings)")
        let notesWhileZoomed = try noteFragments(rig.db, rig.pid)
        #expect(
            notesWhileZoomed == zoomDragOriginalNotes,
            Comment(rawValue: "the Notes rows were changed while the editor was zoomed: \(notesWhileZoomed)"))

        // The rig has no page, so `zoomOut()` below waits its whole acknowledgement timeout (1 s) after the zoom is already off. With the
        // 0.05 s re-check the waiting burst would fire INSIDE that wait, write the renumber, and the zoom-out's own check below would then
        // read the rig's never-renumbered text and be taken for a Cmd-Z. So the burst is parked first: one more check while still zoomed
        // (the timer armed above fires once more), which re-arms it 30 s out; the zoom-out's check then finds a live timer and only
        // replaces the snapshot, and the deadline is brought forward by hand after the zoom out, as it was brought forward above.
        // (`standAsideRecheck` is a property of this rig's own service, so nothing leaks into other tests.)
        rig.footnotes.standAsideRecheck = 30
        let dueBeforePark = rig.footnotes.testBurstDueDuringStructuralWorkCount
        let parked = await gateWaitUntil({ rig.footnotes.testBurstDueDuringStructuralWorkCount > dueBeforePark }, iterations: 2000)
        try #require(parked, "set-up: the waiting burst was never checked once more while zoomed (10 s)")

        // The next zoom-out replaces the snapshot with the whole text and the burst then writes: the references and the Notes agree.
        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the second zoom out must have completed")
        rig.editorState.syncDerivedContentAfterZoomOut(
            bibliographyService: rig.bibliography, footnoteService: rig.footnotes, projectId: rig.pid)
        rig.footnotes.startBurstTimer(deadline: ContinuousClock.now + .milliseconds(50))
        let wrote = await gateWaitUntil({
            rig.footnotes.pendingUpdate == nil && rig.footnotes.state == .idle && log.mappings.contains { $0["4"] == "3" }
        }, iterations: 2000)
        try #require(wrote, "the burst never wrote after the zoom out (10 s)")
        let mapping = try #require(log.mappings.last { $0["4"] == "3" }, "no renumber was posted after the zoom out")
        let renamed = EditorFirstFootnoteLifecycleTests.applyRenumbering(rig.editorState.content, mapping: mapping)
        #expect(
            FootnoteSyncService.extractFootnoteRefs(from: renamed) == (1...6).map(String.init),
            "after the posted renumber the references must read 1...6")
        let notesFinal = try noteFragments(rig.db, rig.pid)
        #expect(
            notesFinal == [
                "[^1]: Note 1 text.", "[^2]: Note 2 text.", "[^3]: Note 4 text.", "[^4]: Note 5 text.", "[^5]: Note 6 text.", "[^6]: Note 7 text."
            ],
            Comment(rawValue: "the Notes must hold the six survivors in reading order with their own text: \(notesFinal)"))
    }
}
