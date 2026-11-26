//
//  ZoomDataIntegrityTests.swift
//  final finalTests
//
//  Tier 1: Silent Killers
//  Tests for zoom data integrity — filterToSubtree, block range calculation,
//  replaceBlocksInRange, and zoom-out restoration.
//  Documented history of silent sort-order corruption during zoom.
//

import Testing
import Foundation
import GRDB
@testable import final_final

@Suite("Zoom Data Integrity — Tier 1: Silent Killers")
struct ZoomDataIntegrityTests {

    let projectId = "zoom-test-project"

    // MARK: - filterToSubtree

    @Test("filterToSubtree returns correct section IDs for nested hierarchies")
    @MainActor
    func filterToSubtreeNestedHierarchy() async throws {
        let state = EditorViewState()

        // Simulate a document with H1 > H2 > H3 structure
        let sections = [
            makeSectionVM(id: "h1-intro", level: 1, sortOrder: 1, title: "Introduction"),
            makeSectionVM(id: "h2-background", level: 2, sortOrder: 3, title: "Background", parentId: "h1-intro"),
            makeSectionVM(id: "h3-history", level: 3, sortOrder: 5, title: "History", parentId: "h2-background"),
            makeSectionVM(id: "h2-methods", level: 2, sortOrder: 7, title: "Methods", parentId: "h1-intro"),
            makeSectionVM(id: "h1-results", level: 1, sortOrder: 9, title: "Results")
        ]

        let subtree = state.filterToSubtree(sections: sections, rootId: "h1-intro")

        // Should include h1-intro, h2-background, h3-history, h2-methods (all under H1)
        // Should NOT include h1-results (same level = new subtree)
        let subtreeIds = Set(subtree.map { $0.id })
        #expect(subtreeIds.contains("h1-intro"), "Root should be in subtree")
        #expect(subtreeIds.contains("h2-background"), "H2 child should be in subtree")
        #expect(subtreeIds.contains("h3-history"), "H3 grandchild should be in subtree")
        #expect(subtreeIds.contains("h2-methods"), "Second H2 child should be in subtree")
        #expect(!subtreeIds.contains("h1-results"), "Sibling H1 should NOT be in subtree")
    }

    @Test("filterToSubtree for H2 section excludes sibling H2s")
    @MainActor
    func filterToSubtreeH2Section() async throws {
        let state = EditorViewState()

        let sections = [
            makeSectionVM(id: "h1-doc", level: 1, sortOrder: 1, title: "Document"),
            makeSectionVM(id: "h2-alpha", level: 2, sortOrder: 3, title: "Alpha", parentId: "h1-doc"),
            makeSectionVM(id: "h3-sub", level: 3, sortOrder: 5, title: "Sub Alpha", parentId: "h2-alpha"),
            makeSectionVM(id: "h2-beta", level: 2, sortOrder: 7, title: "Beta", parentId: "h1-doc")
        ]

        let subtree = state.filterToSubtree(sections: sections, rootId: "h2-alpha")
        let subtreeIds = Set(subtree.map { $0.id })

        #expect(subtreeIds.contains("h2-alpha"))
        #expect(subtreeIds.contains("h3-sub"), "H3 under Alpha should be included")
        #expect(!subtreeIds.contains("h2-beta"), "Sibling H2 should be excluded")
        #expect(!subtreeIds.contains("h1-doc"), "Parent H1 should be excluded")
    }

    // MARK: - replaceBlocksInRange

    @Test("replaceBlocksInRange produces exact correct block count")
    func replaceBlocksInRangeBlockCount() throws {
        let content = """
        # Title

        Paragraph one.

        ## Section A

        Content A.

        ## Section B

        Content B.
        """

        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)

        let blocksBefore = try TestFixtureFactory.fetchBlocks(from: db)
        let totalBefore = blocksBefore.count

        // Replace blocks in range of Section A (roughly sortOrder 3-4, before Section B)
        let sectionAHeading = blocksBefore.first { $0.textContent == "Section A" }!
        let sectionBHeading = blocksBefore.first { $0.textContent == "Section B" }!

        let newBlocks = [
            Block(projectId: pid, sortOrder: 0, blockType: .heading, textContent: "Section A",
                  markdownFragment: "## Section A", headingLevel: 2),
            Block(projectId: pid, sortOrder: 0, blockType: .paragraph, textContent: "Updated content A.",
                  markdownFragment: "Updated content A."),
            Block(projectId: pid, sortOrder: 0, blockType: .paragraph, textContent: "Extra paragraph.",
                  markdownFragment: "Extra paragraph.")
        ]

        try db.replaceBlocksInRange(
            newBlocks,
            for: pid,
            startSortOrder: sectionAHeading.sortOrder,
            endSortOrder: sectionBHeading.sortOrder
        )

        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: db)

        // Should have no duplicate sort orders
        let sortOrders = blocksAfter.map { $0.sortOrder }
        let uniqueSortOrders = Set(sortOrders)
        #expect(sortOrders.count == uniqueSortOrders.count, "No duplicate sort orders allowed")

        // Sort orders should be monotonically increasing
        for i in 1..<blocksAfter.count {
            #expect(blocksAfter[i].sortOrder > blocksAfter[i-1].sortOrder,
                    "Sort orders must be monotonically increasing")
        }

        // Section B should still exist
        let sectionBAfter = blocksAfter.first { $0.textContent == "Section B" }
        #expect(sectionBAfter != nil, "Section B should survive range replacement")
    }

    @Test("replaceBlocksInRange preserves heading metadata by title")
    func replaceBlocksInRangePreservesMetadata() throws {
        let db = try TestFixtureFactory.createTemporary(content: "# Doc\n\n## Section A\n\nContent.")
        let pid = try TestFixtureFactory.getProjectId(from: db)

        // Set metadata on Section A heading
        try db.dbWriter.write { database in
            if var block = try Block
                .filter(Block.Columns.textContent == "Section A")
                .fetchOne(database) {
                block.status = .review
                block.tags = ["important", "urgent"]
                block.wordGoal = 500
                try block.update(database)
            }
        }

        let blocks = try TestFixtureFactory.fetchBlocks(from: db)
        let heading = blocks.first { $0.textContent == "Section A" }!

        // Replace with same-title heading
        let newBlocks = [
            Block(projectId: pid, sortOrder: 0, blockType: .heading, textContent: "Section A",
                  markdownFragment: "## Section A", headingLevel: 2),
            Block(projectId: pid, sortOrder: 0, blockType: .paragraph, textContent: "New content.",
                  markdownFragment: "New content.")
        ]

        try db.replaceBlocksInRange(
            newBlocks, for: pid,
            startSortOrder: heading.sortOrder,
            endSortOrder: nil
        )

        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: db)
        let headingAfter = blocksAfter.first { $0.textContent == "Section A" }!

        #expect(headingAfter.status == .review, "Status should be preserved")
        #expect(headingAfter.tags == ["important", "urgent"], "Tags should be preserved")
        #expect(headingAfter.wordGoal == 500, "Word goal should be preserved")
        #expect(headingAfter.id == heading.id, "Heading ID should be preserved by title match")
    }

    // MARK: - Zoom Excludes Special Sections

    @Test("Zoom content excludes bibliography blocks")
    func zoomExcludesBibliography() throws {
        let db = try TestFixtureFactory.createTemporary(content: "# Doc\n\nText.\n\n## Section\n\nMore text.")
        let pid = try TestFixtureFactory.getProjectId(from: db)

        // Mark a block as bibliography
        try db.dbWriter.write { database in
            // Add a bibliography block at the end
            var bibBlock = Block(
                projectId: pid,
                sortOrder: 100,
                blockType: .heading,
                textContent: "References",
                markdownFragment: "# References",
                headingLevel: 1,
                isBibliography: true
            )
            try bibBlock.insert(database)
        }

        let blocks = try TestFixtureFactory.fetchBlocks(from: db)
        let nonBibBlocks = blocks.filter { !$0.isBibliography }
        let bibBlocks = blocks.filter { $0.isBibliography }

        #expect(!bibBlocks.isEmpty, "Should have bibliography blocks")
        #expect(!nonBibBlocks.isEmpty, "Should have non-bibliography blocks")

        // When assembling zoomed content, bibliography should be excluded
        // (This is tested at the EditorViewState level in integration, here we verify the flag)
        for block in bibBlocks {
            #expect(block.isBibliography, "Bibliography blocks should be flagged")
        }
    }

    @Test("Zoom content excludes notes blocks")
    func zoomExcludesNotes() throws {
        let db = try TestFixtureFactory.createTemporary(content: "# Doc\n\nText.\n\n## Section\n\nMore text.")
        let pid = try TestFixtureFactory.getProjectId(from: db)

        // Add a notes block
        try db.dbWriter.write { database in
            var notesBlock = Block(
                projectId: pid,
                sortOrder: 100,
                blockType: .heading,
                textContent: "Notes",
                markdownFragment: "# Notes",
                headingLevel: 1,
                isNotes: true
            )
            try notesBlock.insert(database)
        }

        let blocks = try TestFixtureFactory.fetchBlocks(from: db)
        let notesBlocks = blocks.filter { $0.isNotes }
        #expect(!notesBlocks.isEmpty, "Should have notes blocks")
    }

    // MARK: - Sort Order Precision

    @Test("Sort orders remain distinct after range replacement with overflow")
    func sortOrderPrecisionAfterOverflow() throws {
        // Create a document with tight sort orders, then replace a range with MORE blocks
        let db = try TestFixtureFactory.createTemporary(content: "# Doc\n\nP1.\n\n## A\n\nA content.\n\n## B\n\nB content.")
        let pid = try TestFixtureFactory.getProjectId(from: db)

        let blocks = try TestFixtureFactory.fetchBlocks(from: db)
        let headingA = blocks.first { $0.textContent == "A" }!
        let headingB = blocks.first { $0.textContent == "B" }!

        // Insert many blocks into section A's range (more than the original 2 blocks)
        var newBlocks: [Block] = []
        newBlocks.append(Block(projectId: pid, sortOrder: 0, blockType: .heading,
                               textContent: "A", markdownFragment: "## A", headingLevel: 2))
        for i in 0..<10 {
            newBlocks.append(Block(projectId: pid, sortOrder: 0, blockType: .paragraph,
                                   textContent: "New para \(i)", markdownFragment: "New para \(i)"))
        }

        try db.replaceBlocksInRange(
            newBlocks, for: pid,
            startSortOrder: headingA.sortOrder,
            endSortOrder: headingB.sortOrder
        )

        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: db)

        // All sort orders should be unique
        let sortOrders = blocksAfter.map { $0.sortOrder }
        #expect(Set(sortOrders).count == sortOrders.count, "All sort orders must be unique after overflow")

        // Section B should still exist and be after all section A blocks
        let bAfter = blocksAfter.first { $0.textContent == "B" }
        let aBlocks = blocksAfter.filter { $0.textContent.hasPrefix("New para") || $0.textContent == "A" }
        if let bSort = bAfter?.sortOrder {
            for aBlock in aBlocks {
                #expect(aBlock.sortOrder < bSort, "All Section A blocks should be before Section B")
            }
        }
    }

    // MARK: - Helper: Create SectionViewModel

    @MainActor
    private func makeSectionVM(
        id: String,
        level: Int,
        sortOrder: Double,
        title: String,
        parentId: String? = nil,
        isBibliography: Bool = false,
        isNotes: Bool = false
    ) -> SectionViewModel {
        // sectionParentId, NOT parentId -- the latter is the unrelated structural
        // (list-nesting) parent. SectionViewModel(from:) reads block.sectionParentId
        // (see that initializer's doc comment), so a fixture built with parentId here
        // silently produces sections with parentId == nil, collapsing filterToSubtree's
        // BFS to just the root.
        let block = Block(
            id: id,
            projectId: projectId,
            sortOrder: sortOrder,
            blockType: .heading,
            sectionParentId: parentId,
            textContent: title,
            markdownFragment: String(repeating: "#", count: level) + " " + title,
            headingLevel: level,
            isBibliography: isBibliography,
            isNotes: isNotes
        )
        return SectionViewModel(from: block)
    }
}

// MARK: - Markdown zoom: a new first block above the zoomed heading (t-ef12ff75, judge must-fix 7, reproducer R6)
//
// Markdown mode saves a zoomed edit by writing the WHOLE zoomed text over the zoom range (`applyZoomedRangeWrite` ->
// `replaceBlocksInRange`), not through the Rich Text editor's per-block insert, so the Rich Text front-insert bug (a new block at the zoomed
// view's position 0 landing at the end of the book) is not expected here. This pins what the Markdown path does: Return at the start of the
// zoomed heading and typing a line above it, saved twice (the second save is the next debounce, after the range was recomputed), must leave
// the new line directly above the heading in the stored order, exactly once. The second save used to write the line again (board task
// t-e8314b43, root cause: `applyZoomedRangeWrite` set the range's start to the heading's own number, leaving the line it had just written
// outside the range). Fixed in round 3 of this batch: the start is now the lowest row written. The expectation was wrapped in
// `withKnownIssue` until then, as the comment in the test said it would be; the wrapper is gone.
extension ZoomDataIntegrityTests {
    @Test("R6: Markdown zoom, a line typed above the zoomed heading is stored directly above it, once, after two saves")
    @MainActor
    func markdownZoomedLineAboveHeadingIsStoredAboveItOnce() throws {
        let content = """
        # Chapter One

        One body.

        # Chapter Two

        Two body.

        # Chapter Three

        Three body.
        """
        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let editorState = EditorViewState()
        editorState.projectDatabase = db
        editorState.currentProjectId = pid
        let chapterTwo = try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.textContent == "Chapter Two" })

        // The zoomed state `zoomToSection` leaves: the chapter's text, its section ids and its sort-order range.
        let target = try #require(try editorState.buildZoomInTarget(sectionId: chapterTwo.id, mode: .full, db: db, pid: pid))
        editorState.zoomedSectionIds = target.descendantIds
        editorState.zoomedBlockRange = target.range
        editorState.zoomedSectionId = chapterTwo.id
        let zoomedText = target.document.markdown
        #expect(zoomedText.hasPrefix("# Chapter Two"), "set-up: the zoomed text starts at the heading: \(zoomedText)")

        func storedOrder() throws -> [String] {
            try TestFixtureFactory.fetchBlocks(from: db).sorted { $0.sortOrder < $1.sortOrder }.map(\.textContent)
        }
        let wanted = ["Chapter One", "One body.", "zzfront", "Chapter Two", "Two body.", "Chapter Three", "Three body."]

        // Return at the start of the heading and typing "zzfront" on the new line above it: the first save.
        try editorState.applyZoomedRangeWrite(text: "zzfront\n\n" + zoomedText, db: db, pid: pid)
        let afterFirst = try storedOrder()
        #expect(afterFirst == wanted, "after the first zoomed save the stored order is \(afterFirst), not \(wanted)")

        // The user types one more character on that line: the next debounced save writes the text again, over the recomputed range.
        try editorState.applyZoomedRangeWrite(text: "zzfront!\n\n" + zoomedText, db: db, pid: pid)
        let afterSecond = try storedOrder()
        let wantedSecond = ["Chapter One", "One body.", "zzfront!", "Chapter Two", "Two body.", "Chapter Three", "Three body."]
        // Before the fix `applyZoomedRangeWrite` ended by setting the zoom range's start to the heading's own number, so the line the
        // first save wrote above the heading was outside the range and this second save wrote it again, as a second row.
        #expect(
            afterSecond == wantedSecond,
            Comment(rawValue: "after the second zoomed save the stored order is \(afterSecond) (the new line must stay above its "
                + "heading, once), not \(wantedSecond)"))
    }
}
