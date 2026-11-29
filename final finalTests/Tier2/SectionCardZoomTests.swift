//
//  SectionCardZoomTests.swift
//  final finalTests
//
//  t-1a8f1b2b (break-zoom-notes feedback round): "double-clicking a section card to zoom in on that section still doesn't work". The
//  user's book had a level-2 chapter with TWO section breaks under it, so its Outline showed the chapter's card and two § cards. This
//  drives each of those cards through the real double-click decision (`OutlineSidebar.doubleClickAction`) and the call the card's
//  closure ends in for a user zoom (`zoomToSectionCarried`, which `performUserZoomIn` -> `runCarriedZoomIn` makes), on a real
//  `BlockSyncService` and database with a scripted page (`TransitionRig`). The Outline's sections are built the way the app builds
//  them from a snapshot (`fetchOutlineBlocks` -> `applySectionsUpdate`). Each card must end zoomed on its own section, showing exactly
//  its own text.
//
//  NOT RUN by the coder except as `-only-testing` on this class (feedback round rule).
//

import Foundation
import Testing
@testable import final_final

/// The shape of the user's book: a chapter before, the level-2 chapter with two breaks, the next level-1 chapter, then Notes.
private let twoBreakBook = """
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

@Suite("Section cards of a chapter with two breaks zoom in on their own section (t-1a8f1b2b)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SectionCardZoomTests {

    /// The rig, with the Outline's sections as the app builds them from a snapshot (headings AND § pseudo-sections).
    private func rig() throws -> TransitionRig {
        let rig = try TransitionRig(markdown: twoBreakBook)
        rig.editorState.sections = []
        rig.editorState.applySectionsUpdate(from: try rig.db.fetchOutlineBlocks(projectId: rig.pid), counts: [:])
        return rig
    }

    /// The chapter's cards in Outline order: the level-2 heading's, then the two § cards.
    private func chapterCards(_ rig: TransitionRig) throws -> [SectionViewModel] {
        let sorted = rig.editorState.sections.sorted { $0.sortOrder < $1.sortOrder }
        let start = try #require(sorted.firstIndex { $0.title.contains("Impact on Language") }, "the chapter has a card")
        let cards = Array(sorted[start...].prefix { $0.title.contains("Impact on Language") || $0.isPseudoSection })
        #expect(cards.count == 3, "premise: the chapter's card and two § cards, got \(cards.map(\.title))")
        return cards
    }

    /// Double-clicks `card` the way the Outline does: the card's decision, then the zoom the user's double-click runs.
    private func doubleClick(_ card: SectionViewModel, _ rig: TransitionRig, received: ZoomMode) async -> (handled: Bool, mode: ZoomMode?) {
        let action = OutlineSidebar.doubleClickAction(
            isNotes: card.isNotes, isBibliography: card.isBibliography, isPseudoSection: card.isPseudoSection,
            isZoomedSection: rig.editorState.zoomedSectionId == card.id, receivedMode: received)
        guard case .zoomIn(let mode) = action else {
            Issue.record("the double-click on \(card.title) did not ask to zoom in: \(action)")
            return (false, nil)
        }
        rig.scripts = []
        return (await rig.editorState.zoomToSectionCarried(card.id, mode: mode), mode)
    }

    /// What the zoom swapped into the page (the swap's script), or the failure that explains why nothing was swapped.
    private func swappedText(_ rig: TransitionRig) -> String? { rig.calls("swapTransition").first }

    private func expectZoomed(
        on card: SectionViewModel, _ rig: TransitionRig, shows: [String], hides: [String],
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(rig.editorState.zoomedSectionId == card.id,
                "the double-click on \(card.title) did not zoom (zoomedSectionId \(rig.editorState.zoomedSectionId ?? "nil"))",
                sourceLocation: sourceLocation)
        guard let swap = swappedText(rig) else {
            Issue.record("the double-click on \(card.title) swapped nothing into the page", sourceLocation: sourceLocation)
            return
        }
        for text in shows {
            #expect(swap.contains(text), "zoomed on \(card.title): \"\(text)\" is missing", sourceLocation: sourceLocation)
        }
        for text in hides {
            #expect(!swap.contains(text), "zoomed on \(card.title): \"\(text)\" should not be shown", sourceLocation: sourceLocation)
        }
        #expect(rig.editorState.contentState == .idle, sourceLocation: sourceLocation)
    }

    @Test("the chapter's card (a plain double-click): the whole chapter, both breaks included")
    func chapterCardZoomsOnTheWholeChapter() async throws {
        let rig = try rig()
        let card = try chapterCards(rig)[0]
        let result = await doubleClick(card, rig, received: .full)
        #expect(result.handled)
        expectZoomed(on: card, rig, shows: ["Impact on Language", "P1 opens", "P3 follows", "P6 follows"],
                     hides: ["One body.", "P7 is in"])
    }

    @Test("the chapter's card (an Option-double-click): the chapter's own text and its § sections")
    func chapterCardShallowZoom() async throws {
        let rig = try rig()
        let card = try chapterCards(rig)[0]
        let result = await doubleClick(card, rig, received: .shallow)
        #expect(result.handled)
        expectZoomed(on: card, rig, shows: ["Impact on Language", "P1 opens", "P2 closes"], hides: ["One body.", "P7 is in"])
    }

    @Test("the first § card: only the text between the first and the second break")
    func firstBreakCardZoomsOnItsSection() async throws {
        let rig = try rig()
        let card = try chapterCards(rig)[1]
        let result = await doubleClick(card, rig, received: .full)
        #expect(result.mode == .shallow, "a § card always zooms shallow")
        #expect(result.handled)
        expectZoomed(on: card, rig, shows: ["P3 follows", "P4 is the middle", "P5 ends"],
                     hides: ["P2 closes", "P6 follows", "P7 is in", "Impact on Language"])
    }

    /// Markdown mode: the carried Markdown zoom (`zoomToSectionCarriedMarkdown`) and every other zoom path read the section through
    /// `buildZoomInTarget`, the step where a § card's zoom used to stop (no heading level); the text it swaps in is
    /// `markdownZoomInText`. Each card's decision, then that text.
    @Test("Markdown: each card's zoom finds its section and its zoom text is exactly that section")
    func markdownZoomTextPerCard() throws {
        let rig = try rig()
        rig.editorState.editorMode = .source
        let cards = try chapterCards(rig)
        let expected: [(shows: [String], hides: [String])] = [
            (["Impact on Language", "P1 opens", "P3 follows", "P6 follows"], ["One body.", "P7 is in"]),
            (["P3 follows", "P5 ends"], ["P2 closes", "P6 follows", "Impact on Language"]),
            (["P6 follows"], ["P5 ends", "P7 is in", "Recognition"])
        ]
        for (card, want) in zip(cards, expected) {
            let action = OutlineSidebar.doubleClickAction(
                isNotes: card.isNotes, isBibliography: card.isBibliography, isPseudoSection: card.isPseudoSection,
                isZoomedSection: false, receivedMode: .full)
            guard case .zoomIn(let mode) = action else {
                Issue.record("the double-click on \(card.title) did not ask to zoom in: \(action)")
                continue
            }
            let target = try #require(
                try rig.editorState.buildZoomInTarget(sectionId: card.id, mode: mode, db: rig.db, pid: rig.pid),
                "the zoom of \(card.title) found no section: it stops before anything changes")
            let text = rig.editorState.markdownZoomInText(target)
            for shown in want.shows { #expect(text.contains(shown), "Markdown zoom on \(card.title): \"\(shown)\" is missing") }
            for hidden in want.hides { #expect(!text.contains(hidden), "Markdown zoom on \(card.title): \"\(hidden)\" is shown") }
        }
    }

    @Test("the second § card: only the text after the second break, up to the next chapter")
    func secondBreakCardZoomsOnItsSection() async throws {
        let rig = try rig()
        let card = try chapterCards(rig)[2]
        let result = await doubleClick(card, rig, received: .full)
        #expect(result.handled)
        expectZoomed(on: card, rig, shows: ["P6 follows"], hides: ["P5 ends", "P7 is in", "Recognition"])
    }
}
