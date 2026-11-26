//
//  BlockInsertHeadingParagraphOrderTests.swift
//  final finalTests
//
//  Regression suite for the "heading sorts after its own paragraph" export-order bug
//  (leading-block insert with no anchor falling into the append-at-end fallback).
//
//  Four scenarios, mirroring BlockInsertAnchorTests' pattern but targeting the specific
//  heading+paragraph-pair shape reported in the bug. Scenario D is the fix's regression
//  test (cross-cycle leading insert); A/B/C document related, unaffected paths.
//

import Testing
import Foundation
@testable import final_final

@Suite("Heading+paragraph insert order (export-order-bug regression suite)")
struct BlockInsertHeadingParagraphOrderTests {

    private struct Fixture {
        let db: ProjectDatabase
        let pid: String
        let docHeading: Block
        let tailHeading: Block
    }

    private func fixture() throws -> Fixture {
        let content = """
        # Doc

        Intro paragraph.

        ## Tail

        Tail paragraph.
        """
        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let blocksBefore = try TestFixtureFactory.fetchBlocks(from: db)
        let docHeading = TestFixtureFactory.headingBlocks(blocksBefore).first { $0.textContent == "Doc" }!
        let tailHeading = TestFixtureFactory.headingBlocks(blocksBefore).first { $0.textContent == "Tail" }!
        return Fixture(db: db, pid: pid, docHeading: docHeading, tailHeading: tailHeading)
    }

    // MARK: - Scenario A: doc-order array (heading entry precedes paragraph entry)
    // This is what the JS diff SHOULD produce (snapshotBlocks traverses doc.forEach,
    // so pendingInserts accumulates in document-position order). Control case:
    // does the 78275ce anchor-mapping fix actually cover a mixed-type pair, not just
    // same-type chains?

    @Test("A: heading-then-paragraph, doc-order array — expect correct order")
    func docOrderHeadingThenParagraph() throws {
        let fixture = try fixture()

        let changes = BlockChanges(inserts: [
            BlockInsert(tempId: "temp-h", blockType: "heading", textContent: "Section A",
                        markdownFragment: "## Section A", headingLevel: 2, afterBlockId: fixture.docHeading.id),
            BlockInsert(tempId: "temp-p", blockType: "paragraph", textContent: "Section A body.",
                        markdownFragment: "Section A body.", headingLevel: nil, afterBlockId: "temp-h")
        ])

        let mapping = try fixture.db.applyBlockChangesFromEditor(changes, for: fixture.pid)
        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: fixture.db)

        let headingSO = blocksAfter.first { $0.id == mapping["temp-h"]! }!.sortOrder
        let paragraphSO = blocksAfter.first { $0.id == mapping["temp-p"]! }!.sortOrder
        let docSO = blocksAfter.first { $0.id == fixture.docHeading.id }!.sortOrder
        let tailSO = blocksAfter.first { $0.id == fixture.tailHeading.id }!.sortOrder

        print("SCOUT-A doc=\(docSO) heading=\(headingSO) paragraph=\(paragraphSO) tail=\(tailSO)")

        #expect(headingSO < paragraphSO, "Heading must sort before its own paragraph")
        #expect(docSO < headingSO && paragraphSO < tailSO, "Both must land strictly between Doc and Tail")
    }

    // MARK: - Scenario B: out-of-order array (paragraph entry precedes heading entry)
    // Simulates a hypothesized JS-side ordering gap (e.g. cross-cycle pendingInserts
    // accumulation) where the paragraph's insert is processed by Swift BEFORE the
    // heading's, even though the paragraph's afterBlockId names the heading's temp id.

    @Test("B: paragraph-then-heading, OUT-OF-ORDER array — does idMapping resolve?")
    func outOfOrderParagraphBeforeHeading() throws {
        let fixture = try fixture()

        let changes = BlockChanges(inserts: [
            // Paragraph appears FIRST in the array, anchored to the heading's temp id,
            // even though the heading (temp-h) hasn't been processed/mapped yet.
            BlockInsert(tempId: "temp-p", blockType: "paragraph", textContent: "Section A body.",
                        markdownFragment: "Section A body.", headingLevel: nil, afterBlockId: "temp-h"),
            BlockInsert(tempId: "temp-h", blockType: "heading", textContent: "Section A",
                        markdownFragment: "## Section A", headingLevel: 2, afterBlockId: fixture.docHeading.id)
        ])

        let mapping = try fixture.db.applyBlockChangesFromEditor(changes, for: fixture.pid)
        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: fixture.db)

        let headingSO = blocksAfter.first { $0.id == mapping["temp-h"]! }!.sortOrder
        let paragraphSO = blocksAfter.first { $0.id == mapping["temp-p"]! }!.sortOrder
        let docSO = blocksAfter.first { $0.id == fixture.docHeading.id }!.sortOrder
        let tailSO = blocksAfter.first { $0.id == fixture.tailHeading.id }!.sortOrder

        print("SCOUT-B doc=\(docSO) heading=\(headingSO) paragraph=\(paragraphSO) tail=\(tailSO)")

        // This is the assertion of interest — report actual pass/fail, don't just assume.
        #expect(headingSO < paragraphSO,
                "Heading should sort before its own paragraph even if the JS array presented them out of order")
    }

    // MARK: - Scenario C: leading section insert at document start (no anchor at all)
    // Matches docs/deferred/block-sync-robustness.md item 7: a block at doc position 0
    // gets NO afterBlockId from JS. New heading + its paragraph both inserted as a brand
    // new FIRST section of the document.

    @Test("C: new heading+paragraph inserted at document start (heading has no anchor)")
    func leadingSectionInsertAtDocumentStart() throws {
        let fixture = try fixture()

        let changes = BlockChanges(inserts: [
            BlockInsert(tempId: "temp-h", blockType: "heading", textContent: "New First Section",
                        markdownFragment: "## New First Section", headingLevel: 2, afterBlockId: nil),
            BlockInsert(tempId: "temp-p", blockType: "paragraph", textContent: "New first body.",
                        markdownFragment: "New first body.", headingLevel: nil, afterBlockId: "temp-h")
        ])

        let mapping = try fixture.db.applyBlockChangesFromEditor(changes, for: fixture.pid)
        let blocksAfter = try TestFixtureFactory.fetchBlocks(from: fixture.db)

        let headingSO = blocksAfter.first { $0.id == mapping["temp-h"]! }!.sortOrder
        let paragraphSO = blocksAfter.first { $0.id == mapping["temp-p"]! }!.sortOrder
        let docSO = blocksAfter.first { $0.id == fixture.docHeading.id }!.sortOrder
        let tailSO = blocksAfter.first { $0.id == fixture.tailHeading.id }!.sortOrder

        print("SCOUT-C doc=\(docSO) heading=\(headingSO) paragraph=\(paragraphSO) tail=\(tailSO)")

        // Relative order between the new pair should still hold...
        #expect(headingSO < paragraphSO, "New heading must sort before its own new paragraph")
        // ...but per item 7, expect them to land at the END of the doc, NOT the start
        // (documenting the known-but-separate leading-insert placement bug).
        #expect(headingSO > tailSO, "Known bug (item 7): leading insert with no anchor falls back to append-at-end, not start")
    }

    // MARK: - Scenario D: cross-cycle leading insert — heading lands AFTER its own paragraph
    //
    // Reproduces the reported export-order bug directly (not just "teleported past Tail"
    // like Scenario C): a paragraph typed FIRST becomes the document's current highest
    // sortOrder. The user then goes back and adds a heading BEFORE it. Because that
    // heading is genuinely the ProseMirror doc's position-0 block, block-sync-plugin.ts's
    // detectChanges (~line 729-737) never assigns it an afterBlockId at all (the `i > 0`
    // guard). Swift's insert branch (Database+Blocks.swift ~408-411) then falls back to
    // the shared `nextSortOrder` counter, which is seeded from MAX(sortOrder) at the START
    // of ITS OWN transaction — i.e. AFTER the paragraph's insert already committed in an
    // earlier, separate report batch. The heading is placed immediately after the paragraph
    // it was meant to introduce.
    //
    // This is deliberately modeled as TWO SEPARATE applyBlockChangesFromEditor calls
    // (two editor reports), not one batch — see the comment inline for why a single batch
    // does NOT reproduce this (the shared in-batch counter assigns position-order-correct
    // values to same-batch nil-anchor inserts).

    @Test("D: paragraph committed in an earlier cycle, then a leading heading in a later cycle — heading lands AFTER paragraph")
    func crossCycleLeadingHeadingLandsAfterOwnParagraph() throws {
        // Minimal document: a single existing section, no other content, so the new
        // paragraph naturally becomes (and stays) the document's highest sortOrder.
        let content = "Existing paragraph."
        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let existingParagraph = try TestFixtureFactory.fetchBlocks(from: db).first!

        // Cycle 1 (earlier report): user types a brand-new paragraph at the very end of
        // the document (a real, resolvable anchor — nothing unusual about this insert).
        let cycle1 = BlockChanges(inserts: [
            BlockInsert(tempId: "temp-p", blockType: "paragraph", textContent: "New body paragraph.",
                        markdownFragment: "New body paragraph.", headingLevel: nil,
                        afterBlockId: existingParagraph.id)
        ])
        let mapping1 = try db.applyBlockChangesFromEditor(cycle1, for: pid)
        let paragraphId = mapping1["temp-p"]!
        let paragraphSO = try TestFixtureFactory.fetchBlocks(from: db).first { $0.id == paragraphId }!.sortOrder

        // Cycle 2 (later, separate report — the paragraph above is now a committed,
        // permanent-id row): user goes back to the very start of the new paragraph and
        // prepends a heading for it. From the JS doc's perspective this heading is at
        // position 0 (nothing precedes it), so detectChanges emits afterBlockId: nil.
        let cycle2 = BlockChanges(inserts: [
            BlockInsert(tempId: "temp-h", blockType: "heading", textContent: "New Section",
                        markdownFragment: "## New Section", headingLevel: 2, afterBlockId: nil,
                        atDocumentStart: true)
        ])
        let mapping2 = try db.applyBlockChangesFromEditor(cycle2, for: pid)
        let headingId = mapping2["temp-h"]!
        let headingSO = try TestFixtureFactory.fetchBlocks(from: db).first { $0.id == headingId }!.sortOrder

        print("SCOUT-D existing=\(existingParagraph.sortOrder) paragraph=\(paragraphSO) heading(no-anchor,later-cycle)=\(headingSO)")

        // This is the actual reported bug, reproduced end to end: the heading a user
        // just wrote to introduce "New body paragraph." sorts AFTER it, not before.
        let regressionMessage = "regression: heading with no cross-cycle anchor must land before its own paragraph "
            + "(heading=\(headingSO), paragraph=\(paragraphSO)) — otherwise export would show the paragraph before its own heading"
        #expect(headingSO < paragraphSO, Comment(rawValue: regressionMessage))
    }

    // MARK: - Scenario E: zoomed front insert (t-ef12ff75, reproducer R4)
    //
    // Zoomed into a section, the user puts a new first block above the zoomed heading (caret at the start of the heading, Return, type).
    // In zoom mode the editor never sends `atDocumentStart` (the zoomed view's position 0 is not the document's), and a block at position 0
    // has no block before it in the zoomed view, so it also has no `afterBlockId`: the insert carries NO placement at all and Swift falls
    // back to appending it at the END of the whole book (zoom out shows "front test" after the last chapter). The editor now names the
    // block that FOLLOWS the new one (`beforeBlockId`, the first following block with a real id) and Swift places the row between that
    // block's predecessor and the block itself.

    @Test("E: a zoomed front insert (no afterBlockId, no atDocumentStart) lands directly before its anchor heading, not at the end")
    func zoomFrontInsertLandsBeforeAnchorNotAtEnd() throws {
        let content = """
        # One

        Paragraph of One.

        # Two

        Paragraph of Two.
        """
        let db = try TestFixtureFactory.createTemporary(content: content)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let rows = try TestFixtureFactory.fetchBlocks(from: db).sorted { $0.sortOrder < $1.sortOrder }
        #expect(rows.count == 4, "precondition: heading, paragraph, heading, paragraph; got \(rows.map(\.textContent))")
        let paragraphOfOne = try #require(rows.first { $0.textContent == "Paragraph of One." })
        let headingTwo = try #require(rows.first { $0.textContent == "Two" })

        // Zoomed into "Two": the page holds [new paragraph, "Two", "Paragraph of Two."]. The new block is the zoomed view's first, so it
        // names the block that follows it: the heading "Two".
        let changes = BlockChanges(inserts: [
            BlockInsert(tempId: "temp-front", blockType: "paragraph", textContent: "front test",
                        markdownFragment: "front test", headingLevel: nil, afterBlockId: nil, beforeBlockId: headingTwo.id)
        ])
        let mapping = try db.applyBlockChangesFromEditor(changes, for: pid)

        let after = try TestFixtureFactory.fetchBlocks(from: db)
        let inserted = try #require(after.first { $0.id == mapping["temp-front"] }, "the insert was not applied: \(mapping)")
        #expect(
            inserted.sortOrder > paragraphOfOne.sortOrder && inserted.sortOrder < headingTwo.sortOrder,
            Comment(rawValue: "sortOrder \(inserted.sortOrder) is not between \(paragraphOfOne.sortOrder) and \(headingTwo.sortOrder): " +
                "the front insert landed at the end of the book"))
    }

    // MARK: - Scenario E, the other ways a zoomed front insert reaches the database (t-ef12ff75)

    private static let twoChapters = """
    # One

    Paragraph of One.

    # Two

    Paragraph of Two.
    """

    private func frontInsert(_ tempId: String, text: String, afterBlockId: String? = nil, beforeBlockId: String?) -> BlockInsert {
        BlockInsert(tempId: tempId, blockType: "paragraph", textContent: text, markdownFragment: text, headingLevel: nil,
                    afterBlockId: afterBlockId, beforeBlockId: beforeBlockId)
    }

    @Test("E2: zoomed into the FIRST chapter, a front insert lands above its heading, which is the first row of the book")
    func zoomFrontInsertAboveTheFirstRowOfTheBook() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.twoChapters)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let headingOne = try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.textContent == "One" })

        let mapping = try db.applyBlockChangesFromEditor(
            BlockChanges(inserts: [frontInsert("temp-front", text: "front test", beforeBlockId: headingOne.id)]), for: pid)

        let order = try TestFixtureFactory.fetchBlocks(from: db).sorted { $0.sortOrder < $1.sortOrder }
        #expect(order.map(\.textContent) == ["front test", "One", "Paragraph of One.", "Two", "Paragraph of Two."],
                "the new block is the first row of the book, above the zoomed heading: \(order.map(\.textContent))")
        #expect(order.first?.id == mapping["temp-front"])
    }

    @Test("E3: two new blocks on top of the zoomed view: the first names the heading, the second follows the first; both sit above the heading")
    func twoZoomFrontInsertsInOneBatch() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.twoChapters)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let headingTwo = try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.textContent == "Two" })

        let changes = BlockChanges(inserts: [
            frontInsert("temp-a", text: "front A", beforeBlockId: headingTwo.id),
            frontInsert("temp-b", text: "front B", afterBlockId: "temp-a", beforeBlockId: nil)
        ])
        _ = try db.applyBlockChangesFromEditor(changes, for: pid)

        let order = try TestFixtureFactory.fetchBlocks(from: db).sorted { $0.sortOrder < $1.sortOrder }.map(\.textContent)
        #expect(order == ["One", "Paragraph of One.", "front A", "front B", "Two", "Paragraph of Two."], "got \(order)")
    }

    @Test("E4: a before-anchor that a newer batch deleted re-anchors after the deleted row's own predecessor, never at the end")
    func zoomFrontInsertWhoseAnchorWasDeletedFollowsTheTombstone() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.twoChapters)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let paragraphOfOne = try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.textContent == "Paragraph of One." })

        // "gone-heading" was the row right after "Paragraph of One."; a newer batch deleted it, and the writer kept that as a tombstone.
        let result = try db.applyBlockChangesFromEditor(
            BlockChanges(inserts: [frontInsert("temp-front", text: "front test", beforeBlockId: "gone-heading")]),
            for: pid, stamp: .unguarded, tombstones: ["gone-heading": .after(paragraphOfOne.id)])

        #expect(result.reanchoredInserts == ["temp-front"])
        let order = try TestFixtureFactory.fetchBlocks(from: db).sorted { $0.sortOrder < $1.sortOrder }.map(\.textContent)
        #expect(order == ["One", "Paragraph of One.", "front test", "Two", "Paragraph of Two."], "got \(order)")
    }

    // Judge ruling (t-ef12ff75, F7/F18): the text the user typed is kept, not dropped as stale. An `afterBlockId` whose row is gone with
    // no tombstone is still rejected (the whole coordinate space may be gone); a zoomed front insert has no other placement to fall back
    // to than the one an insert with no anchor always had, the end of the book.
    @Test("E5: a before-anchor that is gone with no tombstone keeps the text: the row is made at the end of the book, nothing is rejected")
    func zoomFrontInsertWithAnUnknownAnchorIsKeptAtTheEndOfTheBook() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.twoChapters)
        let pid = try TestFixtureFactory.getProjectId(from: db)

        let result = try db.applyBlockChangesFromEditor(
            BlockChanges(inserts: [frontInsert("temp-front", text: "front test", beforeBlockId: "never-existed")]),
            for: pid, stamp: .unguarded)

        #expect(result.rejectedStaleAnchorInserts.isEmpty, "the insert is not dropped as stale")
        let order = try TestFixtureFactory.fetchBlocks(from: db).sorted { $0.sortOrder < $1.sortOrder }
        #expect(order.map(\.textContent) == ["One", "Paragraph of One.", "Two", "Paragraph of Two.", "front test"],
                "the text is kept, after the last row of the book: \(order.map(\.textContent))")
        #expect(order.last?.id == result.idMapping["temp-front"], "the new row is the one the insert's temp id was confirmed to")
    }

    @Test("E5b: the same for an afterBlockId whose row is gone with no tombstone: still rejected, still no row (unchanged rule)")
    func staleAfterAnchorWithNoTombstoneIsStillRejected() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.twoChapters)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let before = try TestFixtureFactory.fetchBlocks(from: db).count

        let result = try db.applyBlockChangesFromEditor(
            BlockChanges(inserts: [frontInsert("temp-after", text: "after test", afterBlockId: "never-existed", beforeBlockId: nil)]),
            for: pid, stamp: .unguarded)

        #expect(result.rejectedStaleAnchorInserts == ["temp-after"])
        #expect(try TestFixtureFactory.fetchBlocks(from: db).count == before, "no row was made for the stale insert")
    }

    @Test("E6: a zoomed front insert cancelled by its own delete hands its before-anchor on to the insert that followed it")
    func cancelledZoomFrontInsertHandsItsBeforeAnchorOn() throws {
        let db = try TestFixtureFactory.createTemporary(content: Self.twoChapters)
        let pid = try TestFixtureFactory.getProjectId(from: db)
        let headingTwo = try #require(try TestFixtureFactory.fetchBlocks(from: db).first { $0.textContent == "Two" })

        // Return, Return, then Backspace over the first new block: A is inserted and deleted in one batch; B followed A.
        let changes = BlockChanges(inserts: [
            frontInsert("temp-a", text: "front A", beforeBlockId: headingTwo.id),
            frontInsert("temp-b", text: "front B", afterBlockId: "temp-a", beforeBlockId: nil)
        ], deletes: ["temp-a"])
        _ = try db.applyBlockChangesFromEditor(changes, for: pid)

        let order = try TestFixtureFactory.fetchBlocks(from: db).sorted { $0.sortOrder < $1.sortOrder }.map(\.textContent)
        #expect(order == ["One", "Paragraph of One.", "front B", "Two", "Paragraph of Two."], "got \(order)")
    }

    @Test("E7: beforeBlockId is optional on the wire: an older batch decodes without it, a newer one keeps it")
    func beforeBlockIdIsOptionalOnTheWire() throws {
        let older = Data(#"{"tempId":"temp-1","blockType":"paragraph","textContent":"x","markdownFragment":"x","afterBlockId":"blk-1"}"#.utf8)
        let decodedOlder = try JSONDecoder().decode(BlockInsert.self, from: older)
        #expect(decodedOlder.beforeBlockId == nil)
        #expect(decodedOlder.afterBlockId == "blk-1")

        let newer = Data(#"{"tempId":"temp-2","blockType":"paragraph","textContent":"y","markdownFragment":"y","beforeBlockId":"blk-2"}"#.utf8)
        let decodedNewer = try JSONDecoder().decode(BlockInsert.self, from: newer)
        #expect(decodedNewer.beforeBlockId == "blk-2")
        #expect(decodedNewer.afterBlockId == nil)

        // Re-anchoring after a temp id was minted keeps the before-anchor; a tombstone substitute replaces it.
        #expect(decodedNewer.reanchored(afterBlockId: nil, atDocumentStart: nil).beforeBlockId == "blk-2")
        #expect(decodedNewer.reanchored(afterBlockId: "blk-3", atDocumentStart: nil, beforeBlockId: nil).beforeBlockId == nil)
    }
}
