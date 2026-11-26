//
//  ZoomedDragThreeLevelTests.swift
//  final finalTests
//
//  Tier 2 (t-8dc76a0b, round 4): a sidebar drag made while the editor is zoomed into a chapter, on a book with THREE heading levels
//  (chapters, sub-sections, sub-sub-sections, a last sub-section with no children), the chapter zoomed into being the first one or not.
//
//  The hand test (round 3): zoomed into a chapter, the last sub-section's card dragged above the first. The section left the zoomed
//  chapter at once and, after the zoom out, stood at the very START of the book, above Chapter One; Cmd-Z did not bring it back.
//  Cause: `OutlineSidebar.handleDrop` turned a drop above the first VISIBLE card into `targetSectionId = nil`, which the planner reads as
//  "insert at index 0 of the whole document". Zoomed into Chapter Two, the first visible card is Chapter Two's own, so the section was
//  moved above Chapter One. (This is old behaviour: neither the sidebar's drop handling nor the planner is touched by the zoomed-push
//  change of this branch.) The request is now built by `OutlineSidebar.reorderRequest(for:dropped:visible:all:)`, which names the
//  section in front of the first visible card in the DOCUMENT.
//
//  These tests build the request the way the sidebar does (the visible list is `OutlineSidebar.filterSections` with the zoomed ids, the
//  dragged card carries its subtree for an Option-drag exactly as `DraggableCardView` makes it) and carry it out through
//  `performSectionReorderDetailed`, the old whole-document road a zoomed drag takes.
//
//  NOT RUN by the coder: the driver builds and runs every Swift test.
//

import Foundation
import Testing
@testable import final_final

@Suite("Zoomed sidebar drag on a three-level book (Tier 2, t-8dc76a0b round 4)", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct ZoomedDragThreeLevelTests {

    // MARK: - The book

    /// The headings of the book in order (level, title, whether the paragraph under it carries a footnote). Chapters One and Two have
    /// sub-sections 1 and 2 with two sub-sub-sections each and a last sub-section without children ("Section N.3"); Chapter Three has a
    /// shorter second half. Footnotes: each chapter's opening paragraph and each last sub-section carry one, numbered in reading order.
    private struct Heading {
        let level: Int
        let title: String
        let note: Bool
        init(_ level: Int, _ title: String, _ note: Bool) {
            self.level = level
            self.title = title
            self.note = note
        }
    }

    private static let outline: [Heading] = [
        Heading(1, "Chapter One", true), Heading(2, "Section 1.1", false), Heading(3, "Subsection 1.1.1", false),
        Heading(3, "Subsection 1.1.2", false), Heading(2, "Section 1.2", false), Heading(3, "Subsection 1.2.1", false),
        Heading(3, "Subsection 1.2.2", false), Heading(2, "Section 1.3", true),
        Heading(1, "Chapter Two", true), Heading(2, "Section 2.1", false), Heading(3, "Subsection 2.1.1", false),
        Heading(3, "Subsection 2.1.2", false), Heading(2, "Section 2.2", false), Heading(3, "Subsection 2.2.1", false),
        Heading(3, "Subsection 2.2.2", false), Heading(2, "Section 2.3", true),
        Heading(1, "Chapter Three", true), Heading(2, "Section 3.1", false), Heading(3, "Subsection 3.1.1", false),
        Heading(3, "Subsection 3.1.2", false), Heading(2, "Section 3.2", false), Heading(2, "Section 3.3", true)
    ]

    static var originalTitles: [String] { outline.map { $0.title } + ["Notes"] }

    private static var noteCount: Int { outline.filter { $0.note }.count }

    private static var markdown: String {
        var blocks: [String] = []
        var label = 0
        for entry in outline {
            blocks.append(String(repeating: "#", count: entry.level) + " " + entry.title)
            if entry.note {
                label += 1
                blocks.append("Body of \(entry.title) rests on a source[^\(label)].")
            } else {
                blocks.append("Body of \(entry.title).")
            }
        }
        blocks.append("# Notes")
        blocks += (1...noteCount).map { "[^\($0)]: Note \($0) text." }
        return blocks.joined(separator: "\n\n")
    }

    /// The titles of `Self.originalTitles` with `moved` taken out and put right after `after`.
    static func titles(moving moved: String, after: String) -> [String] {
        var titles = originalTitles.filter { $0 != moved }
        titles.insert(moved, at: (titles.firstIndex(of: after) ?? -1) + 1)
        return titles
    }

    /// A rig on the book with the footnotes committed 1..N, as every earlier resync leaves them.
    func makeRig() async throws -> ReorderRig {
        let reorder = try await ReorderRig.make(markdown: Self.markdown)
        let rig = reorder.rig
        await rig.footnotes.resyncNow(
            footnoteRefs: (1...Self.noteCount).map(String.init), projectId: rig.pid, fullContent: Self.markdown)
        let titles = try reorder.databaseHeadingTitles()
        try #require(titles == Self.originalTitles, "precondition: the book's headings are \(Self.originalTitles): \(titles)")
        return reorder
    }

    // MARK: - Building the request the sidebar builds

    /// The cards the zoomed sidebar lists: `OutlineSidebar.filterSections` with the zoomed ids, as `filteredSections` does.
    private func visibleCards(_ reorder: ReorderRig) -> [SectionViewModel] {
        let editorState = reorder.rig.editorState
        return OutlineSidebar.filterSections(
            editorState.sections, statusFilter: nil, headerLevelFilter: nil, zoomedIds: editorState.zoomedSectionIds)
    }

    /// The card titled `title`, dragged as `DraggableCardView` drags it: with Option held it carries its subtree (`isSubtreeDrag` only when
    /// the subtree is not empty).
    private func transfer(_ reorder: ReorderRig, moving title: String, optionDrag: Bool) throws -> SectionTransfer {
        let card = try #require(reorder.rig.editorState.sections.first { $0.title == title }, "no card titled \(title)")
        let childIds = optionDrag ? OutlineSidebar.subtreeIds(rootId: card.id, in: visibleCards(reorder)) : []
        return SectionTransfer(
            id: card.id, sortOrder: card.sortOrder, headerLevel: card.headerLevel, isSubtreeDrag: !childIds.isEmpty, childIds: childIds)
    }

    /// The request the sidebar makes for the drop `position` of the card titled `title`, from the cards it lists now.
    func dropRequest(
        _ reorder: ReorderRig, moving title: String, at position: DropPosition, optionDrag: Bool = true
    ) throws -> SectionReorderRequest {
        let dropped = try transfer(reorder, moving: title, optionDrag: optionDrag)
        return OutlineSidebar.reorderRequest(
            for: position, dropped: dropped, visible: visibleCards(reorder), all: reorder.rig.editorState.sections)
    }

    func card(_ reorder: ReorderRig, _ title: String) throws -> SectionViewModel {
        try #require(reorder.rig.editorState.sections.first { $0.title == title }, "no card titled \(title)")
    }

    /// The zoomed text without its mini Notes, and the heading titles in it.
    func zoomedHeadings(_ reorder: ReorderRig) -> [String] {
        ReorderRig.headingTitles(in: SectionSyncService.stripZoomNotes(from: reorder.rig.editorState.content).stripped)
    }

    /// The zoom range must start at the zoomed chapter's heading row and end at the heading row `endTitle` (nil: the end of the book), and
    /// name exactly the rows between them (Notes excluded). Returns nothing; failures are recorded.
    func expectRange(_ reorder: ReorderRig, startTitle: String, endTitle: String?, step: String) throws {
        let rig = reorder.rig
        let rows = try rig.db.fetchBlocks(projectId: rig.pid).sorted { $0.sortOrder < $1.sortOrder }
        let start = try #require(rows.first { $0.blockType == .heading && $0.textContent == startTitle }, "\(step): no row for \(startTitle)")
        let end = endTitle.flatMap { title in rows.first { $0.blockType == .heading && $0.textContent == title } }
        let range = try #require(rig.editorState.zoomedBlockRange, "\(step): the zoom range was dropped")
        #expect(
            range.start == start.sortOrder && range.end == end?.sortOrder,
            Comment(rawValue: "\(step): the range \(range) is not \(startTitle)'s heading (\(start.sortOrder)) up to "
                + "\(endTitle ?? "the end") (\(String(describing: end?.sortOrder)))"))
    }

    // MARK: - A drop above the first sub-section, inside the zoomed chapter

    // The user's drop: zoomed into Chapter Two (not the first chapter), the last sub-section's card (Option held) dropped above the first
    // sub-section's card (the top of its card, the level-2 zone: the zoomed sidebar's index 1). The section must become the FIRST
    // sub-section of Chapter Two: the saved rows say so, the editor still shows Chapter Two alone with it first, the zoom range ends at
    // Chapter Three, and the section is not at the start of the book.
    // Hand-worked expectation: the rows read Chapter One's sections, Chapter Two, Section 2.3, Section 2.1 with its two children, Section
    // 2.2 with its two children, Chapter Three's sections, Notes.
    @Test("dropAboveTheFirstSubsectionWhileZoomedIntoALaterChapterMakesItTheFirstSubsectionOfThatChapter")
    func dropAboveTheFirstSubsectionWhileZoomedIntoALaterChapter() async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterTwo = try card(reorder, "Chapter Two")
        await rig.editorState.zoomToSection(chapterTwo.id)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")
        let visible = visibleCards(reorder).map(\.title)
        try #require(
            visible == ["Chapter Two", "Section 2.1", "Subsection 2.1.1", "Subsection 2.1.2", "Section 2.2", "Subsection 2.2.1",
                        "Subsection 2.2.2", "Section 2.3"],
            "set-up: the zoomed sidebar must list Chapter Two's cards: \(visible)")

        let request = try dropRequest(reorder, moving: "Section 2.3", at: .insertBefore(index: 1, level: 2))
        #expect(
            request.targetSectionId == chapterTwo.id && request.newParentId == chapterTwo.id && request.newLevel == 2,
            "the request must put Section 2.3 right after Chapter Two as its child: \(request)")

        let pushesBefore = rig.pushes.count
        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        #expect(result.outcome == .performed && !result.editorFirst, "a zoomed drag takes the old whole-document road and succeeds: \(result)")
        #expect(rig.editorState.zoomedSectionId == chapterTwo.id, "the drag must leave the editor zoomed into Chapter Two")

        let expected = Self.titles(moving: "Section 2.3", after: "Chapter Two")
        let saved = try reorder.databaseHeadingTitles()
        #expect(saved == expected, "Section 2.3 must be the first sub-section of Chapter Two in the rows: \(saved)")

        let shown = zoomedHeadings(reorder)
        #expect(
            shown == ["Chapter Two", "Section 2.3", "Section 2.1", "Subsection 2.1.1", "Subsection 2.1.2", "Section 2.2",
                      "Subsection 2.2.1", "Subsection 2.2.2"],
            "the zoomed editor must hold Chapter Two alone, Section 2.3 first: \(shown)")
        let content = rig.editorState.content
        #expect(!content.contains("Chapter One") && !content.contains("Chapter Three"), "the zoomed editor holds another chapter's text")
        let push = try #require(rig.pushes.dropFirst(pushesBefore).last, "the drag pushed nothing to the editor")
        #expect(push.markdown == content && push.managedBlockIds.isEmpty, "the zoomed text the editor holds is not the text the drag pushed")

        try expectRange(reorder, startTitle: "Chapter Two", endTitle: "Chapter Three", step: "after the drag")
        let section23 = try card(reorder, "Section 2.3")
        #expect(
            rig.editorState.zoomedSectionIds?.contains(section23.id) == true,
            "Section 2.3 is a sub-section of the zoomed chapter: its card must stay in the zoomed sidebar")
        let sidebar = visibleCards(reorder).map(\.title)
        #expect(
            sidebar == ["Chapter Two", "Section 2.3", "Section 2.1", "Subsection 2.1.1", "Subsection 2.1.2", "Section 2.2",
                        "Subsection 2.2.1", "Subsection 2.2.2"],
            "the zoomed sidebar must list Section 2.3 right below Chapter Two: \(sidebar)")

        // The zoomed save the editor makes (the zoomed text over the recomputed range) and the zoom out keep the book whole.
        try rig.editorState.applyZoomedRangeWrite(text: rig.editorState.content, db: rig.db, pid: rig.pid)
        await rig.editorState.zoomOut()
        try #require(rig.editorState.zoomedSectionId == nil, "set-up: the zoom out must have completed")
        let afterZoomOut = try reorder.databaseHeadingTitles()
        #expect(afterZoomOut == expected, "after the zoom out Section 2.3 must still be Chapter Two's first sub-section: \(afterZoomOut)")
        #expect(
            ReorderRig.headingTitles(in: rig.editorState.content) == expected,
            "the whole book in the editor must read the same: \(ReorderRig.headingTitles(in: rig.editorState.content))")
    }

    // The same drop zoomed into the FIRST chapter: nothing may be at the start of the book but Chapter One.
    @Test("dropAboveTheFirstSubsectionWhileZoomedIntoTheFirstChapterMakesItTheFirstSubsectionOfThatChapter")
    func dropAboveTheFirstSubsectionWhileZoomedIntoTheFirstChapter() async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterOne = try card(reorder, "Chapter One")
        await rig.editorState.zoomToSection(chapterOne.id)
        try #require(rig.editorState.zoomedSectionId == chapterOne.id, "set-up: the editor must be zoomed into Chapter One")

        let request = try dropRequest(reorder, moving: "Section 1.3", at: .insertBefore(index: 1, level: 2))
        #expect(
            request.targetSectionId == chapterOne.id && request.newParentId == chapterOne.id && request.newLevel == 2,
            "the request must put Section 1.3 right after Chapter One as its child: \(request)")
        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        #expect(result.outcome == .performed && !result.editorFirst, "a zoomed drag takes the old whole-document road and succeeds: \(result)")

        let expected = Self.titles(moving: "Section 1.3", after: "Chapter One")
        let saved = try reorder.databaseHeadingTitles()
        #expect(saved == expected, "Section 1.3 must be the first sub-section of Chapter One in the rows: \(saved)")
        #expect(saved.first == "Chapter One", "nothing may stand above Chapter One: \(saved.prefix(3))")
        let shown = zoomedHeadings(reorder)
        #expect(
            shown == ["Chapter One", "Section 1.3", "Section 1.1", "Subsection 1.1.1", "Subsection 1.1.2", "Section 1.2",
                      "Subsection 1.2.1", "Subsection 1.2.2"],
            "the zoomed editor must hold Chapter One alone, Section 1.3 first: \(shown)")
        try expectRange(reorder, startTitle: "Chapter One", endTitle: "Chapter Two", step: "after the drag")
    }

    // MARK: - A drop above the zoomed chapter's own card

    // Zoomed into Chapter Two, the last sub-section's card dropped above Chapter Two's own card (the first card of the zoomed sidebar:
    // the level-1 zone, index 0). "Above the first visible card" is directly in front of Chapter Two, after Chapter One's last section;
    // it used to be "the start of the book" (target nil), above Chapter One.
    // Hand-worked expectation: Section 2.3 now stands between Section 1.3 and Chapter Two, as a chapter-level section; the zoomed
    // editor shows Chapter Two without it, and the range runs from Chapter Two's heading to Chapter Three's.
    // Fails on the code before the change at the first check: the request's target is nil (the start of the book).
    @Test("dropAboveTheZoomedChaptersOwnCardPutsTheSectionRightBeforeThatChapterNotAtTheStartOfTheBook")
    func dropAboveTheZoomedChaptersOwnCard() async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterTwo = try card(reorder, "Chapter Two")
        let section13 = try card(reorder, "Section 1.3")
        await rig.editorState.zoomToSection(chapterTwo.id)
        try #require(rig.editorState.zoomedSectionId == chapterTwo.id, "set-up: the editor must be zoomed into Chapter Two")

        let request = try dropRequest(reorder, moving: "Section 2.3", at: .insertBefore(index: 0, level: 1))
        #expect(
            request.targetSectionId == section13.id,
            Comment(rawValue: "a drop above the zoomed chapter's card must go after the section in front of it in the book "
                + "(Section 1.3), not to the start (nil): \(request)"))
        #expect(request.newLevel == 1 && request.newParentId == nil, "the top of the list takes level 1 and no parent: \(request)")

        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        #expect(result.outcome == .performed && !result.editorFirst, "a zoomed drag takes the old whole-document road and succeeds: \(result)")

        let expected = Self.titles(moving: "Section 2.3", after: "Section 1.3")
        let saved = try reorder.databaseHeadingTitles()
        #expect(saved == expected, "Section 2.3 must stand right before Chapter Two in the rows, not at the start of the book: \(saved)")
        #expect(saved.first == "Chapter One", "nothing may be moved above Chapter One: \(saved.prefix(3))")

        let shown = zoomedHeadings(reorder)
        #expect(
            shown == ["Chapter Two", "Section 2.1", "Subsection 2.1.1", "Subsection 2.1.2", "Section 2.2", "Subsection 2.2.1",
                      "Subsection 2.2.2"],
            "the zoomed editor must hold Chapter Two alone, without the section that left it: \(shown)")
        try expectRange(reorder, startTitle: "Chapter Two", endTitle: "Chapter Three", step: "after the drag")
    }

    // Zoomed into the first chapter, a drop above its own card IS the start of the book: nil stays right there.
    @Test("dropAboveTheFirstChaptersOwnCardWhileZoomedIntoItIsTheStartOfTheBook")
    func dropAboveTheFirstChaptersOwnCard() async throws {
        let reorder = try await makeRig()
        let rig = reorder.rig
        let chapterOne = try card(reorder, "Chapter One")
        await rig.editorState.zoomToSection(chapterOne.id)
        try #require(rig.editorState.zoomedSectionId == chapterOne.id, "set-up: the editor must be zoomed into Chapter One")

        let request = try dropRequest(reorder, moving: "Section 1.3", at: .insertBefore(index: 0, level: 1))
        #expect(request.targetSectionId == nil, "nothing lies in front of Chapter One: the drop is at the start of the book: \(request)")
        let result = await rig.controller.performSectionReorderDetailed(sections: rig.editorState.sections, request: request)
        #expect(result.outcome == .performed && !result.editorFirst, "a zoomed drag takes the old whole-document road and succeeds: \(result)")
        let saved = try reorder.databaseHeadingTitles()
        #expect(saved == ["Section 1.3"] + Self.originalTitles.filter { $0 != "Section 1.3" }, "Section 1.3 must now start the book: \(saved)")
    }

    // MARK: - The request builder alone

    // The target of a drop above the first visible card, from lists that need no database: a visible list that is a part of the book
    // (the sections in front of it are hidden), a whole-document list, and an Option-drag whose subtree directly precedes the first
    // visible card.
    @Test("reorderRequestNamesTheSectionInFrontOfTheFirstVisibleCardInTheDocument")
    func reorderRequestNamesTheSectionInFrontOfTheFirstVisibleCard() async throws {
        let reorder = try await makeRig()
        let all = reorder.rig.editorState.sections
        let chapterTwo = try card(reorder, "Chapter Two")
        let section13 = try card(reorder, "Section 1.3")
        let visibleFromChapterTwo = Array(all.drop { $0.id != chapterTwo.id }.prefix(8))
        let dropped = try transfer(reorder, moving: "Section 2.3", optionDrag: false)

        // Part of the book: the card in front of the first visible one, in the document.
        var request = OutlineSidebar.reorderRequest(
            for: .insertBefore(index: 0, level: 1), dropped: dropped, visible: visibleFromChapterTwo, all: all)
        #expect(request.targetSectionId == section13.id, "the target must be the section in front of Chapter Two in the book: \(request)")

        // The whole document: Chapter One has nothing in front of it.
        request = OutlineSidebar.reorderRequest(for: .insertBefore(index: 0, level: 1), dropped: dropped, visible: all, all: all)
        #expect(request.targetSectionId == nil, "nothing lies in front of the first section of the book: \(request)")

        // A drop below a visible card is a drop after that card, and above a later card after the card in front of it: unchanged.
        request = OutlineSidebar.reorderRequest(
            for: .insertAfter(index: 0, level: 2), dropped: dropped, visible: visibleFromChapterTwo, all: all)
        #expect(request.targetSectionId == chapterTwo.id && request.newParentId == chapterTwo.id, "insertAfter(0): \(request)")
        request = OutlineSidebar.reorderRequest(
            for: .insertBefore(index: 1, level: 2), dropped: dropped, visible: visibleFromChapterTwo, all: all)
        #expect(request.targetSectionId == chapterTwo.id && request.newParentId == chapterTwo.id, "insertBefore(1): \(request)")

        // Below the last visible card: after it.
        let last = try #require(visibleFromChapterTwo.last)
        request = OutlineSidebar.reorderRequestAtEnd(for: .insertAfter(index: 7, level: 2), dropped: dropped, visible: visibleFromChapterTwo)
        #expect(request.targetSectionId == last.id, "the end of the list: \(request)")

        // Option-drag of Chapter One's subtree (its children precede Chapter Two): the children are never the target; the dragged
        // chapter itself is (it is already there: the planner reads that as no change).
        let chapterOne = try card(reorder, "Chapter One")
        let subtree = OutlineSidebar.subtreeIds(rootId: chapterOne.id, in: all)
        let chapterOneDrag = SectionTransfer(
            id: chapterOne.id, sortOrder: chapterOne.sortOrder, headerLevel: 1, isSubtreeDrag: true, childIds: subtree)
        request = OutlineSidebar.reorderRequest(
            for: .insertBefore(index: 0, level: 1), dropped: chapterOneDrag, visible: visibleFromChapterTwo, all: all)
        #expect(
            request.targetSectionId == chapterOne.id && !subtree.contains(request.targetSectionId ?? ""),
            "the target must not be one of the dragged subtree's children: \(request)")
    }
}
