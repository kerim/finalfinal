//
//  ZoomOutBibliographyResyncTests.swift
//  final finalTests
//
//  t-8dc76a0b (fix A3, review F3): a section drag made while the editor is zoomed skips its derived-content resync
//  (`StructuralUndoController.forceResyncDerivedContent` returns before both resyncs while zoomed, because the zoomed text is only a section
//  plus a small Notes list). The footnote renumber is picked up by the zoom-out completion's check of the whole text. The bibliography is
//  not: `BibliographySyncService.checkAndUpdateBibliography` skips when the citekey SET is unchanged, and a drag moves citations to a new
//  ORDER without changing which keys there are, so a numeric-style bibliography (numbered by citation order) would keep the old order.
//
//  The drag sets `editorState.bibliographyResyncOwedAtZoomOut`; the zoom-out completion (`handleDidZoomOut`) asks
//  `EditorViewState.checkBibliographyAfterZoomOut`, which forces the check past the set gate when the flag is owed and consumes it.
//

import Testing
import Foundation
@testable import final_final

@Suite("Zoom-out bibliography check after a zoomed section drag (t-8dc76a0b, F3)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ZoomOutBibliographyResyncTests {

    /// The whole document after the drag: the same two citekeys as before, in the other order.
    private static let reordered = "First cites [@beta2021] and then [@alpha2020]."

    private func makeService() -> BibliographySyncService {
        let service = BibliographySyncService()
        service.testSeedLastKnownCitekeys(["alpha2020", "beta2021"])   // what the last write committed (before the drag)
        return service
    }

    @Test("Premise: the citekey SET gate sees no change when a drag only reorders the citations")
    func setGateSkipsAPureReorder() {
        let service = makeService()
        let citekeys = BibliographySyncService.extractCitekeys(from: Self.reordered)
        #expect(citekeys == ["beta2021", "alpha2020"], "premise: the document reads the citations in the new order")

        service.checkAndUpdateBibliography(currentCitekeys: citekeys, projectId: "p")

        #expect(!service.testHasPendingUpdate, "premise: the set is unchanged, so the plain check schedules nothing")
    }

    @Test("A zoom-out that owes a bibliography resync forces the check past the citekey set gate and consumes the flag")
    func owedResyncIsForcedAtZoomOut() {
        let service = makeService()
        let editorState = EditorViewState()
        editorState.content = Self.reordered
        editorState.bibliographyResyncOwedAtZoomOut = true

        editorState.checkBibliographyAfterZoomOut(service: service, projectId: "p")

        #expect(service.testHasPendingUpdate, "the zoom-out scheduled no bibliography update for the drag: a numeric style keeps the old order")
        #expect(!editorState.bibliographyResyncOwedAtZoomOut, "the owed flag must be consumed by the zoom-out that served it")
        service.reset()   // cancels the debounce timer
    }

    @Test("A zoom-out that owes nothing keeps the plain check: an unchanged citekey set schedules nothing")
    func nothingOwedKeepsThePlainCheck() {
        let service = makeService()
        let editorState = EditorViewState()
        editorState.content = Self.reordered

        editorState.checkBibliographyAfterZoomOut(service: service, projectId: "p")

        #expect(!service.testHasPendingUpdate, "a zoom-out that owed nothing forced a bibliography update")
        #expect(!editorState.bibliographyResyncOwedAtZoomOut)
    }

    @Test("The forced check is single-use: the zoom-out after the next one is a plain check again")
    func forcedCheckIsSingleUse() {
        let service = makeService()
        let editorState = EditorViewState()
        editorState.content = Self.reordered
        editorState.bibliographyResyncOwedAtZoomOut = true
        editorState.checkBibliographyAfterZoomOut(service: service, projectId: "p")
        service.reset()
        service.testSeedLastKnownCitekeys(["alpha2020", "beta2021"])

        editorState.checkBibliographyAfterZoomOut(service: service, projectId: "p")

        #expect(!service.testHasPendingUpdate, "the owed flag forced a second zoom-out as well")
    }
}

// MARK: - The whole zoom-out step: `EditorViewState.syncDerivedContentAfterZoomOut` (round 2, G4 and item 5)
//
// `ContentView.handleDidZoomOut` calls it with the real services as the last step of a zoom-out. A section drag made while zoomed sets two
// flags (`StructuralUndoController.forceResyncDerivedContent`'s zoomed branch; ReorderFootnoteSettleTests asserts both are set); the step
// must consume BOTH: the bibliography check is forced, and the footnotes are renumbered AT ONCE (not after the 3 s burst the ordinary check
// waits for). That `handleDidZoomOut` calls the function is one line in a SwiftUI view that a unit test cannot build: the VM test asserts
// the markers are in order right after the zoom-out.

@Suite("Zoom-out step after a zoomed section drag (round 2)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ZoomOutDerivedContentStepTests {

    /// Two footnotes in reading order, as the service last committed them.
    private static let committed = "# A\n\nFirst claim[^1] and second claim[^2].\n\n# Notes\n\n[^1]: One.\n\n[^2]: Two."
    /// The whole text after a drag put the second claim first: the references read 2, 1.
    private static let dragged = "# A\n\nSecond claim[^2] and first claim[^1].\n\n# Notes\n\n[^1]: One.\n\n[^2]: Two."

    private struct Rig {
        let db: ProjectDatabase
        let projectId: String
        let footnotes: FootnoteSyncService
        let bibliography: BibliographySyncService
        let editorState: EditorViewState
    }

    /// The footnote service has committed 1, 2; the editor state holds the dragged text; the bibliography service last committed two keys.
    private func makeRig() async throws -> Rig {
        let db = try TestFixtureFactory.createTemporary(content: Self.committed)
        let projectId = try TestFixtureFactory.getProjectId(from: db)
        let footnotes = FootnoteSyncService()
        footnotes.configure(database: db, projectId: projectId)
        await footnotes.resyncNow(footnoteRefs: ["1", "2"], projectId: projectId, fullContent: Self.committed)
        #expect(footnotes.lastKnownRefs == ["1", "2"], "precondition: 1, 2 is committed")
        let bibliography = BibliographySyncService()
        bibliography.testSeedLastKnownCitekeys([])
        let editorState = EditorViewState()
        editorState.content = Self.dragged
        return Rig(db: db, projectId: projectId, footnotes: footnotes, bibliography: bibliography, editorState: editorState)
    }

    private func definitions(_ db: ProjectDatabase) throws -> [String] {
        try TestFixtureFactory.fetchBlocks(from: db).filter { $0.isNotes && $0.blockType == .paragraph }.map(\.markdownFragment)
    }

    @Test("""
        A zoom-out after a zoomed drag (both flags owed) forces the bibliography check, renumbers the footnotes at once (no burst left \
        waiting, the Notes rows follow the text) and consumes both flags
        """)
    func theZoomOutConsumesBothOwedFlags() async throws {
        let rig = try await makeRig()
        defer { rig.bibliography.reset() }   // cancels the forced check's timer
        #expect(try definitions(rig.db) == ["[^1]: One.", "[^2]: Two."], "precondition: the Notes start in order")
        rig.editorState.bibliographyResyncOwedAtZoomOut = true
        rig.editorState.footnoteRenumberOwedAtZoomOut = true

        let resync = rig.editorState.syncDerivedContentAfterZoomOut(
            bibliographyService: rig.bibliography, footnoteService: rig.footnotes, projectId: rig.projectId)

        #expect(resync != nil, "the zoom-out took the ordinary footnote check: the drag's owed renumber was not run")
        if let resync { await resync.value }
        #expect(rig.footnotes.pendingUpdate == nil, "a burst is waiting: the renumber was left to the 3 s timer")
        #expect(
            try definitions(rig.db) == ["[^1]: Two.", "[^2]: One."],
            "the Notes rows were not put in the text's new order by the zoom-out's own resync")
        #expect(rig.bibliography.testHasPendingUpdate, "the owed bibliography check was not forced")
        #expect(!rig.editorState.bibliographyResyncOwedAtZoomOut, "the bibliography flag was not consumed")
        #expect(!rig.editorState.footnoteRenumberOwedAtZoomOut, "the footnote flag was not consumed")
    }

    @Test("A zoom-out that owes nothing makes the ordinary footnote check: a burst is scheduled for the differing references, no write yet")
    func theZoomOutThatOwesNothingMakesTheOrdinaryCheck() async throws {
        let rig = try await makeRig()
        defer {
            rig.footnotes.reset()   // cancels the burst's timer
            rig.bibliography.reset()
        }

        let resync = rig.editorState.syncDerivedContentAfterZoomOut(
            bibliographyService: rig.bibliography, footnoteService: rig.footnotes, projectId: rig.projectId)

        #expect(resync == nil, "a resync was started although the zoom-out owed none")
        #expect(rig.footnotes.pendingUpdate != nil, "the ordinary check scheduled no burst for the references that differ from the committed ones")
        #expect(try definitions(rig.db) == ["[^1]: One.", "[^2]: Two."], "the ordinary check wrote at once instead of waiting for its burst")
        #expect(!rig.bibliography.testHasPendingUpdate, "a zoom-out that owed nothing forced a bibliography check")
    }

    @Test("The owed renumber is single-use: the next zoom-out makes the ordinary check")
    func theOwedRenumberIsSingleUse() async throws {
        let rig = try await makeRig()
        defer {
            rig.footnotes.reset()
            rig.bibliography.reset()
        }
        rig.editorState.footnoteRenumberOwedAtZoomOut = true
        let first = rig.editorState.syncDerivedContentAfterZoomOut(
            bibliographyService: rig.bibliography, footnoteService: rig.footnotes, projectId: rig.projectId)
        if let first { await first.value }

        let second = rig.editorState.syncDerivedContentAfterZoomOut(
            bibliographyService: rig.bibliography, footnoteService: rig.footnotes, projectId: rig.projectId)

        #expect(second == nil, "the flag forced a second zoom-out as well")
    }
}
