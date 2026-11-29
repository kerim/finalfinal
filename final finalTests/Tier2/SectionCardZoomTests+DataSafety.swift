//
//  SectionCardZoomTests+DataSafety.swift
//  final finalTests
//
//  Feedback round, item A (t-1a8f1b2b): data safety while zoomed into a § section. A § card's zoom range ends at the next break (or the
//  next heading) and its root is the section-break row. The zoomed save (`applyZoomedRangeWrite`: what an idle backup, Save Version or
//  export runs while zoomed in Rich Text through `flushLiveContentToDatabase`, and what Markdown typing runs through `writeZoomedNow`)
//  must keep that root, save the typing in place exactly once and touch nothing outside the section. Before the fix the root (not a
//  heading) was not kept by the save: it ended the zoom (the "no heading survived" recovery).
//
//  Synthetic text only (the user's book is never used in a test).
//

import Foundation
import Testing
@testable import final_final

@Suite("A save while zoomed into a § section keeps the zoom and saves in place (t-1a8f1b2b)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SectionCardZoomDataSafetyTests {
    static let book = """
    # Chapter One

    One body.

    ## Impact on Language

    P1 opens the chapter.

    P2 closes the opening part.

    <!-- ::break:: -->

    P3 follows the first break.

    P4 is the middle of the second part.

    P5 ends the second part.

    <!-- ::break:: -->

    P6 follows the second break.

    # Recognition

    P7 is in the next chapter.[^1]

    # Notes

    [^1]: The note.
    """

    private static let bookRows = [
        "# Chapter One", "One body.", "## Impact on Language", "P1 opens the chapter.", "P2 closes the opening part.",
        "<!-- ::break:: -->", "P3 follows the first break.", "P4 is the middle of the second part.", "P5 ends the second part.",
        "<!-- ::break:: -->", "P6 follows the second break.", "# Recognition", "P7 is in the next chapter.[^1]", "# Notes",
        "[^1]: The note."
    ]

    private func rig() throws -> TransitionRig {
        let rig = try TransitionRig(markdown: Self.book)
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        return rig
    }

    /// The § cards in Outline order.
    private func breakCards(_ rig: TransitionRig) throws -> [SectionViewModel] {
        let cards = rig.editorState.sections.filter(\.isPseudoSection).sorted { $0.sortOrder < $1.sortOrder }
        #expect(cards.count == 2, "premise: two § cards")
        return cards
    }

    /// A double-click on `card`: its decision, then the zoom a user's double-click runs.
    private func doubleClick(_ card: SectionViewModel, _ rig: TransitionRig) async -> Bool {
        let action = OutlineSidebar.doubleClickAction(
            isNotes: card.isNotes, isBibliography: card.isBibliography, isPseudoSection: card.isPseudoSection,
            isZoomedSection: false, receivedMode: .full)
        guard case .zoomIn(let mode) = action else { return false }
        return await rig.editorState.zoomToSectionCarried(card.id, mode: mode)
    }

    /// The non-empty rows in the app's order, as text.
    private func rowTexts(_ rig: TransitionRig) throws -> [String] {
        try rig.blocks().map(\.markdownFragment).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func rowId(_ rig: TransitionRig, _ text: String) throws -> String {
        try #require(try rig.blocks().first { $0.markdownFragment == text }?.id, "no row reads \(text)")
    }

    /// The rows outside the first § section and their ids before any change.
    private func outsideFirstSection(_ rig: TransitionRig) throws -> [String: String] {
        var ids: [String: String] = [:]
        for text in ["P2 closes the opening part.", "P6 follows the second break.", "# Recognition", "P7 is in the next chapter.[^1]"] {
            ids[text] = try rowId(rig, text)
        }
        return ids
    }

    @Test("Rich Text, first § card: a save while zoomed (typing in its text, a new paragraph) keeps the zoom, saves once, in place")
    func richTextSaveWhileZoomedIntoFirstBreak() async throws {
        let rig = try rig()
        let card = try breakCards(rig)[0]
        let outside = try outsideFirstSection(rig)
        #expect(await doubleClick(card, rig))
        #expect(rig.editorState.zoomedSectionId == card.id, "premise: zoomed into the first § section")

        let typed = [
            "<!-- ::break:: -->", "P3 follows the first break. Typed in the zoom.", "A new paragraph in the zoom.",
            "P4 is the middle of the second part.", "P5 ends the second part."
        ].joined(separator: "\n\n")
        await rig.editorState.flushLiveContentToDatabase {
            rig.sync.lastWholeWriteReadMarks = WholeWriteReadMarks(zoomed: true, richText: true)   // the zoomed page's read, marked
            return typed
        }

        #expect(rig.editorState.zoomedSectionId == card.id, "the save ended the zoom or changed its root")
        #expect(rig.editorState.zoomedBlockRange != nil, "the save cleared the zoom range")
        var expected = Self.bookRows
        expected[6] = "P3 follows the first break. Typed in the zoom."
        expected.insert("A new paragraph in the zoom.", at: 7)
        #expect(try rowTexts(rig) == expected, "the saved book is not the old book with the typing in place, once")
        for (text, id) in outside {
            #expect(try rowId(rig, text) == id, "\"\(text)\" outside the § section was rewritten")
        }

        #expect(await rig.editorState.zoomOutCarried(restoreScrollToSectionId: nil))
        #expect(rig.editorState.zoomedSectionId == nil)
        #expect(try rowTexts(rig) == expected, "the zoom out changed the saved book")
    }

    @Test("Rich Text, second § card: a save while zoomed keeps everything from the next chapter on untouched")
    func richTextSaveWhileZoomedIntoSecondBreak() async throws {
        let rig = try rig()
        let card = try breakCards(rig)[1]
        let recognition = try rowId(rig, "# Recognition")
        let paragraphFive = try rowId(rig, "P5 ends the second part.")
        #expect(await doubleClick(card, rig))
        let typed = ["<!-- ::break:: -->", "P6 follows the second break. Typed.", "Another new paragraph."].joined(separator: "\n\n")
        await rig.editorState.flushLiveContentToDatabase {
            rig.sync.lastWholeWriteReadMarks = WholeWriteReadMarks(zoomed: true, richText: true)   // the zoomed page's read, marked
            return typed
        }

        #expect(rig.editorState.zoomedSectionId == card.id, "the save ended the zoom or changed its root")
        #expect(rig.editorState.zoomedBlockRange != nil, "the save cleared the zoom range")
        var expected = Self.bookRows
        expected[10] = "P6 follows the second break. Typed."
        expected.insert("Another new paragraph.", at: 11)
        #expect(try rowTexts(rig) == expected, "the saved book is not the old book with the typing in place, once")
        #expect(try rowId(rig, "# Recognition") == recognition, "the next chapter's heading was rewritten")
        #expect(try rowId(rig, "P5 ends the second part.") == paragraphFive, "the first § section was rewritten")
        #expect(await rig.editorState.zoomOutCarried(restoreScrollToSectionId: nil))
        #expect(try rowTexts(rig) == expected)
    }

    @Test("Markdown, first § card: the zoomed typing save keeps the zoom and saves once, in place")
    func markdownTypingSaveWhileZoomedIntoFirstBreak() async throws {
        let rig = try rig()
        rig.editorState.editorMode = .source
        let card = try breakCards(rig)[0]
        let outside = try outsideFirstSection(rig)
        let target = try #require(try rig.editorState.buildZoomInTarget(sectionId: card.id, mode: .shallow, db: rig.db, pid: rig.pid))
        rig.editorState.zoomedSectionId = card.id
        rig.editorState.zoomedSectionIds = target.descendantIds
        rig.editorState.zoomedBlockRange = target.range

        let typed = [
            "<!-- ::break:: -->", "P3 follows the first break. Typed in Markdown.", "A new Markdown paragraph.",
            "P4 is the middle of the second part.", "P5 ends the second part."
        ].joined(separator: "\n\n")
        let outcome = await rig.editorState.markdownWriter.writeZoomedNow(
            overrideContent: typed, editorState: rig.editorState, guardsHold: { true }, refire: {})
        #expect(outcome == .proceeded)

        #expect(rig.editorState.zoomedSectionId == card.id, "the save ended the zoom or changed its root")
        #expect(rig.editorState.zoomedBlockRange != nil, "the save cleared the zoom range")
        var expected = Self.bookRows
        expected[6] = "P3 follows the first break. Typed in Markdown."
        expected.insert("A new Markdown paragraph.", at: 7)
        #expect(try rowTexts(rig) == expected, "the saved book is not the old book with the typing in place, once")
        for (text, id) in outside {
            #expect(try rowId(rig, text) == id, "\"\(text)\" outside the § section was rewritten")
        }
    }
}

// Feedback round 2, item 1 (b): a structural Cmd-Z while zoomed into a § section. The zoomed undo keeps the zoom only when it can find the
// zoomed HEADING again after the restore, by level, text and occurrence (`zoomedHeadingKeyForPress`, docs/architecture/unified-undo.md
// "Undo across a zoom"). A § root is not a heading: the press must take the safe road, zoom out first and restore the whole book, and
// never re-find the root among headings (which would land the zoom on another section). The carry across a zoom OUT matches documents,
// not headings (`carryAcrossZoomOut` reads the zoomed id only as "is zoomed"), so it needs nothing for a § root.
@Suite("Undo while zoomed into a § section (t-1a8f1b2b)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SectionCardZoomUndoTests {
    @Test("a Cmd-Z pressed while zoomed into a § section zooms out first; the § root is never looked for among headings")
    func zoomedPressOnABreakRootZoomsOutFirst() async throws {
        let reorder = try await ReorderRig.make(markdown: SectionCardZoomDataSafetyTests.book)
        let rig = reorder.rig
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        let breakCard = try #require(
            rig.editorState.sections.filter(\.isPseudoSection).min { $0.sortOrder < $1.sortOrder }, "set-up: the book has § cards")
        // The zoom state a § card's zoom sets (the carried zoom's; this rig has no scripted transition page).
        let target = try #require(
            try rig.editorState.buildZoomInTarget(sectionId: breakCard.id, mode: .shallow, db: rig.db, pid: rig.pid),
            "set-up: the § card's zoom finds its section")
        rig.editorState.zoomedSectionId = breakCard.id
        rig.editorState.zoomedSectionIds = target.descendantIds
        rig.editorState.zoomedBlockRange = target.range

        let rows = try rig.db.fetchBlocks(projectId: rig.pid)
        #expect(StructuralUndoController.headingIdentity(of: breakCard.id, in: rows) == nil,
                "the § root was given a heading identity: a zoomed undo would re-find it among headings")
        #expect(rig.controller.zoomedHeadingKeyForPress(snapshotId: "never-read", kind: .sectionDelete, db: rig.db, pid: rig.pid) == nil,
                "the press would keep the zoom on a heading found again instead of zooming out first")
    }
}

// Final acceptance, item 1: a zoom that cannot find its section says so. The fallback zoom (`zoomToSection`, taken when the carried zoom
// returns false) saves the whole document first; that save gives a § row a new id, so the § card's id is gone when the zoom reads the rows.
// It used to stop silently: the user's "zoom does nothing". Feedback round 3, item B (the judge's ruling): the card's section is found
// again at its place (`resolveOutlineCardId`), and the notice stays only when neither the place nor the title matches.
@Suite("A zoom that cannot find its section shows a notice (t-1a8f1b2b)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SectionZoomNotFoundNoticeTests {
    private static let notFound = "Couldn't zoom into this section because it could not be found."

    private func rigWithCards() async throws -> (reorder: ReorderRig, breakCard: SectionViewModel) {
        let reorder = try await ReorderRig.make(markdown: SectionCardZoomDataSafetyTests.book)
        let rig = reorder.rig
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        let breakCard = try #require(
            rig.editorState.sections.filter(\.isPseudoSection).min { $0.sortOrder < $1.sortOrder }, "set-up: the book has § cards")
        return (reorder, breakCard)
    }

    @Test("the fallback zoom on a § card whose row the save before it replaced finds the section again and zooms, with no notice")
    func fallbackZoomOnABreakWhoseRowWasReplacedZooms() async throws {
        let (reorder, breakCard) = try await rigWithCards()
        let (rig, toasts) = (reorder.rig, reorder.rig.toasts)

        await rig.editorState.zoomToSection(breakCard.id, mode: .shallow)

        #expect(rig.editorState.zoomedSectionId != nil, "the fallback zoom did not find the § card's section again after its save")
        #expect(toasts.current?.message != Self.notFound, "the fallback zoom showed the notice for a section that is still there")
    }

    @Test("the fallback zoom on a § card whose section is gone (no § left at its place or among the § cards) shows the notice")
    func fallbackZoomOnABreakNotFoundShowsTheNotice() async throws {
        let (reorder, breakCard) = try await rigWithCards()
        let (rig, toasts) = (reorder.rig, reorder.rig.toasts)
        // The breaks were deleted after the Outline was read: the text the fallback zoom saves has none.
        rig.editorState.content = SectionCardZoomDataSafetyTests.book.replacingOccurrences(of: "<!-- ::break:: -->\n\n", with: "")

        await rig.editorState.zoomToSection(breakCard.id, mode: .shallow)

        #expect(rig.editorState.zoomedSectionId == nil, "premise: the fallback zoom could not find the § card's section")
        #expect(toasts.current?.message == Self.notFound, "the fallback zoom stopped silently")
        #expect(toasts.current?.style == .info)
        #expect(rig.editorState.contentState == .idle)
    }
}
