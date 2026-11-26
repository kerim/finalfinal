//
//  FootnoteRebuildMergeCheckTests.swift
//  final finalTests
//
//  Tier 1: Silent Killers
//  t-ba597502 (fix B, redesigned as a narrow blacklist): which text may the footnote check trust? A Notes or Bibliography rebuild hands a
//  merged text to `content`; the check of it must not start an undo restore of the old numbering or schedule a renumber, unless the page
//  reported something Swift refused while the rebuild ran. Moved out of FootnoteUndoCheckpointTests.swift (SwiftLint's file-length limit);
//  the checkpoint mechanics themselves are tested there.
//

import SwiftUI
import Testing
import Foundation
@testable import final_final

/// One footnote, the shapes `FootnoteUndoCheckpointTests` uses (U-F2).
private enum RebuildDoc {
    static let single = "# A\n\nBody text[^1] end.\n\n# Notes\n\n[^1]: Kept definition."
    static let singleDeleted = "# A\n\nBody text end.\n\n# Notes\n\n[^1]: Kept definition."
    /// After the removal push the editor has no Notes; undo puts the marker back into the body.
    static let singleUndone = "# A\n\nBody text[^1] end."
}

private func notesRows(_ db: ProjectDatabase) throws -> [Block] {
    try TestFixtureFactory.fetchBlocks(from: db).filter(\.isNotes)
}

private func definitionFragments(_ db: ProjectDatabase) throws -> [String] {
    try notesRows(db).filter { $0.blockType == .paragraph }.map(\.markdownFragment)
}

// MARK: - A rebuild's stale text is not an undo (t-ba597502, reproducer R3)
//
// A deleting write records a checkpoint whose LAST state is the document the write was computed from: the references and body the
// editor held BEFORE it renumbered (old labels). A Notes or Bibliography rebuild can hand `checkAndUpdateFootnotes` that same pre-renumber
// text a moment later, although the editor no longer shows it (it has renumbered, so it reads 1..N): the service took the match for the
// user's Cmd-Z and started a restore of the old numbering underneath an editor that already shows the new one (about a 12 ms window in
// the real app; Notes rows blank or shifted).
//
// Fix B (a narrow blacklist, after two rejected designs): the places where Swift assigns a rebuild's merged text to `content` mark it
// (`EditorViewState.markRebuildMerge`), and `ContentSyncObserverHost.handleContentChange` skips the footnote check of exactly that text
// unless the page reported something Swift refused while the rebuild ran (`pageReportDroppedSinceAccepted`, set where the coordinator refuses
// a report): then the merge is the only text that carries that edit and is checked as before. Every other text (a fresh open, the editor's
// own report) is checked as it always was. The suites below drive the REAL handler, the real services and EditorViewState, and, for the
// refused report, the real Milkdown coordinator. The coordinator's `onContentChange` closures in ContentView are inline in a SwiftUI view
// body, which a unit test cannot build; their bodies are `EditorViewState.richTextReportAccepted` and `.sourceReportAccepted`, which the
// rigs below call and the last suite tests. The `onContentPushDropped` closures are one call, `notePageReportDropped`, which the rigs make
// as well. That the closures call these (one line each) is what no unit test can see: the VM tests assert the effect.

private enum StaleRebuildDoc {
    static func body(_ labels: [Int]) -> String {
        "# A\n\n" + labels.map { "Claim \($0) rests on a source[^\($0)]." }.joined(separator: "\n\n")
    }

    static func notes(_ labels: [Int]) -> String {
        "# Notes\n\n" + labels.map { "[^\($0)]: Note \($0) text." }.joined(separator: "\n\n")
    }

    /// Nine footnotes, every reference in the body and a definition for each.
    static let original = body(Array(1...9)) + "\n\n" + notes(Array(1...9))
    /// The paragraph holding [^5] is deleted. The text still carries the OLD labels (the editor has not renumbered yet).
    static let deletedRefs = [1, 2, 3, 4, 6, 7, 8, 9]
    static let deletedBeforeRenumber = body(deletedRefs) + "\n\n" + notes(Array(1...9))
}

/// The `.renumberFootnotes` notifications posted while it is alive (same recorder as ReorderFootnoteSettleTests keeps private).
private final class StaleRebuildRenumberLog: @unchecked Sendable {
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

/// The rig for the footnote-check rule of `ContentSyncObserverHost.handleContentChange` (t-ba597502): the REAL services over a real project
/// database (the footnote service has no system writer, so its writes are the direct ones), a real `EditorViewState` and the REAL handler.
@MainActor
private struct MergeRig {
    let db: ProjectDatabase
    let projectId: String
    let editorState: EditorViewState
    let footnoteSync: FootnoteSyncService
    let services: ContentSyncServices

    init(content: String) throws {
        let db = try TestFixtureFactory.createTemporary(content: content)
        let projectId = try TestFixtureFactory.getProjectId(from: db)
        let footnoteSync = FootnoteSyncService()
        footnoteSync.configure(database: db, projectId: projectId)
        let editorState = EditorViewState()
        editorState.projectDatabase = db
        editorState.currentProjectId = projectId
        self.db = db
        self.projectId = projectId
        self.footnoteSync = footnoteSync
        self.editorState = editorState
        services = ContentSyncServices(
            sectionSync: SectionSyncService(), annotationSync: AnnotationSyncService(), bibliographySync: BibliographySyncService(),
            footnoteSync: footnoteSync, autoBackup: AutoBackupService(), documentManager: DocumentManager.shared, scanMemo: MarkdownScanMemo())
    }

    /// `editorState.content` changed to `text`: the real content observer. The handler reads the project from `DocumentManager`'s process-wide
    /// singleton, so it is pointed at this fixture for the one synchronous call and put back before anything can suspend.
    func handle(_ text: String) {
        let manager = DocumentManager.shared
        let priorDatabase = manager.projectDatabase
        let priorProjectId = manager.projectId
        manager.projectDatabase = db
        manager.projectId = projectId
        defer {
            manager.projectDatabase = priorDatabase
            manager.projectId = priorProjectId
        }
        ContentSyncObserverHost<EmptyView>.handleContentChange(text, editorState: editorState, services: services)
    }

    /// The first write of a session commits `["1"]`, the document is recorded, then the only reference is deleted and the debounce "fires":
    /// the Notes rows are gone and one checkpoint holds the text (as `FootnoteUndoCheckpointTests.serviceAfterDelete`).
    func deleteTheOnlyFootnote() async throws {
        footnoteSync.checkAndUpdateFootnotes(footnoteRefs: ["1"], projectId: projectId, fullContent: RebuildDoc.single)
        await footnoteSync.flushPendingSync()
        footnoteSync.checkAndUpdateFootnotes(footnoteRefs: ["1"], projectId: projectId, fullContent: RebuildDoc.single)
        footnoteSync.checkAndUpdateFootnotes(footnoteRefs: [], projectId: projectId, fullContent: RebuildDoc.singleDeleted)
        await footnoteSync.flushPendingSync()
        #expect(try notesRows(db).isEmpty, "the removal must have run (test setup)")
        #expect(footnoteSync.undoCheckpoints.count == 1, "the applied removal must have recorded one checkpoint (test setup)")
    }
}

@Suite("Footnote undo checkpoint — a rebuild's merged text (t-ba597502, fix B as a narrow blacklist)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct FootnoteStaleRebuildCheckpointTests {

    /// Nine footnotes; [^5] deleted and its write applied (the survivors are [1..8] in the table); the editor has renumbered to 1..8.
    private func rigAfterNineFootnoteDelete() async throws -> (rig: MergeRig, expected: [String]) {
        let rig = try MergeRig(content: StaleRebuildDoc.original)
        let service = rig.footnoteSync
        // The open-time write: [1..9] committed and the content recorded as last seen with them.
        await service.resyncNow(footnoteRefs: (1...9).map(String.init), projectId: rig.projectId, fullContent: StaleRebuildDoc.original)
        #expect(service.lastKnownRefs == (1...9).map(String.init), "precondition: [1..9] is committed")
        // The delete's own write: [^5] goes, [^6]..[^9] become [^5]..[^8]. It records the checkpoint whose last state is the pre-renumber text.
        await service.resyncNow(
            footnoteRefs: StaleRebuildDoc.deletedRefs.map(String.init), projectId: rig.projectId,
            fullContent: StaleRebuildDoc.deletedBeforeRenumber)
        #expect(service.lastKnownRefs == (1...8).map(String.init), "precondition: the delete committed [1..8]")
        #expect(service.undoCheckpoints.count == 1, "precondition: the deleting write recorded one checkpoint")
        let expected = (1...8).map { label -> String in
            let oldLabel = label < 5 ? label : label + 1
            return "[^\(label)]: Note \(oldLabel) text."
        }
        let before = try definitionFragments(rig.db)
        #expect(before == expected, "precondition: the table holds the survivors renumbered with their own text: \(before)")
        return (rig, expected)
    }

    // MARK: - R3: the stale merge

    @Test("""
        R3: after a delete of [^5] (nine footnotes, the survivors renumbered to 1..8), a rebuild's merged text that still reads the \
        PRE-renumber references (nothing was refused in its window) starts no restore, schedules nothing, posts no renumber and leaves \
        every Notes row with its text
        """)
    func staleRebuildMergeDoesNotRestoreOrSchedule() async throws {
        let (rig, expected) = try await rigAfterNineFootnoteDelete()
        let service = rig.footnoteSync
        let log = StaleRebuildRenumberLog()

        // The rebuild read the database before the editor renumbered, pushed it with the editor's own blocks merged in and handed the merge
        // to `content`: the text reads [1,2,3,4,6,7,8,9] although the editor reads 1..8.
        rig.editorState.markRebuildMerge(StaleRebuildDoc.deletedBeforeRenumber)
        rig.handle(StaleRebuildDoc.deletedBeforeRenumber)

        #expect(
            service.inFlightCount == 0,
            Comment(rawValue: "a restore of the old numbering was started for a rebuild's stale merge (an undo it never was): " +
                "inFlightCount \(service.inFlightCount)"))
        #expect(service.pendingUpdate == nil, "a burst was scheduled from the stale merge's references (it would renumber an editor in order)")

        // Whatever was scheduled (nothing) fires now. No renumber from the stale references, and the Notes stay as the delete left them.
        await service.flushPendingSync()
        #expect(
            log.mappings.filter { $0["6"] == "5" }.isEmpty,
            "the editor was told to renumber again from references read before its own renumber: \(log.mappings)")
        let after = try definitionFragments(rig.db)
        #expect(after == expected, "the Notes rows changed after a stale merge; they must keep their text: \(after)")
        #expect(!after.contains { $0.hasSuffix(": ") }, "a Notes row went blank: \(after)")
    }

    // MARK: - F1: a fresh open

    @Test("""
        F1: a text that is no rebuild's merge (a fresh open: nothing marked, the editor has sent nothing yet) whose references differ from \
        the service's gets its ordinary check, so a burst is scheduled
        """)
    func freshOpenSchedulesBurst() throws {
        let rig = try MergeRig(content: RebuildDoc.single)
        #expect(rig.editorState.lastEditorSentContent == nil && rig.editorState.rebuildMerge == nil, "precondition: nothing marked or sent")
        #expect(rig.footnoteSync.lastKnownRefs.isEmpty, "precondition: the service has committed nothing")

        rig.handle(RebuildDoc.single)

        #expect(rig.footnoteSync.pendingUpdate != nil, "a fresh open's references were not checked: no burst is waiting")
        rig.footnoteSync.reset()   // cancels the burst's timer
    }

    // MARK: - F2: a page report refused in a rebuild's window

    /// The Milkdown coordinator with the wiring ContentView gives it: an accepted report goes to `noteEditorReport`, a refused one to
    /// `notePageReportDropped`. `record` stands for `editorState.content`'s binding and the reset flag.
    private final class CoordinatorRecord {
        var bound = ""
        var resetting = false
    }

    private func makeCoordinator(
        _ record: CoordinatorRecord, editorState: EditorViewState, contentState: EditorContentState
    ) -> MilkdownEditor.Coordinator {
        let coordinator = MilkdownEditor.Coordinator(
            content: Binding(get: { record.bound }, set: { record.bound = $0 }),
            cursorPositionToRestore: .constant(nil),
            scrollToOffset: .constant(nil),
            scrollToBlockId: .constant(nil),
            isResettingContent: Binding(get: { record.resetting }, set: { record.resetting = $0 }),
            contentState: contentState,
            onContentChange: { text, wasUndo in editorState.richTextReportAccepted(text, wasUndo: wasUndo) },
            onStatsChange: { _, _ in },
            onSectionChange: { _ in },
            onCursorPositionSaved: { _ in },
            onContentAcknowledged: nil,
            onWebViewReady: nil,
            windowToken: editorState.windowToken)
        coordinator.isEditorReady = true
        coordinator.onContentPushDropped = { editorState.notePageReportDropped() }
        return coordinator
    }

    @Test("""
        F2: the user presses Cmd-Z on a deleted footnote marker while a Notes rebuild runs: the page's report is refused by the coordinator \
        (content state busy) and flagged, the rebuild's merge carries the restored marker, and its check still starts the restore: the \
        Notes row gets its text back
        """)
    func editorReportInRebuildWindowStillRestores() async throws {
        let rig = try MergeRig(content: RebuildDoc.single)
        try await rig.deleteTheOnlyFootnote()
        let record = CoordinatorRecord()
        let coordinator = makeCoordinator(record, editorState: rig.editorState, contentState: .bibliographyUpdate)

        // Cmd-Z: the page reports the document with the marker back; the Notes rebuild is running, so the coordinator refuses it.
        coordinator.handleContentPush(RebuildDoc.singleUndone)
        #expect(record.bound.isEmpty, "premise: the refused report must not have reached `content`")
        #expect(rig.editorState.pageReportDroppedSinceAccepted, "a refused report was not recorded: the merge's check would be skipped")
        #expect(rig.editorState.lastEditorSentContent == nil, "a refused report must not count as the editor's accepted one")

        // The rebuild's merge keeps the editor's live user blocks (the marker is back) and is assigned to `content` once the state is idle.
        rig.editorState.markRebuildMerge(RebuildDoc.singleUndone)
        rig.handle(RebuildDoc.singleUndone)
        #expect(rig.footnoteSync.pendingUpdate == nil, "an undo restores directly; it must not wait on the debounce")
        await rig.footnoteSync.flushPendingSync()   // waits for the restore in flight

        let definitions = try definitionFragments(rig.db)
        #expect(
            definitions.contains { $0.hasPrefix("[^1]:") && $0.contains("Kept definition.") },
            "the merge carrying the page's Cmd-Z was not checked, so the note stayed blank; got \(definitions)")
        #expect(!rig.editorState.pageReportDroppedSinceAccepted, "the merge's check accounts for the refused report; the flag must be consumed")
    }

    @Test("""
        F2 through the 200 ms grace branch: the page's Cmd-Z report comes right after a push Swift made, while the content state is IDLE (so \
        neither busy-state refusal applies): the coordinator's grace period drops it and must flag it, so the rebuild's merge that carries \
        the restored marker is checked and the Notes row gets its text back
        """)
    func reportDroppedByTheGraceBranchStillRestores() async throws {
        let rig = try MergeRig(content: RebuildDoc.single)
        try await rig.deleteTheOnlyFootnote()
        let record = CoordinatorRecord()
        let coordinator = makeCoordinator(record, editorState: rig.editorState, contentState: .idle)
        coordinator.lastPushTime = Date()   // Swift pushed a moment ago: inside the 200 ms grace

        coordinator.handleContentPush(RebuildDoc.singleUndone)
        #expect(record.bound.isEmpty, "premise: the grace period must have dropped the report before it reached `content`")
        #expect(
            rig.editorState.pageReportDroppedSinceAccepted,
            "the report dropped by the grace branch was not recorded: the merge's check would be skipped")
        #expect(rig.editorState.lastEditorSentContent == nil, "a dropped report must not count as the editor's accepted one")

        rig.editorState.markRebuildMerge(RebuildDoc.singleUndone)
        rig.handle(RebuildDoc.singleUndone)
        await rig.footnoteSync.flushPendingSync()   // waits for the restore in flight

        let definitions = try definitionFragments(rig.db)
        #expect(
            definitions.contains { $0.hasPrefix("[^1]:") && $0.contains("Kept definition.") },
            "the merge carrying the page's Cmd-Z was not checked, so the note stayed blank; got \(definitions)")
    }

    @Test("A report inside the grace period that equals the text Swift pushed is an echo, not a dropped edit: no flag")
    func graceEchoOfThePushedTextSetsNoFlag() {
        let editorState = EditorViewState()
        let record = CoordinatorRecord()
        let coordinator = makeCoordinator(record, editorState: editorState, contentState: .idle)
        coordinator.lastPushTime = Date()
        coordinator.lastPushedContent = "what Swift just pushed"

        coordinator.handleContentPush("what Swift just pushed")

        #expect(!editorState.pageReportDroppedSinceAccepted, "an echo of the pushed text inside the grace period set the flag")
    }

    @Test("""
        Control of F2: the same Cmd-Z, but the page reported nothing that was refused: the merge is the stale kind, its check is skipped \
        and no restore starts
        """)
    func sameMergeWithNothingRefusedIsSkipped() async throws {
        let rig = try MergeRig(content: RebuildDoc.single)
        try await rig.deleteTheOnlyFootnote()
        #expect(!rig.editorState.pageReportDroppedSinceAccepted, "precondition: nothing was refused")

        rig.editorState.markRebuildMerge(RebuildDoc.singleUndone)
        rig.handle(RebuildDoc.singleUndone)
        await rig.footnoteSync.flushPendingSync()

        #expect(try notesRows(rig.db).isEmpty, "a restore started from a merge nothing refused was in the window of")
        #expect(rig.footnoteSync.pendingUpdate == nil)
    }

    // MARK: - Wiring

    @Test("""
        Coordinator wiring: a report refused while the content state is busy or while the editor content is being reset sets the flag; an \
        echo of the text Swift holds does not; an accepted report clears it and is recorded as the editor's own text
        """)
    func refusedReportSetsTheFlagAndAnAcceptedOneClearsIt() {
        let editorState = EditorViewState()
        let record = CoordinatorRecord()
        let coordinator = makeCoordinator(record, editorState: editorState, contentState: .bibliographyUpdate)

        coordinator.handleContentPush("typed while the state is busy")
        #expect(editorState.pageReportDroppedSinceAccepted, "a report refused for a busy content state set no flag")

        coordinator.contentState = .idle
        coordinator.lastPushTime = .distantPast
        coordinator.handleContentPush("typed when nothing blocks it")
        #expect(record.bound == "typed when nothing blocks it", "premise: the idle report was accepted")
        #expect(editorState.lastEditorSentContent == "typed when nothing blocks it", "the accepted report was not recorded")
        #expect(!editorState.pageReportDroppedSinceAccepted, "an accepted report must clear the flag")

        coordinator.contentState = .bibliographyUpdate
        coordinator.handleContentPush("typed when nothing blocks it")   // an echo of what Swift holds
        #expect(!editorState.pageReportDroppedSinceAccepted, "an echo of the text Swift holds is no dropped edit")

        coordinator.contentState = .idle
        record.resetting = true
        coordinator.handleContentPush("typed during a content reset")
        #expect(editorState.pageReportDroppedSinceAccepted, "a report refused during a content reset set no flag")
    }

    @Test("The marker is used once: the merge's check is skipped, the next text equal to it (the editor pushing it later) is checked normally")
    func markerIsUsedOnce() throws {
        let rig = try MergeRig(content: RebuildDoc.single)
        rig.editorState.markRebuildMerge(RebuildDoc.single)

        rig.handle(RebuildDoc.single)
        #expect(rig.footnoteSync.pendingUpdate == nil, "premise: the merge's own check was skipped")
        #expect(rig.editorState.rebuildMerge == nil, "the marker was not cleared by the call that used it")

        rig.handle(RebuildDoc.single)   // the editor later sends the very same text
        #expect(rig.footnoteSync.pendingUpdate != nil, "a later editor push identical to the old merge's text was skipped like the merge")
        rig.footnoteSync.reset()
    }

    @Test("The marker is cleared even when the call that takes it is ignored (content state busy), so it cannot explain a later text")
    func markerIsClearedEvenWhenTheCallIsIgnored() throws {
        let rig = try MergeRig(content: RebuildDoc.single)
        rig.editorState.markRebuildMerge(RebuildDoc.single)
        rig.editorState.contentState = .bibliographyUpdate

        rig.handle(RebuildDoc.single)
        #expect(rig.editorState.rebuildMerge == nil, "an ignored call left the marker standing")

        rig.editorState.contentState = .idle
        rig.handle(RebuildDoc.single)
        #expect(rig.footnoteSync.pendingUpdate != nil, "the text was skipped by a marker an earlier, ignored call should have used up")
        rig.footnoteSync.reset()
    }

    @Test("""
        resetForProjectSwitch clears the editor's last report, a standing marker, a refused report and the owed bibliography resync and \
        footnote renumber
        """)
    func projectSwitchClearsTheFields() {
        let editorState = EditorViewState()
        editorState.noteEditorReport("the old project's text")
        editorState.markRebuildMerge("the old project's merge")
        editorState.notePageReportDropped()
        editorState.bibliographyResyncOwedAtZoomOut = true
        editorState.footnoteRenumberOwedAtZoomOut = true

        editorState.resetForProjectSwitch()

        #expect(editorState.lastEditorSentContent == nil, "the editor's last report survived the project switch")
        #expect(editorState.rebuildMerge == nil, "a marker survived the project switch")
        #expect(!editorState.pageReportDroppedSinceAccepted, "a refused report survived the project switch")
        #expect(!editorState.bibliographyResyncOwedAtZoomOut, "an owed bibliography resync survived the project switch")
        #expect(!editorState.footnoteRenumberOwedAtZoomOut, "an owed footnote renumber survived the project switch")
    }
}

// MARK: - The bodies of ContentView's two onContentChange closures (round 2, item 6)

@Suite("The editors' accepted-report closure bodies (t-ba597502)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct AcceptedReportClosureBodyTests {

    @Test("Rich Text: an accepted report is recorded as the editor's own and forgets a refused one; `content` is not assigned here")
    func richTextReportIsRecordedAndForgetsARefusedOne() {
        let editorState = EditorViewState()
        editorState.content = "what the coordinator's binding already holds"
        editorState.notePageReportDropped()

        editorState.richTextReportAccepted("the page's text", wasUndo: false)

        #expect(editorState.lastEditorSentContent == "the page's text", "the report was not recorded")
        #expect(!editorState.pageReportDroppedSinceAccepted, "an accepted report must forget a refused one")
        #expect(
            editorState.content == "what the coordinator's binding already holds",
            "the Rich Text closure must not assign `content`: the coordinator did")
    }

    @Test("Markdown: the report is assigned to `content`, recorded as the editor's own, and forgets a refused one")
    func sourceReportIsAssignedRecordedAndForgetsARefusedOne() {
        let editorState = EditorViewState()
        editorState.notePageReportDropped()

        editorState.sourceReportAccepted("the stripped text", wasUndo: false)

        #expect(editorState.content == "the stripped text", "`content` did not take the report")
        #expect(editorState.lastEditorSentContent == "the stripped text", "the report was not recorded")
        #expect(!editorState.pageReportDroppedSinceAccepted, "an accepted report must forget a refused one")
    }

    @Test("An undo's report in either editor makes the suppression token for its text; a later different report drops the token")
    func undoReportMakesTheTokenAndALaterEditDropsIt() {
        for rich in [true, false] {
            let editorState = EditorViewState()
            let mode = rich ? "Rich Text" : "Markdown"
            func report(_ text: String, undo: Bool) {
                if rich { editorState.richTextReportAccepted(text, wasUndo: undo) } else { editorState.sourceReportAccepted(text, wasUndo: undo) }
            }

            report("undone text", undo: true)
            #expect(editorState.reconcileSuppression?.contentHash == "undone text".hashValue, "\(mode): an undo's report made no token for its text")

            report("undone text", undo: false)   // the same text again, not an undo: the token stays
            #expect(editorState.reconcileSuppression?.contentHash == "undone text".hashValue, "\(mode): a report of the same text dropped the token")

            report("typed afterwards", undo: false)
            #expect(editorState.reconcileSuppression == nil, "\(mode): a different, non-undo report left a stale token")
        }
    }
}
