//
//  ZoomAcrossTests.swift
//  final finalTests
//
//  Feedback round 4 (break-zoom-notes, 2026-11-28; t-1a8f1b2b): "When the same thing is done in rich text instead of markdown, then when
//  zooming in on a section, there's an intermediate step that appears on the screen where you just see random scrolling ... before finally
//  switching to that section." Zoomed into a chapter in Rich Text, a double-click on another card ran a whole zoom OUT (the whole book
//  swapped into the page, painted and scrolled) and only then the zoom in. The fix (EditorViewState+ZoomAcross.swift) goes straight from the
//  chapter to the card's section in ONE transition. U1 to U7 of the judge's ruling, on a real `BlockSyncService`, writer and database with a
//  scripted page (`TransitionRig`): the page is asked for exactly one swap and never the whole book (every test checks that first: today's
//  code fails there), then each test's own must-keep: the typing saved once and in its place, the mini-Notes synced back (also when the swap
//  is refused, under the chapter's state, before the target is shown), a stale § card found again after the barrier, an unfound card leaving
//  the chapter zoomed and the rows untouched, and the footnote repair a zoomed drag owes the zoom-out still owed.
//

import Foundation
import GRDB
import Testing
@testable import final_final

/// A chapter before, the level-2 chapter with two breaks (footnoted), the next chapter (footnoted), Notes.
private let hopBook = """
# Chapter One

One body opens the book.

## Impact on Language

P1 opens the chapter.[^1]

P2 closes the opening part.

<!-- ::break:: -->

P3 follows the first break.

P4 is the middle part.

<!-- ::break:: -->

P6 follows the second break.

# Recognition

P7 is in the next chapter.[^2]

# Notes

[^1]: The first note.

[^2]: The second note.
"""

/// Text only the whole book holds of all the documents a hop in these tests may swap (never in any target).
private let wholeBookOnly = "One body opens the book."

/// What a test records from inside the scripted page's, the old-way push's or a notification's closure.
private final class Recorded: @unchecked Sendable {
    var zoomAtBegin: String?
    var rangeAtBegin: (start: Double, end: Double?)?
    var typingSavedAtPush = false
    var footnoteStates: [Bool] = []
    var zoomOuts = 0
}

@Suite("Rich Text: zoomed into a chapter, another card goes straight there in one swap (feedback round 4)", .serialized,
       .timeLimit(.minutes(1)))
@MainActor
struct ZoomAcrossTests {
    private static let notFound = "Couldn't zoom into this section because it could not be found."

    /// The rig, with the Outline's sections as the app builds them from a snapshot (headings AND § cards).
    private func rig() throws -> TransitionRig {
        let rig = try TransitionRig(markdown: hopBook)
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        return rig
    }

    private func card(_ rig: TransitionRig, titled text: String) throws -> SectionViewModel {
        try #require(rig.editorState.sections.first { !$0.isPseudoSection && $0.title.contains(text) }, "set-up: no card \"\(text)\"")
    }

    private func breakCards(_ rig: TransitionRig) throws -> [SectionViewModel] {
        let cards = rig.editorState.sections.filter(\.isPseudoSection).sorted { $0.sortOrder < $1.sortOrder }
        try #require(cards.count == 2, "set-up: the chapter has two § cards, got \(cards.count)")
        return cards
    }

    /// The first zoom, from the whole book, then the page-call record cleared: what follows is the hop alone.
    private func zoomFirst(_ rig: TransitionRig, into id: String) async throws {
        _ = await rig.editorState.zoomToSectionCarried(id, mode: .full)
        try #require(rig.editorState.zoomedSectionId == id, "set-up: the first zoom did not zoom")
        rig.scripts = []
    }

    /// The hop's shape: one begin, one swap, and that swap never the whole book.
    private func expectOneSwap(_ rig: TransitionRig, sourceLocation: SourceLocation = #_sourceLocation) {
        let swaps = rig.calls("swapTransition")
        #expect(swaps.count == 1, "the hop swapped \(swaps.count) times: it went through the whole book first", sourceLocation: sourceLocation)
        #expect(!swaps.contains { $0.contains(wholeBookOnly) }, "the hop swapped the whole book into the page", sourceLocation: sourceLocation)
        #expect(rig.calls("beginTransition").count == 1, "the hop began \(rig.calls("beginTransition").count) transitions",
                sourceLocation: sourceLocation)
    }

    /// Wraps the scripted page: `onBegin` runs when the page is asked to begin (before its batch is written).
    private func onBegin(_ rig: TransitionRig, _ body: @escaping @MainActor () throws -> Void) {
        let page = rig.sync.testJSEvaluator
        rig.sync.testJSEvaluator = { script in
            if script.contains("beginTransition") { try await MainActor.run { try body() } }
            return try await page?(script)
        }
    }

    /// Polls `probe` every 20 ms, at most `seconds`.
    private func eventually(_ seconds: Double = 3, _ probe: () throws -> Bool) async rethrows -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline {
            if try probe() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return try probe()
    }

    private func rowCount(_ rig: TransitionRig, containing text: String) throws -> Int {
        try rig.blocks().filter { $0.markdownFragment.contains(text) }.count
    }

    @Test("U1: zoomed into a chapter, its second § card: one swap straight to the §, scrolled to its start, never the whole book")
    func chapterToItsSectionCard() async throws {
        let rig = try rig()
        let impact = try card(rig, titled: "Impact on Language")
        let second = try breakCards(rig)[1]
        try await zoomFirst(rig, into: impact.id)

        #expect(await rig.editorState.zoomToSectionCarried(second.id, mode: .full))

        expectOneSwap(rig)
        let swap = rig.calls("swapTransition").last ?? ""
        #expect(rig.editorState.zoomedSectionId == second.id, "the hop did not end zoomed on the second §")
        #expect(swap.contains("P6 follows the second break."), "the swap does not show the second §")
        #expect(!swap.contains("P3 follows the first break."), "the swap shows the first § too")
        #expect(swap.contains(#""zoomMode":true"#) && swap.contains(#""scrollToStart":true"#), "the swap is not a zoom scrolled to its start")
        #expect(rig.editorState.zoomedSectionIds == [second.id])
        #expect(rig.editorState.contentState == .idle)
    }

    @Test("U2: zoomed into a chapter, another chapter: one swap straight there, never the whole book")
    func chapterToAnotherChapter() async throws {
        let rig = try rig()
        let first = try card(rig, titled: "Chapter One")
        let recognition = try card(rig, titled: "Recognition")
        try await zoomFirst(rig, into: first.id)

        #expect(await rig.editorState.zoomToSectionCarried(recognition.id, mode: .full))

        expectOneSwap(rig)
        let swap = rig.calls("swapTransition").last ?? ""
        #expect(rig.editorState.zoomedSectionId == recognition.id, "the hop did not end zoomed on the other chapter")
        #expect(swap.contains("P7 is in the next chapter."), "the swap does not show the other chapter")
        #expect(rig.editorState.contentState == .idle)
    }

    @Test("U3: the typing before the press is saved once under the chapter's state; the typing held during the hop is saved once")
    func typingBeforeAndDuringTheHopIsSavedOnce() async throws {
        let rig = try rig()
        let impact = try card(rig, titled: "Impact on Language")
        let second = try breakCards(rig)[1]
        try await zoomFirst(rig, into: impact.id)
        let rangeOfA = try #require(rig.editorState.zoomedBlockRange)
        let para2 = try rig.block(startingWith: "P2 closes")
        let para3 = try rig.block(startingWith: "P3 follows")
        let para6 = try rig.block(startingWith: "P6 follows")
        // Before the press: P2 (in the chapter, outside the target). Held during the hop: P3, outside the target (it comes back as the
        // swap's `outside` batch); typing inside the target (P6) is replayed by the page on the swapped-in text, so its id must be in it.
        rig.beginAnswer = #"{"ok":true,"token":7,"batch":"# + rig.updateJSON(para2.id, "P2 closes the opening part. Typed before.") + "}"
        rig.swapAnswer = #"{"ok":true,"replayed":1,"dropped":0,"outside":"# + rig.updateJSON(para3.id, "P3 follows the first break. Typed held.")
            + "}"
        let recorded = Recorded()
        onBegin(rig) {
            recorded.zoomAtBegin = rig.editorState.zoomedSectionId
            recorded.rangeAtBegin = rig.editorState.zoomedBlockRange
        }

        #expect(await rig.editorState.zoomToSectionCarried(second.id, mode: .full))

        expectOneSwap(rig)
        #expect(recorded.zoomAtBegin == impact.id, "the typing before the press was written under \(recorded.zoomAtBegin ?? "nil"), not the chapter")
        #expect(recorded.rangeAtBegin?.start == rangeOfA.start && recorded.rangeAtBegin?.end == rangeOfA.end,
                "the chapter's range was gone at the begin")
        #expect(try rig.block(startingWith: "P2 closes").markdownFragment == "P2 closes the opening part. Typed before.")
        #expect(try await eventually { try rig.block(startingWith: "P3 follows").markdownFragment == "P3 follows the first break. Typed held." },
                "the typing held during the hop (outside the target) was not saved")
        #expect(try rowCount(rig, containing: "Typed before.") == 1 && rowCount(rig, containing: "Typed held.") == 1, "a typing was saved twice")
        #expect(rig.calls("swapTransition").last?.contains(para6.id) == true, "the target's block is not in the swap: the held typing has no block")
        #expect(rig.editorState.zoomedBlockRange?.start == second.sortOrder, "the hop did not end on the target's range")
    }

    @Test("U4: the chapter's mini-Notes edited in the zoom are synced back by the hop")
    func miniNotesAreSyncedBack() async throws {
        let rig = try rig()
        let sync = SectionSyncService()
        sync.configure(database: rig.db, projectId: rig.pid)
        rig.editorState.sectionSyncService = sync
        let impact = try card(rig, titled: "Impact on Language")
        let first = try breakCards(rig)[0]
        try await zoomFirst(rig, into: impact.id)
        try #require(rig.editorState.content.contains("[^1]: The first note."), "set-up: the chapter shows its mini-Notes")
        rig.editorState.content = rig.editorState.content.replacingOccurrences(
            of: "[^1]: The first note.", with: "[^1]: The first note, edited in the zoom.")

        #expect(await rig.editorState.zoomToSectionCarried(first.id, mode: .full))

        expectOneSwap(rig)
        #expect(try rowCount(rig, containing: "The first note, edited in the zoom.") == 1, "the edited mini-Note did not reach the Notes")
        #expect(rig.editorState.zoomedSectionId == first.id)
        withExtendedLifetime(sync) {}
    }

    @Test("U4: a refused swap: the held typing and mini-Notes are saved under the chapter's state, then the target is shown")
    func refusedSwapSavesTheChapterFirst() async throws {
        let rig = try rig()
        let sync = SectionSyncService()
        sync.configure(database: rig.db, projectId: rig.pid)
        rig.editorState.sectionSyncService = sync
        let impact = try card(rig, titled: "Impact on Language")
        let first = try breakCards(rig)[0]
        try await zoomFirst(rig, into: impact.id)
        rig.editorState.content = rig.editorState.content.replacingOccurrences(
            of: "[^1]: The first note.", with: "[^1]: The first note, edited in the zoom.")
        let para2 = try rig.block(startingWith: "P2 closes")
        // The page refuses and hands back the held typing: P2, and a new paragraph whose anchor has no row (placed inside the range the
        // batch was taken in: the chapter's, after its last row P6; under the target's range it would land after P4).
        let orphan = #"{"tempId":"temp-orphan","blockType":"paragraph","textContent":"Orphan typed in the chapter.","#
            + #""markdownFragment":"Orphan typed in the chapter.","headingLevel":null,"afterBlockId":"no-such-row"}"#
        rig.swapAnswer = #"{"ok":false,"reason":"miniNotesChanged","batch":{"updates":[{"id":""# + para2.id
            + #"","textContent":"P2 closes the opening part. Held.","markdownFragment":"P2 closes the opening part. Held."}],"inserts":["#
            + orphan + #"],"deletes":[]}}"#
        let recorded = Recorded()
        rig.sync.testSetContentHook = { markdown, _, _, _ in
            rig.oldWayPushes.append(markdown)
            recorded.typingSavedAtPush = (try? rig.block(startingWith: "P2 closes").markdownFragment) == "P2 closes the opening part. Held."
            return nil
        }

        #expect(await rig.editorState.zoomToSectionCarried(first.id, mode: .full))

        #expect(rig.calls("swapTransition").count == 1, "the hop swapped \(rig.calls("swapTransition").count) times")
        #expect(rig.oldWayPushes.last?.contains("P3 follows the first break.") == true, "the catch-up did not show the target")
        #expect(recorded.typingSavedAtPush, "the target was pushed before the held typing was saved")
        #expect(try rowCount(rig, containing: "Held.") == 1, "the held typing was not saved once")
        #expect(try rowCount(rig, containing: "The first note, edited in the zoom.") == 1, "the edited mini-Note did not reach the Notes")
        let para6 = try rig.block(startingWith: "P6 follows")
        let orphanRow = try #require(try rig.blocks().first { $0.markdownFragment == "Orphan typed in the chapter." }, "the new paragraph was lost")
        #expect(orphanRow.sortOrder > para6.sortOrder, "the new paragraph was placed under the target's range, not the chapter's")
        #expect(rig.editorState.zoomedSectionId == first.id)
        #expect(rig.editorState.contentState == .idle)
        withExtendedLifetime(sync) {}
    }

    @Test("U5: a § card whose row a save during the hop's begin gave a new id is found again after the barrier: no notice")
    func staleSectionCardIsFoundAgainAfterTheBarrier() async throws {
        let rig = try rig()
        let impact = try card(rig, titled: "Impact on Language")
        let second = try breakCards(rig)[1]
        try await zoomFirst(rig, into: impact.id)
        onBegin(rig) {
            try rig.db.dbWriter.write { try $0.execute(sql: "UPDATE block SET id = 'break-two-new' WHERE id = ?", arguments: [second.id]) }
        }

        #expect(await rig.editorState.zoomToSectionCarried(second.id, mode: .full))

        expectOneSwap(rig)
        #expect(rig.editorState.zoomedSectionId == "break-two-new", "the stale card did not zoom to its section's new row")
        #expect(rig.editorState.toastCenter.current?.message != Self.notFound, "the hop showed the notice for a section that is there")
    }

    @Test("U6: a card whose section is gone after the barrier leaves the chapter zoomed and intact, with the notice")
    func unfoundCardLeavesTheChapterZoomed() async throws {
        let rig = try rig()
        let impact = try card(rig, titled: "Impact on Language")
        let second = try breakCards(rig)[1]
        try await zoomFirst(rig, into: impact.id)
        let state = (rig.editorState.zoomedSectionIds, rig.editorState.zoomedBlockRange?.start, rig.editorState.zoomedBlockRange?.end)
        let content = rig.editorState.content
        onBegin(rig) {
            try rig.db.dbWriter.write { try $0.execute(sql: "DELETE FROM block WHERE id = ?", arguments: [second.id]) }
        }
        let rowsAtStart = try rig.blocks().map { "\($0.id)|\($0.markdownFragment)" }.filter { !$0.hasPrefix(second.id) }

        #expect(await rig.editorState.zoomToSectionCarried(second.id, mode: .full))

        #expect(rig.calls("swapTransition").isEmpty, "the page was swapped although the card's section is gone")
        #expect(rig.editorState.zoomedSectionId == impact.id, "the chapter is no longer the zoom")
        #expect(rig.editorState.zoomedSectionIds == state.0 && rig.editorState.zoomedBlockRange?.start == state.1
                    && rig.editorState.zoomedBlockRange?.end == state.2, "the chapter's zoom state changed")
        #expect(rig.editorState.content == content, "the chapter's text changed")
        #expect(try rig.blocks().map { "\($0.id)|\($0.markdownFragment)" } == rowsAtStart, "the rows changed")
        #expect(rig.calls("endTransition(7)").count == 1, "the page's hold was not ended")
        #expect(rig.editorState.toastCenter.current?.message == Self.notFound, "the hop stopped silently")
        #expect(rig.editorState.contentState == .idle)
    }

    @Test("U7: the footnote repair a zoomed drag owes the zoom-out stays owed; the hop never unzooms the footnotes; no undo is carried")
    func footnoteRepairStaysOwedAndNothingIsUndone() async throws {
        let rig = try rig()
        let impact = try card(rig, titled: "Impact on Language")
        let second = try breakCards(rig)[1]
        try await zoomFirst(rig, into: impact.id)
        rig.editorState.footnoteRenumberOwedAtZoomOut = true // a section drag made while zoomed (round 2, G4)
        let recorded = Recorded()
        let center = NotificationCenter.default
        let stateObserver = center.addObserver(forName: .setZoomFootnoteState, object: nil, queue: nil) { note in
            recorded.footnoteStates.append(note.userInfo?["zoomed"] as? Bool ?? false)
        }
        let outObserver = center.addObserver(forName: .didZoomOut, object: nil, queue: nil) { _ in recorded.zoomOuts += 1 }
        defer {
            center.removeObserver(stateObserver)
            center.removeObserver(outObserver)
        }
        let rowsBefore = try rig.blocks().map { "\($0.id)|\($0.sortOrder)|\($0.markdownFragment)" }

        #expect(await rig.editorState.zoomToSectionCarried(second.id, mode: .full))

        expectOneSwap(rig)
        #expect(recorded.footnoteStates == [true],
                "the hop set the footnotes' zoom state to \(recorded.footnoteStates) (false = unzoomed in between)")
        #expect(recorded.zoomOuts == 0, "the hop posted a zoom-out")
        #expect(rig.editorState.footnoteRenumberOwedAtZoomOut, "the footnote repair owed to the zoom-out was dropped by the hop")
        #expect(rig.editorState.transitionHolds.zoomOutCarry == nil, "an undo carry was left behind")
        #expect(rig.calls("swapTransition").last?.contains("carryUndoOpId") == false, "the hop handed the page an undo entry to carry")
        #expect(try rig.blocks().map { "\($0.id)|\($0.sortOrder)|\($0.markdownFragment)" } == rowsBefore, "the hop changed the rows")
    }
}
